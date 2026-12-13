// ============================================================================
//  Natives/Input/A2GameHostView.m
//  Air2 —— 游戏宿主视图（画面载体 + 触摸的唯一入口）· 实现
// ----------------------------------------------------------------------------
//  触摸的分工（本文件只做「要不要接管」这一判定，判定细节仍在基类里）：
//    · 命中链上有 UIControl（UIButton / A2StickView / 摇杆 …）⇒ 本类不接管，
//      只记下这根手指，后续 moved/ended 同样不接管 —— 控件自己收事件。
//    · 否则 ⇒ 交给基类 A2GlfwView 的判定（0.25s 长按 = 按住左键 / 位移 >8pt = 滑动视角 /
//      快速轻点 = 一次完整点击），而基类的三个投递口在本类被改写成走 A2InputRouter。
//      ⇒ 「判定只有一份、出口只有一个」：判定在基类，出口在这里。
//
//  ★出口唯一★ 本类把基类的 `-postCursor:` / `-postButton:action:mods:` 覆盖为
//    a2_input_post_cursor / a2_input_post_mouse（A2InputRouter）；
//    控件层（A2GameControlsView）的按键也走同一个路由器 ⇒ 一次输入只有一条路。
//    （CURSOR_ENTER / SCROLL / WINDOW_FOCUS 不是键/鼠标键/光标，仍直达事件总线。）
//
//  ★回退开关★ A2InputRouter=0 ⇒ 本类不接管触摸、不覆盖出口：touches* 全部 `[super …]`，
//    post* 全部 `[super …]` ⇒ 与改造前逐字同一条路（1.20.1 / MG 不许回归）。
// ============================================================================
#import "A2GameHostView.h"
#import "A2InputRouter.h"
#import "a2_glfw_window.h"
#import "a2_log.h"

#import <QuartzCore/QuartzCore.h>
#import <stdlib.h>
#import <string.h>

// ============================================================================
//  路由 sink（C 函数指针不能捕获 self ⇒ 用模块级窗口句柄）
// ============================================================================
// 本层实际只跑一个游戏窗口（建窗走 a2_glfw_window_create，句柄来自 Java 侧 nextWindowId），
// 所以「最后注册者生效」足够；多窗口时后者覆盖前者，并打一行判据便于发现。
static long gA2HostRouterWindow = 0;
static int  gA2HostKeyLogBudget = 0;    // 前若干条按键打点，之后静默（避免刷爆日志）

/// 键 sink：★行为的唯一落点★ —— 与改造前 a2_glfw_input_post_key 同一条事件总线
/// （KEY 事件 + 26.3 的 SDL 镜像都在它内部做，本函数不另造事件）。
/// 调用点：A2InputRouter.m 的 a2_input_post_key。
static void a2_host_router_key(int key, int down) {
    a2_glfw_input_post_key(gA2HostRouterWindow, key, down ? 1 : 0);
    if (gA2HostKeyLogBudget < 16) {
        gA2HostKeyLogBudget++;
        a2_log_criterion(@"[A2-INPUT] key down=%d key=%d window=%ld", down, key, gA2HostRouterWindow);
    }
}

/// 鼠标键 sink（0 = 左 1 = 右）。调用点：A2InputRouter.m 的 a2_input_post_mouse。
static void a2_host_router_mouse(int button, int down) {
    a2_glfw_input_post_mouse_button(gA2HostRouterWindow, button, down ? 1 : 0);
    a2_log_criterion(@"[A2-INPUT] mouse btn=%d down=%d window=%ld", button, down, gA2HostRouterWindow);
}

/// 光标 sink：★单位 = 逻辑点★，不乘屏幕 scale（乘 scale 会 3 倍偏移）。
/// 调用点：A2InputRouter.m 的 a2_input_post_cursor。
static void a2_host_router_cursor(double x, double y) {
    a2_glfw_input_post_cursor(gA2HostRouterWindow, x, y);
}

// ============================================================================
//  视图
// ============================================================================
@interface A2GameHostView ()
/// YES = 触摸走本类 + 路由器（默认）；NO = 全部交回基类（A2InputRouter=0）。
@property (nonatomic, assign) BOOL a2RouterTakeover;

/// 落在控件上的那根手指：后续 moved/ended 不再接管（否则按钮 + 视角双发）。
@property (nonatomic, weak) UITouch *a2ControlTouch;

/// 控件层挂载（由 a2_host_view_attach_controls 调用）。
- (void)a2_attachControls:(UIView *)controls;

/// sink 跟随视图生命周期（进/离窗口时各调一次）。
- (void)a2_syncRouterSink;

/// 命中链上有没有 UIControl（是 ⇒ 本类不接管这根手指）。
- (BOOL)a2_touchLandsOnControl:(UITouch *)touch;

