// ============================================================================
//  Natives/Input/a2_controls_overlay.m
//  Air2 —— ★SDL 版（26.3+）的控件覆盖层★
// ----------------------------------------------------------------------------
//  问题：26.3 走 SDL 窗口栈，我们那条「GLFW 建窗时顺带把控件加到宿主视图」的路径
//        根本不会执行 ⇒ 整份日志没有任何 [A2-CONTROLS]，控件压根没被创建。
//
//  做法：启动后台链之后，主动在主窗口上建一层控件（window 句柄传 0：不向 GLFW 派发，
//        事件统一走 a2_sdl_input 的 SDL 镜像），并每 2 秒重挂一次（SDL 之后会再建/换
//        窗口，把我们的层压下去）。
//
//  幂等：宿主视图里已经存在 A2GameControlsView 就直接返回，不会出现第二层。
// ============================================================================

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "A2GameControlsView.h"

static __weak A2GameControlsView *gA2SdlControls = nil;
static BOOL gA2SdlControlsScheduled = NO;

#pragma mark - ★关键修复★ SDL 视图的 hitTest 被改成了无条件返回 nil

// Amethyst 版 libSDL3 把 -[SDL_uikitview hitTest:withEvent:] 实现成了：
//     mov x0, #0        ; return nil
//     ret
// 老 Air 是故意这么做的：它把 SDL 视图嵌进宿主的 ControlLayout，触摸统一由宿主
// 收走。但 Air2 的宿主没有 ControlLayout（日志：embed: ControlLayout not found
// in host window / embedded=0），SDL 自建 UIWindow 后：
//   · SDL 根视图 hitTest 返回 nil ⇒ 系统直接丢弃触摸
//   · 我们挂在它下面的控件层也永远不会被 UIKit 遍历到
// 表现就是「整块屏幕点哪都没反应」，日志里连一次 hitTest/触摸命中都没有。
//
// 这里把该方法恢复成标准 UIView 命中测试：空白落到 SDL 视图（走 SDL 原生触摸），
// 按钮落到控件层。只对 SDL 自建窗口生效，不影响宿主嵌入路径。
static UIView *a2_sdl_standard_hit_test(UIView *self, SEL _cmd, CGPoint point, UIEvent *event) {
    if (self.hidden || !self.userInteractionEnabled || self.alpha <= 0.01) return nil;
    if (![self pointInside:point withEvent:event]) return nil;

    for (UIView *sub in [self.subviews reverseObjectEnumerator]) {
        CGPoint p = [sub convertPoint:point fromView:self];
        UIView *hit = [sub hitTest:p withEvent:event];
        if (hit != nil) return hit;
    }
    return self;
}

static int gA2SdlHitTestProbe = 0;
static BOOL gA2WindowListLogged = NO;

static void a2_sdl_restore_view_hit_testing(void) {
    static BOOL done = NO;
    if (done) return;

    Class cls = NSClassFromString(@"SDL_uikitview");
    if (cls == nil) return;      // SDL 还没加载，下一次 tick 再试

    SEL sel = @selector(hitTest:withEvent:);
    Method m = class_getInstanceMethod(cls, sel);
    if (m == NULL) return;

    IMP old = method_getImplementation(m);
    if (old == (IMP)a2_sdl_standard_hit_test) {
        done = YES;
        return;
    }
    method_setImplementation(m, (IMP)a2_sdl_standard_hit_test);
    done = YES;
    NSLog(@"[A2-TOUCH] SDL_uikitview hitTest 已恢复标准命中测试 (class=%@ old=%p new=%p)",
          NSStringFromClass(cls), (void *)old, (void *)a2_sdl_standard_hit_test);
}

/// 打一条自检：确认补丁后根视图的 hitTest 不再返回 nil。
static void a2_sdl_hit_test_probe(UIView *host) {
    if (host == nil || gA2SdlHitTestProbe >= 3) return;
    gA2SdlHitTestProbe++;

    CGPoint center = CGPointMake(CGRectGetMidX(host.bounds), CGRectGetMidY(host.bounds));
    CGPoint corner = CGPointMake(12.0, CGRectGetMaxY(host.bounds) - 12.0);
    UIView *hitC = [host hitTest:center withEvent:nil];
    UIView *hitL = [host hitTest:corner withEvent:nil];
    NSLog(@"[A2-TOUCH] 自检 host=%@ bounds=%@ center=%@ corner=%@",
          NSStringFromClass(host.class), NSStringFromCGRect(host.bounds),
          hitC != nil ? NSStringFromClass(hitC.class) : @"nil",
          hitL != nil ? NSStringFromClass(hitL.class) : @"nil");
}

/// 在 view 树里找现成的控件层（避免重复创建）
static A2GameControlsView *a2_find_controls(UIView *root) {
    if (root == nil) return nil;
    if ([root isKindOfClass:[A2GameControlsView class]]) return (A2GameControlsView *)root;
    for (UIView *sub in root.subviews) {
        A2GameControlsView *hit = a2_find_controls(sub);
        if (hit != nil) return hit;
    }
    return nil;
}

/// 当前最顶层的可见窗口（SDL 的窗口通常也是普通 UIWindow）
/// ★控件覆盖层专用★：把控件层挂到「所有窗口里最高的那一层」，才不会被后建的画面窗压住。
/// ★GL 宿主表面不用这个★ —— 层级高 ≠ 在画面上：真机（1.20.1 + MobileGlues）它选中了一个
/// level=0 的辅助窗，上下文全绿、帧回调连发、屏幕纯黑（见下面的 a2_main_window）。
UIWindow *a2_top_visible_window(void) {
    UIWindow *top = nil;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.isHidden || w.alpha < 0.01 || w.bounds.size.width <= 1) continue;
        if (top == nil || w.windowLevel >= top.windowLevel) top = w;
    }
    return top ?: UIApplication.sharedApplication.keyWindow;
}

