// ============================================================================
//  Natives/Input/A2InputEngine.m
//  Air2 —— 统一输入映射后端 [INPUT-UNIFY] · 引擎实现
// ----------------------------------------------------------------------------
//  ★关键设计：按下时解算，松开时复用★
//    同一个源键按下时查表得到目标，松开时必须发同一个目标的 RELEASE。
//    若松开时重查表，用户"按着 W 时改绑 W"会导致原键永远抬不起来（卡键）。
//  ★多源同落点引用计数★：两个源映射到同一目标时，只发一次 PRESS，
//    全部松开后才发 RELEASE。
//  ★鼠标移动四向★：按下期间按固定频率投递 cursor_delta；
//    松开时停。摇杆（轴）超过死区当作持续按下对应方向。
// ============================================================================
#import "A2InputEngine.h"
#import "A2InputDefs.h"
#import "A2InputMapping.h"
#import "a2_glfw_input.h"
#import "a2_glfw_window.h"
#import "a2_log.h"
#include <math.h>

/// 全局状态（主线程访问，不加锁）
static int    gEnabled = 0;
static long   gWindow = 0;
static double gMouseStep = 14.0;      ///< 鼠标四向每次移动步长（逻辑点）
static double gAxisDeadzone = 0.45;   ///< 摇杆死区

/// 按下集合：源键 → 目标（按下时解算，松开复用）
/// 键格式："s:<source>:<code>" 或 "s:<source>:id:<identifier>"
static NSMutableDictionary<NSString *, NSArray *> *gHeld = nil;
/// 目标引用计数："t:<kind>:<code>" → @(count)
static NSMutableDictionary<NSString *, NSNumber *> *gTargetRefs = nil;
/// 鼠标移动按下中的方向集合（NSMutableSet of NSNumber）
static NSMutableSet<NSNumber *> *gMouseMoves = nil;

static NSString *SourceKey(A2InputSource s, int code, NSString *ident) {
    if (ident.length > 0) return [NSString stringWithFormat:@"s:%ld:id:%@", (long) s, ident];
    return [NSString stringWithFormat:@"s:%ld:%d", (long) s, code];
}
static NSString *TargetKey(A2InputTargetKind k, int code) {
    return [NSString stringWithFormat:@"t:%ld:%d", (long) k, code];
}

static void EnsureState(void) {
    if (!gHeld) gHeld = [NSMutableDictionary dictionary];
    if (!gTargetRefs) gTargetRefs = [NSMutableDictionary dictionary];
    if (!gMouseMoves) gMouseMoves = [NSMutableSet set];
}

static long ResolveWindow(void) {
    return gWindow != 0 ? gWindow : a2_glfw_window_current_handle();
}

/// 投递一个目标动作（down=1/0）
static void EmitTarget(A2InputTargetKind kind, int code, int down, int mods) {
    long w = ResolveWindow();
    switch (kind) {
        case A2InputTargetKey:
            a2_glfw_input_post_key(w, code, down);
            break;
        case A2InputTargetMouseButton:
            a2_glfw_input_post_mouse_button(w, code, down);
            break;
        case A2InputTargetMouseMove:
            // 鼠标移动是"持续按下"：按下时加入集合，松开时移除。
            if (down) [gMouseMoves addObject:@(code)];
            else [gMouseMoves removeObject:@(code)];
            break;
        case A2InputTargetChar:
            if (down) a2_glfw_input_post_char(w, code, mods);
            break;
    }
}

/// 每帧（或按固定间隔）推进鼠标四向——由 gamepad axis  poll 触发
static void PumpMouseMoves(void) {
    if (gMouseMoves.count == 0) return;
    double dx = 0, dy = 0;
    if ([gMouseMoves containsObject:@(A2MouseMoveUp)])    dy -= gMouseStep;
    if ([gMouseMoves containsObject:@(A2MouseMoveDown)])  dy += gMouseStep;
    if ([gMouseMoves containsObject:@(A2MouseMoveLeft)])  dx -= gMouseStep;
    if ([gMouseMoves containsObject:@(A2MouseMoveRight)]) dx += gMouseStep;
    if (dx != 0 || dy != 0) a2_glfw_input_post_cursor_delta(ResolveWindow(), dx, dy);
}

/// 鼠标四向的持续泵（60Hz）：懒启动一次，集合空时零开销。
static void EnsureMousePump(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                        dispatch_get_main_queue());
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0),
                                  (uint64_t)(0.016 * NSEC_PER_SEC),
                                  (uint64_t)(0.004 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(timer, ^{ PumpMouseMoves(); });
        dispatch_resume(timer);
    });
}

