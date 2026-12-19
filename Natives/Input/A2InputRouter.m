// ============================================================================
//  Natives/Input/A2InputRouter.m
//  Air2 —— 合成输入的【唯一出口】· 实现
// ----------------------------------------------------------------------------
//  内部只保留一个 sink 指针（三个函数指针视作一组，同进同出）。
//  未注册时退化为改造前的旧路径 —— 保证「关掉路由器 = 回到原来」，
//  这是 A2InputRouter=0 回退开关能成立的前提（1.20.1 / MG 路径不许回归）。
//
//  线程：投递方都在主线程（触摸 / 控件按钮）；sink 内部只做事件入队（a2_glfw_event_post
//  自带锁），所以本模块不加锁 —— 保证「谁调它」一眼可查，不引第二把锁。
// ============================================================================
#import "A2InputRouter.h"
#import "a2_glfw_input.h"       // 旧路径：a2_glfw_input_post_*（退化用）
#import "a2_glfw_window.h"      // a2_glfw_window_current_handle（退化时定位窗口）
#import "a2_log.h"
#import "A2InputEngine.h"   // [INPUT-UNIFY] 引擎接管时控件输入走触屏源

/// 唯一 sink（未注册时全为 NULL）。
static A2InputKeyFn    gA2RouterKey    = NULL;
static A2InputMouseFn  gA2RouterMouse  = NULL;
static A2InputCursorFn gA2RouterCursor = NULL;

/// 退化路径只打一条判据（否则每个按键一行，日志会被刷爆）。
static int gA2RouterFallbackLogged = 0;

void a2_input_router_register_sink(A2InputKeyFn key, A2InputMouseFn mouse, A2InputCursorFn cursor) {
    BOOL had = (gA2RouterKey != NULL || gA2RouterMouse != NULL || gA2RouterCursor != NULL);
    gA2RouterKey    = key;
    gA2RouterMouse  = mouse;
    gA2RouterCursor = cursor;
    BOOL has = (key != NULL || mouse != NULL || cursor != NULL);
    if (has != had) {   // 只在「态变了」时打一行，重复注册不刷屏
        a2_log_criterion(@"[A2-INPUT] 路由 sink %@（key=%p mouse=%p cursor=%p）",
                         has ? @"已接管" : @"已注销（回到旧路径）",
                         (void *) key, (void *) mouse, (void *) cursor);
    }
}

/// 退化：取「当前游戏窗口」句柄（最近创建的那个）。
static long a2_router_fallback_window(void) {
    long win = a2_glfw_window_current_handle();
    if (!gA2RouterFallbackLogged) {
        gA2RouterFallbackLogged = 1;
        a2_log_criterion(@"[A2-INPUT] sink 未注册 ⇒ 退化旧路径 window=%ld", win);
    }
    return win;
}

void a2_input_post_key(int key, int down) {
    // [INPUT-UNIFY] 引擎接管 ⇒ 控件按键 = 触屏源，进映射表
    if (a2_input_engine_is_enabled()) {
        a2_input_touch_button(key, NULL, down);
        return;
    }
    if (gA2RouterKey != NULL) {
        gA2RouterKey(key, down ? 1 : 0);
        return;
    }
    a2_glfw_input_post_key(a2_router_fallback_window(), key, down ? 1 : 0);
}

void a2_input_post_mouse(int button, int down) {
    // [INPUT-UNIFY] 引擎接管 ⇒ 控件攻击/使用键 = 触屏源（负 code 区分鼠标）
    if (a2_input_engine_is_enabled()) {
        a2_input_touch_button(-1000 - button, NULL, down);
        return;
    }
    if (gA2RouterMouse != NULL) {
        gA2RouterMouse(button, down ? 1 : 0);
        return;
    }
    a2_glfw_input_post_mouse_button(a2_router_fallback_window(), button, down ? 1 : 0);
}

void a2_input_post_cursor(double x, double y) {
    if (gA2RouterCursor != NULL) {
        gA2RouterCursor(x, y);
        return;
    }
    a2_glfw_input_post_cursor(a2_router_fallback_window(), x, y);
}

void a2_input_post_cursor_delta(double dx, double dy) {
    a2_glfw_input_post_cursor_delta(a2_router_fallback_window(), dx, dy);
}
