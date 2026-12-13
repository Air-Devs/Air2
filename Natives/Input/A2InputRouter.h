// ============================================================================
//  Natives/Input/A2InputRouter.h
//  Air2 —— 合成输入的【唯一出口】（键 / 鼠标键 / 光标）
// ----------------------------------------------------------------------------
//  存在理由：改造前「合成输入」有四条路径各自直达事件总线，优先级没有定义、
//  互相打架（真机症状：按钮点了没反应 / 一次点击发两次 / 菜单点不动）：
//    ① 画面层触摸    A2GlfwView(touches*) → postCursor/postButton → 事件总线
//    ② 控件层按钮    A2GameControlsView  → a2_glfw_input_post_key/_post_mouse_button
//    ③ 滚轮 pan 手势 A2GlfwView(a2_scroll:) → A2_GLFW_EVENT_SCROLL
//    ④ 焦点模拟补发  a2_glfw_force_focus_once → A2_GLFW_EVENT_WINDOW_FOCUS
//  本模块只做一件事：把 ①② 收成「一个 sink + 三个投递函数」，从此外面的代码
//  不再直接碰事件总线。③④ 不是键/鼠标键/光标（SCROLL / WINDOW_FOCUS），不属于
//  本条通道，仍走原路 —— 所以本文件不提供它们，也不包装它们（避免造没人调的接口）。
//
//  ★单位★ 光标坐标 = 逻辑点(point)，与 `-locationInView:` 同源；
//    ★不要乘屏幕 scale★（实测乘 scale 会变成 3 倍偏移，见 a2_glfw_input.m）。
//    换算只在本层做一次，调用方给什么就是什么。
//
//  ★退化（未注册 sink 时）★ 三个投递函数分别退化为
//    a2_glfw_input_post_key / _post_mouse_button / _post_cursor，
//    window 取 a2_glfw_window_current_handle() ⇒ 与改造前完全同一条路。
//    回退开关 A2InputRouter=0 就靠这条：宿主视图不接管触摸，控件仍能发键。
// ============================================================================
#ifndef A2_INPUT_ROUTER_H
#define A2_INPUT_ROUTER_H

#ifdef __cplusplus
extern "C" {
#endif

// sink 签名：down = 1 按下 / 0 抬起；cursor 单位 = 逻辑点（相对宿主视图左上角）。
typedef void (*A2InputKeyFn)(int key, int down);
typedef void (*A2InputMouseFn)(int button, int down);
typedef void (*A2InputCursorFn)(double x, double y);

/// 注册唯一 sink（三者同进同出：任一为 NULL 即整组视作未注册）。
/// 调用点：Natives/Input/A2GameHostView.m 的 `-a2_syncRouterSink`（视图进/离窗口各一次）。
/// ★只保留一份★：后注册者生效（本层只跑一个游戏窗口，见 A2_GLFW_MAX_WINDOWS 的实际用法）。
void a2_input_router_register_sink(A2InputKeyFn key, A2InputMouseFn mouse, A2InputCursorFn cursor);

/// 合成一次按键（GLFW 键码；down = 1 按下 / 0 抬起）。
/// 调用点：Natives/Input/A2GameControlsView.m 的控件动作（原 a2_glfw_input_post_key 的每一处）。
void a2_input_post_key(int key, int down);

/// 合成一次鼠标键（GLFW 编号：0 = 左 1 = 右；down = 1 按下 / 0 抬起）。
/// 调用点：A2GameControlsView.m 的攻击/使用；A2GameHostView.m 的 `-postButton:action:mods:`
///        （触摸合成的左键：0.25s 长按 / 轻点一次点击）。
void a2_input_post_mouse(int button, int down);

/// 合成一次光标位置（逻辑点）。
/// 调用点：A2GameHostView.m 的 `-postCursor:`（触摸绝对位置 / 抓取模式的增量累积值）。
void a2_input_post_cursor(double x, double y);

/// 按增量投递 cursor（抓取模式用）。
void a2_input_post_cursor_delta(double dx, double dy);

#ifdef __cplusplus
}
#endif

#endif /* A2_INPUT_ROUTER_H */