/// ★主窗口★（★GL 宿主表面专用口径★）—— drawable 必须挂在真正被合成到屏幕上的那个窗口上。
/// 优先级（逐级回落，每一级都如实可查）：
///   ① 前台活跃 UIWindowScene 的 keyWindow
///   ② 该 scene 的 windows 里 isKeyWindow 的那一个
///   ③ 全量窗口里 isKeyWindow 的那一个
///   ④ 兜底：现有「最顶层可见窗口」（若连 keyWindow 都没有，就只能用它，不假装挑到了主窗口）
/// ★为什么不是「最顶层可见窗口」★：那个口径按 windowLevel 取高，会选到层级更高但不在
///   画面栈里的辅助窗（真机日志：level=0、bounds=874x402、实现回报的 drawable 也只有
///   874x402 ⇒ 帧都画进了被遮住/未上屏的那层）。MC 侧的 GLFW 画面窗本身就是 keyWindow
///   （Natives/Input/a2_glfw_window.m 复用它并把层级抬到 StatusBar+1），所以主窗口才是它。
UIWindow *a2_main_window(void) {
    UIWindowScene *activeScene = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        if (scene.activationState == UISceneActivationStateForegroundActive) {
            activeScene = (UIWindowScene *)scene;
            break;
        }
    }
    // ① 前台活跃 scene 的 keyWindow（`UIWindowScene.keyWindow` 是 iOS 15+ 才有 ⇒ 加版本守卫，
    //    14.x 落到 ② 的 `isKeyWindow` 扫描 —— 两者语义相同，不是降级替代）
    if (@available(iOS 15.0, *)) {
        if (activeScene.keyWindow != nil) return activeScene.keyWindow;
    }
    for (UIWindow *w in activeScene.windows) {                        // ②
        if (w.isKeyWindow) return w;
    }
    for (UIWindow *w in UIApplication.sharedApplication.windows) {    // ③
        if (w.isKeyWindow) return w;
    }
    return a2_top_visible_window();                                   // ④
}

/// SDL 自己的窗口（rootViewController 类名含 SDL_uikitviewcontroller）。
/// 为什么优先它：iOS 26 的键盘/跟踪窗口（UITrackingWindowView 等）可能层级更高，
/// 但它们不是游戏窗口；控件挂上去后空白触摸会被那个窗口丢弃，游戏反而收不到。
static UIWindow *a2_sdl_window(void) {
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.isHidden || w.alpha < 0.01 || w.bounds.size.width <= 1) continue;
        NSString *rc = NSStringFromClass(w.rootViewController.class);
        if ([rc containsString:@"SDL_uikitviewcontroller"]) return w;
    }
    return nil;
}

static UIWindow *a2_top_window(void) {
    return a2_sdl_window() ?: a2_top_visible_window();
}

static void a2_sdl_controls_tick(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ a2_sdl_controls_tick(); });
        return;
    }

    // ★先修 SDL 根视图的命中测试★，否则下面挂上去的控件层也不会收到触摸。
    a2_sdl_restore_view_hit_testing();

    if (!gA2WindowListLogged) {
        gA2WindowListLogged = YES;
        for (UIWindow *w in UIApplication.sharedApplication.windows) {
            NSLog(@"[A2-TOUCH] window=%@ level=%.1f hidden=%d alpha=%.2f bounds=%@ rootVC=%@",
                  NSStringFromClass(w.class), w.windowLevel, w.isHidden ? 1 : 0, w.alpha,
                  NSStringFromCGRect(w.bounds), NSStringFromClass(w.rootViewController.class));
        }
    }

    UIWindow *top = a2_top_window();
    UIView *host = top.rootViewController.view ?: top;
    if (host == nil) return;

    a2_sdl_hit_test_probe(host);

    A2GameControlsView *cv = gA2SdlControls;
    if (cv == nil) cv = a2_find_controls(host);
    if (cv == nil) {
        cv = [[A2GameControlsView alloc] initWithWindowHandle:0];
        // 事件走 SDL 镜像：把 window 置 0 后，GLFW 那条路自然会空转
        cv.frame = host.bounds;
        cv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        gA2SdlControls = cv;
        NSLog(@"[A2-CONTROLS] SDL 版控件层已创建（host=%@ bounds=%.0fx%.0f）",
              NSStringFromClass(host.class), host.bounds.size.width, host.bounds.size.height);
    }
    if (cv.superview != host) {
        cv.frame = host.bounds;
        [cv removeFromSuperview];
        [host addSubview:cv];
        NSLog(@"[A2-CONTROLS] SDL 版控件层已挂到 %@", NSStringFromClass(host.class));
    }
    [host bringSubviewToFront:cv];
}

/// 启动后台链之后调用一次：立刻建，并在 1s/3s/6s/10s 重挂（SDL 窗口可能出现得晚）
void a2_controls_overlay_start_for_sdl(void) {
    if (gA2SdlControlsScheduled) return;
    gA2SdlControlsScheduled = YES;

    dispatch_async(dispatch_get_main_queue(), ^{ a2_sdl_controls_tick(); });
    for (NSNumber *delay in @[@1.0, @2.0, @3.0, @4.0, @5.0, @6.0, @8.0, @10.0, @12.0, @15.0, @20.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ a2_sdl_controls_tick(); });
    }
}