/// 宿主被摘出窗口后重挂（最多 6 次）。
- (void)a2_scheduleWindowRemount;

/// 重挂次数/是否已排队（主线程访问）。
@property (nonatomic, assign) NSUInteger a2RemountAttempt;
@property (nonatomic, assign) BOOL a2RemountScheduled;
@end

@implementation A2GameHostView {
    int _a2ControlTouchCount;
}

// ★画面载体★ backing layer 直接是 CAMetalLayer：
//   渲染层（ANGLE / metallum / MG）快照时假设 `view.layer` 就是 CAMetalLayer，
//   普通 CALayer 上外挂子层会出现「画得出、上不了屏」或 `unrecognized selector` 黑屏。
+ (Class)layerClass {
    Class metal = NSClassFromString(@"CAMetalLayer");
    return (metal != Nil) ? metal : [super layerClass];
}

/// ★2026-11-14 120Hz★ ProMotion 上 CAMetalLayer 默认按 60Hz 节奏出帧，
///   即使 MC 的 maxFps=120、Info.plist 已有 CADisableMinimumFrameDurationOnPhone。
///   必须显式申请帧率区间（iOS 15+ 的 CAFrameRateRange）才会跑到 120。
///   调用点：-didMoveToWindow（视图真正进窗口、layer 可用之后）。
- (void)a2_applyPreferredFrameRate
{
    CALayer *layer = self.layer;
    if (layer == nil) return;
    if (@available(iOS 15.0, *)) {
        UIScreen *screen = self.window.screen ?: UIScreen.mainScreen;
        CGFloat maxFPS = 120.0;
        if (screen != nil && screen.maximumFramesPerSecond > 0) {
            maxFPS = (CGFloat) screen.maximumFramesPerSecond;
        }
        CAFrameRateRange range = CAFrameRateRangeMake(30.0f, (float) maxFPS, (float) maxFPS);
        // 该属性在 SDK 头文件里没有（运行时才有）⇒ 用 KVC 设置
        if ([layer isKindOfClass:NSClassFromString(@"CAMetalLayer")]) {
            @try {
                NSValue *boxed = [NSValue valueWithBytes:&range objCType:@encode(CAFrameRateRange)];
                [layer setValue:boxed forKey:@"preferredFrameRateRange"];
                NSLog(@"[A2-FPS] layer.preferredFrameRateRange = [%.0f, %.0f] preferred=%.0f（screen max=%.0f）",
                      range.minimum, range.maximum, range.preferred, maxFPS);
            } @catch (NSException *e) {
                NSLog(@"[A2-FPS] 设置 preferredFrameRateRange 失败：%@", e.reason);
            }
        }
    }
}

- (instancetype)initWithWindowHandle:(long)window {
    self = [super initWithWindowHandle:window];
    if (self != nil) {
        // ★2026-11-14 用户实测★ 老版本 26.2 是能触摸的，而控件投递代码一字未改
        //   ⇒ 嫌疑落在新输入层接管上。为保证不回归：**默认不接管**，
        //   只有显式 A2InputRouter=1 才启用新层（用于后续验证）。
        const char *flag = getenv("A2InputRouter");
        _a2RouterTakeover = (flag != NULL && strcmp(flag, "1") == 0);
        a2_log_criterion(@"[A2-HOST] 宿主视图就绪 view=%p window=%ld 触摸接管=%d 开关=%s",
                         self, (long) window, (int) _a2RouterTakeover,
                         (flag != NULL) ? flag : "(未设置)");
    }
    return self;
}

- (void)didMoveToWindow {
    [self a2_applyPreferredFrameRate];   // ★120Hz 申请★
    [super didMoveToWindow];
    // ★2026-11-13★ 真机出现 window=nil（控件挂上了但宿主不在窗口里）⇒ 触摸全丢。
    //   这里把每次进出窗口都打出来，能直接看出"有没有挂上、挂到哪个窗口、是不是 key"。
    NSLog(@"[A2-HOST] didMoveToWindow window=%@ key=%d level=%.0f superview=%@",
          self.window ? NSStringFromClass(self.window.class) : @"(nil)",
          (int)(self.window != nil && self.window.isKeyWindow),
          self.window ? self.window.windowLevel : 0,
          self.superview ? NSStringFromClass(self.superview.class) : @"(nil)");
    [self a2_syncRouterSink];

    // ★2026-11-13 真机铁证（lastlog-305 / 1.20.1 lastlog-196）★
    //   :674 didMoveToWindow window=UIWindow key=1   ← 刚挂上
    //   :678 didMoveToWindow window=(nil)            ← 被 presentViewController 移出窗口
    //   :770 仍是 nil ⇒ 之后 GL 照画（声音照出），但图层 inWindow=0 ⇒ 黑屏 + 控件不可见。
    //   ⇒ 脱离窗口就自动重挂（找当前 key window 的根视图），最多试 6 次。
    // ?? present ????????? keyWindow?????? UITransitionView ???
    // present ?????? view ?? gameRoot ????? a2_glfw_window.m??
}