/// 统一源入口：解算 + 防卡键
static void HandleSource(A2InputSource source, int code, NSString *ident, int down, int mods) {
    EnsureState();
    NSString *sk = SourceKey(source, code, ident);
    if (down) {
        if (gHeld[sk]) return;   // 重复按下忽略
        A2InputMapping *m = [[A2InputMappingTable shared] mappingForSource:source code:code identifier:ident];
        if (!m) {
            // 键盘/触屏无映射 ⇒ 直通（保持原有行为）
            if (source == A2InputSourceKeyboard) {
                EmitTarget(A2InputTargetKey, code, 1, mods);
                gHeld[sk] = @[ @(A2InputTargetKey), @(code), @(mods) ];
            } else if (source == A2InputSourceTouch && ident.length == 0) {
                // 触屏按钮无映射 ⇒ 忽略（触屏空白走 cursor，不在这里）
            }
            return;
        }
        A2InputTargetKind tk = m.targetKind;
        int tc = m.targetCode;
        EmitTarget(tk, tc, 1, mods);
        gHeld[sk] = @[ @(tk), @(tc), @(mods) ];
        NSString *tkstr = TargetKey(tk, tc);
        gTargetRefs[tkstr] = @(gTargetRefs[tkstr].integerValue + 1);
        if (tk == A2InputTargetMouseMove) PumpMouseMoves();
    } else {
        NSArray *info = gHeld[sk];
        if (!info) return;
        [gHeld removeObjectForKey:sk];
        A2InputTargetKind tk = (A2InputTargetKind) [info[0] integerValue];
        int tc = [info[1] intValue];
        int m0 = [info[2] intValue];
        NSString *tkstr = TargetKey(tk, tc);
        int ref = gTargetRefs[tkstr].integerValue - 1;
        if (ref > 0) { gTargetRefs[tkstr] = @(ref); return; }
        [gTargetRefs removeObjectForKey:tkstr];
        EmitTarget(tk, tc, 0, m0);
    }
}

#pragma mark - 公开 API

void a2_input_engine_set_enabled(int enabled) {
    gEnabled = enabled ? 1 : 0;
    if (gEnabled) {
        EnsureMousePump();
        // 引擎接管 ⇒ 启动手柄源（GCController 监听）
        id src = [NSClassFromString(@"A2GamepadSource") performSelector:@selector(shared)];
        if ([src respondsToSelector:@selector(start)]) [src performSelector:@selector(start)];
    } else {
        a2_input_engine_release_all();
    }
    a2_log_criterion(@"[A2-INPUT] 统一引擎 %@（映射 %lu 条，手柄直通=%s）",
                     gEnabled ? @"已接管" : @"已关闭",
                     (unsigned long) [A2InputMappingTable shared].mappings.count,
                     [A2InputMappingTable shared].gamepadPassthrough ? "YES" : "NO");
}

int a2_input_engine_is_enabled(void) { return gEnabled; }
void a2_input_engine_set_window(long window) { gWindow = window; }

void a2_input_key(int key, int down, int mods) {
    if (!gEnabled) { a2_glfw_input_post_key(ResolveWindow(), key, down); return; }
    HandleSource(A2InputSourceKeyboard, key, nil, down, mods);
}

void a2_input_char(int cp, int mods) {
    a2_glfw_input_post_char(ResolveWindow(), cp, mods);
}

void a2_input_touch_button(int code, const char *ident, int down) {
    NSString *identifier = ident ? [NSString stringWithUTF8String:ident] : nil;
    if (!gEnabled) return;   // 触屏按钮走老路径（控件层直接发）
    HandleSource(A2InputSourceTouch, code, identifier, down, 0);
}

void a2_input_cursor(double x, double y) { a2_glfw_input_post_cursor(ResolveWindow(), x, y); }
void a2_input_cursor_delta(double dx, double dy) { a2_glfw_input_post_cursor_delta(ResolveWindow(), dx, dy); }
void a2_input_mouse_button(int button, int down) { a2_glfw_input_post_mouse_button(ResolveWindow(), button, down); }

void a2_input_gamepad_button(int button, int down) {
    if (!gEnabled) return;
    A2InputMappingTable *table = [A2InputMappingTable shared];
    if (table.gamepadPassthrough) {
        // 直通：手柄按键直接当键盘键下发（让 mod 自己处理手柄）
        a2_glfw_input_post_key(ResolveWindow(), button, down);
        return;
    }
    HandleSource(A2InputSourceGamepad, button, nil, down, 0);
}

void a2_input_gamepad_axis(int axis, double value) {
    if (!gEnabled || fabs(value) < gAxisDeadzone) return;
    // 摇杆轴 → 4 向离散按下（与 D-pad 共用同一套映射）
    int dir = -1;
    if (axis == A2GamepadAxisLeftX || axis == A2GamepadAxisRightX) {
        dir = value > 0 ? A2MouseMoveRight : A2MouseMoveLeft;
    } else if (axis == A2GamepadAxisLeftY || axis == A2GamepadAxisRightY) {
        dir = value > 0 ? A2MouseMoveDown : A2MouseMoveUp;
    }
    if (dir < 0) return;
    // 轴是"持续信号"：只在方向变化时发按下/抬起
    static int lastAxisDir = -1;
    if (dir != lastAxisDir) {
        if (lastAxisDir >= 0) a2_input_gamepad_button(lastAxisDir + 11, 0); // 上一方向抬起（D-pad 编号）
        a2_input_gamepad_button(dir + 11, 1);
        lastAxisDir = dir;
    }
    PumpMouseMoves();
}

void a2_input_engine_release_all(void) {
    EnsureState();
    for (NSArray *info in gHeld.allValues) {
        EmitTarget((A2InputTargetKind)[info[0] integerValue], [info[1] intValue], 0, [info[2] intValue]);
    }
    [gHeld removeAllObjects];
    [gTargetRefs removeAllObjects];
    [gMouseMoves removeAllObjects];
}
