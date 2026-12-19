// ============================================================================
//  Natives/Input/A2InputEngine.h
//  Air2 —— 统一输入映射后端 [INPUT-UNIFY] · 引擎（三源统一入口）
// ----------------------------------------------------------------------------
//  三源（触屏 / 键盘 / 手柄）通过本文件的函数直入，不再各自找事件总线。
//  引擎做两件事：
//    ① 查 A2InputMappingTable 把源按键解算成目标
//    ② 投递到 GLFW 事件总线（a2_glfw_input_post_*）
//
//  ★接管开关★：默认关闭（a2_input_engine_set_enabled(NO)）。
//    关闭时所有入口退化为老路径（键盘/触屏/按键直投），与 merge14-ui 现状一致 ——
//    真机已验证 metallum 路径上"新 sink 通道"无效，默认不能改这个行为。
//    用户在设置里配了映射 / 开了手柄直通 ⇒ 自动启用接管。
//
//  ★手柄直通★：开启后手柄按键直接以 GLFW 键码下发（不查表），
//    让 mod 自己的手柄支持接管（如 Controllable / HoloAPI）。
// ----------------------------------------------------------------------------
#ifndef A2_INPUT_ENGINE_H
#define A2_INPUT_ENGINE_H

#ifdef __cplusplus
extern "C" {
#endif

/// 引擎总开关（默认关；有映射或手柄直通时由设置侧打开）
void a2_input_engine_set_enabled(int enabled);
int  a2_input_engine_is_enabled(void);

/// 窗口句柄（引擎投递目标；0 = 取当前窗口）
void a2_input_engine_set_window(long window);

/// ── 三源统一入口 ──────────────────────────────────────────────

/// 键盘按键（GLFW 键码，down=1/0，mods=GLFW 修饰位）
void a2_input_key(int key, int down, int mods);

/// 键盘字符（Unicode 码点；CHAR 天然不参与改绑，直接投递）
void a2_input_char(int codepoint, int mods);

/// 触屏按钮 / 虚拟控件（identifier 为 nil 时用 code）
void a2_input_touch_button(int code, const char * _Nullable identifier, int down);

/// 触屏/光标位置
void a2_input_cursor(double x, double y);
void a2_input_cursor_delta(double dx, double dy);

/// 鼠标按键（GLFW 编号 0/1/2）
void a2_input_mouse_button(int button, int down);

/// 手柄按键（A2GamepadButton 编号）
void a2_input_gamepad_button(int button, int down);

/// 手柄摇杆/轴（value -1..1；死区 + 4 向离散化后查表）
void a2_input_gamepad_axis(int axis, double value);

/// 退后台 / 窗口销毁 ⇒ 抬起所有仍按着的键（防卡键）
void a2_input_engine_release_all(void);

#ifdef __cplusplus
}
#endif
#endif /* A2_INPUT_ENGINE_H */