- (void)a2_scheduleWindowRemount {
    if (self.window != nil || self.a2RemountScheduled || self.a2RemountAttempt >= 6) {
        return;
    }
    self.a2RemountScheduled = YES;
    NSUInteger attempt = self.a2RemountAttempt++;
    NSTimeInterval delay = 0.05 * (double)(1u << (attempt > 5 ? 5 : attempt));
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self2 = weakSelf;
        if (self2 == nil) return;
        self2.a2RemountScheduled = NO;
        if (self2.window != nil) return;

        UIWindow *kw = nil;
        for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
            if (![sc isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)sc).windows) {
                if (w.isKeyWindow) { kw = w; break; }
            }
            if (kw != nil) break;
        }
        if (kw == nil) kw = UIApplication.sharedApplication.windows.firstObject;
        UIView *root = kw.rootViewController.view;
        if (root != nil) {
            // addSubview 会自动从旧父视图摘除；重挂后控件仍是 self 的子视图。
            self2.frame = root.bounds;
            [root addSubview:self2];
            [root bringSubviewToFront:self2];
            UIView *controls = nil;
            for (UIView *v in self2.subviews) {
                if ([NSStringFromClass(v.class) isEqualToString:@"A2GameControlsView"]) {
                    controls = v;
                    break;
                }
            }
            if (controls != nil) {
                [self2 bringSubviewToFront:controls];
            }
            // 让渲染层按新窗口/新尺寸重新绑定一次（surface 不重建，只校口径）。
            extern void a2_glfw_window_handle_host_resize(long handle);
            a2_glfw_window_handle_host_resize(self2.glfwWindow);
            a2_log_criterion(@"[A2-HOST] 窗口脱离 ⇒ 第 %lu 次重挂 keyWindow=%p root=%p controls=%d",
                             (unsigned long)(attempt + 1), kw, root, controls != nil);
        }
        if (self2.window == nil) {
            [self2 a2_scheduleWindowRemount];
        }
    });
}


- (void)a2_syncRouterSink {
    // ★2026-11-14 真机铁证★ b1-win（走老直投路径）26.2 能点；s1-binary（本类注册了 sink）
    //   不能点 ⇒ sink 一旦注册就把控件投递改道走了，而那条通道在 metallum 路径上无效。
    //   因此：**没启用新输入层就不注册 sink**（sink 与接管同一个开关）。
    if (!self.a2RouterTakeover) {
        a2_input_router_register_sink(NULL, NULL, NULL);
        if (gA2HostRouterWindow == self.glfwWindow) {
            gA2HostRouterWindow = 0;
        }
        return;
    }
    if (self.window == nil) {
        a2_input_router_register_sink(NULL, NULL, NULL);
        if (gA2HostRouterWindow == self.glfwWindow) {
            gA2HostRouterWindow = 0;
        }
        return;
    }
    if (gA2HostRouterWindow != 0 && gA2HostRouterWindow != self.glfwWindow) {
        a2_log_criterion(@"[A2-INPUT] 路由 sink 换窗口：%ld → %ld（后注册者生效）",
                         gA2HostRouterWindow, self.glfwWindow);
    }
    gA2HostRouterWindow = self.glfwWindow;
    a2_input_router_register_sink(a2_host_router_key, a2_host_router_mouse, a2_host_router_cursor);
}

#pragma mark - 控件层

- (void)a2_attachControls:(UIView *)controls {
    if (controls == nil) {
        return;
    }
    // ★UIKit 只能在主线程★：建窗代码在渲染线程，那里 addSubview 会抛
    //   「Modifications to the layout engine must not be performed from a background thread」。
    if (!NSThread.isMainThread) {
        __weak A2GameHostView *weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            A2GameHostView *host = weakSelf;
            if (host != nil) {
                [host a2_attachControls:controls];
            }
        });
        return;
    }
    // 已在别的父视图上 ⇒ 先摘下来，避免「同一控件层出现在两处」的重复挂载。
    if (controls.superview != nil && controls.superview != self) {
        [controls removeFromSuperview];
    }
    controls.frame = self.bounds;
    controls.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    controls.userInteractionEnabled = YES;
    [self addSubview:controls];
    [self bringSubviewToFront:controls];
    a2_log_criterion(@"[A2-HOST] 控件层已挂到最上层 controls=%@ host=%p bounds=%.0fx%.0f 子视图数=%lu",
                     NSStringFromClass(controls.class), self,
                     self.bounds.size.width, self.bounds.size.height,
                     (unsigned long) self.subviews.count);
}

#pragma mark - 触摸

/// 命中链上是不是控件（UIControl 子类）。
/// 为什么需要：UIKit 通常已经把落在按钮上的触摸直接派给按钮；但当控件
/// userInteractionEnabled=NO / 被 hidden 以外的原因不接收时，触摸会上浮到这里 ——
/// 那时若照常合成左键，就等于「穿透按钮点了一下画面」（游戏里是挖方块/开菜单）。
- (BOOL)a2_touchLandsOnControl:(UITouch *)touch {
    if (touch == nil) {
        return NO;
    }
    CGPoint p = [touch locationInView:self];
    UIView *hit = [self hitTest:p withEvent:nil];
    for (UIView *v = hit; v != nil && v != self; v = v.superview) {
        if ([v isKindOfClass:[UIControl class]]) {
            return YES;
        }
    }
    return NO;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!self.a2RouterTakeover) {
        [super touchesBegan:touches withEvent:event];   // 回退：改造前行为
        return;
    }
    UITouch *t = [touches anyObject];
    if ([self a2_touchLandsOnControl:t]) {
        self.a2ControlTouch = t;
        if (_a2ControlTouchCount < 3) {
            _a2ControlTouchCount++;
            CGPoint p = [t locationInView:self];
            UIView *hit = [self hitTest:p withEvent:nil];
            a2_log_criterion(@"[A2-HOST] 触摸落在控件上 ⇒ 本视图不接管 (%.0f,%.0f) hit=%@",
                             p.x, p.y, NSStringFromClass(hit.class));
        }
        return;
    }
    [super touchesBegan:touches withEvent:event];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!self.a2RouterTakeover) {
        [super touchesMoved:touches withEvent:event];
        return;
    }
    if (self.a2ControlTouch != nil && [touches containsObject:self.a2ControlTouch]) {
        return;   // 这根手指属于控件（拖动按钮/摇杆），不产生视角位移
    }
    [super touchesMoved:touches withEvent:event];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!self.a2RouterTakeover) {
        [super touchesEnded:touches withEvent:event];
        return;
    }
    if (self.a2ControlTouch != nil && [touches containsObject:self.a2ControlTouch]) {
        self.a2ControlTouch = nil;
        return;
    }
    [super touchesEnded:touches withEvent:event];   // 含「快速轻点 ⇒ 一次完整点击」
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!self.a2RouterTakeover) {
        [super touchesCancelled:touches withEvent:event];
        return;
    }
    if (self.a2ControlTouch != nil && [touches containsObject:self.a2ControlTouch]) {
        self.a2ControlTouch = nil;
        return;
    }
    [super touchesCancelled:touches withEvent:event];   // 基类把取消按抬起处理（保证左键能松开）
}

#pragma mark - 出口（唯一）

- (void)postCursor:(CGPoint)p {
    if (!self.a2RouterTakeover) {
        [super postCursor:p];
        return;
    }
    // ★坐标换算只在这里做一次★：点 → 点，不乘 scale（乘 scale = 3 倍偏移）。
    a2_input_post_cursor((double) p.x, (double) p.y);
}

- (void)postButton:(int)button action:(int)action mods:(int)mods {
    if (!self.a2RouterTakeover) {
        [super postButton:button action:action mods:mods];
        return;
    }
    // 路由器不带 mods：现有调用点（触摸合成的左键）mods 恒为 0 ⇒ 语义不变。
    (void) mods;
    a2_input_post_mouse(button, action);
}

@end

// ============================================================================
//  控件层挂载（唯一入口）
// ============================================================================
void a2_host_view_attach_controls(UIView *controls) {
    if (controls == nil) {
        return;
    }
    UIView *hostRaw = (__bridge UIView *) a2_glfw_window_game_view();
    if (hostRaw == nil) {
        a2_log_criterion(@"[A2-HOST] 控件层挂载失败：还没有游戏宿主视图（controls=%@）",
                         NSStringFromClass(controls.class));
        return;
    }
    if (![hostRaw isKindOfClass:[A2GameHostView class]]) {
        // 明确报出来，不要悄悄挂到别的视图上（那是「控件看不见/点不到」的典型来源）。
        a2_log_criterion(@"[A2-HOST] 控件层挂载失败：宿主视图不是 A2GameHostView（实际=%@）",
                         NSStringFromClass(hostRaw.class));
        return;
    }
    [(A2GameHostView *) hostRaw a2_attachControls:controls];
}
