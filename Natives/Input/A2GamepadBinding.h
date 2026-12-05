// ============================================================================
//  Natives/Input/A2GamepadBinding.h
//  Air2 —— 物理手柄的按键绑定与按下状态（纯逻辑，可单测）
// ----------------------------------------------------------------------------
//  为什么单独一层：手柄真正会错的地方是"按下/抬起的配对"，不是 GCController 回调。
//  配对错了的表现是「松手了还在走」「按一次触发两次」——真机上极难复现，
//  但在单测里几行就能造出来。
//
//  与 Pojav 原实现的三个差别（都是修 bug，不是改手感）：
//    1. ★未初始化 keycode★  Pojav 的 `int keycode;` 在映射表没命中时是栈上垃圾值，
//       switch 会走到随机分支。这里改成"没绑定 ⇒ 不投递 + 留痕一次"。
//    2. ★同落点引用计数★  两个按钮映射同一个键时，先松一个不能抬（否则按住 A 走、
//       再按 B 同键、松 B 就停了）。Pojav 没有计数，靠调用方自觉。
//    3. ★全量重算而非增量★ 每次状态变化后重算所有落点的按下数，再与上次比较。
//       增量更新在"同一个键被多处按"时必然漏 release，全量重算不会。
//
//  按钮编号与 `feat/input-map` 的 A2GamepadButton 一致（0..14），
//  将来并入统一映射层时不需要翻译。
// ============================================================================
#ifndef A2_GAMEPAD_BINDING_H
#define A2_GAMEPAD_BINDING_H

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 手柄按钮编号。数值与 `feat/input-map` 的 `A2GamepadButton` 逐项对齐。
typedef enum {
    A2GamepadButtonA           = 0,
    A2GamepadButtonB           = 1,
    A2GamepadButtonX           = 2,
    A2GamepadButtonY           = 3,
    A2GamepadButtonLeftBumper  = 4,
    A2GamepadButtonRightBumper = 5,
    A2GamepadButtonBack        = 6,
    A2GamepadButtonStart       = 7,
    A2GamepadButtonGuide       = 8,
    A2GamepadButtonLeftThumb   = 9,
    A2GamepadButtonRightThumb  = 10,
    A2GamepadButtonDPadUp      = 11,
    A2GamepadButtonDPadRight   = 12,
    A2GamepadButtonDPadDown    = 13,
    A2GamepadButtonDPadLeft    = 14,
    A2GamepadButtonCount       = 15,
} A2GamepadButtonID;

/// 落点类型：键盘键 或 鼠标键。
/// 分开是因为游戏侧收到的通道不同（`a2_input_post_key` vs `a2_input_post_mouse`），
/// 混成一个 int 迟早会把"鼠标左键 0"和"GLFW 键码 0"搞混。
typedef enum {
    A2GamepadTargetKindKey   = 0,
    A2GamepadTargetKindMouse = 1,
} A2GamepadTargetKind;

typedef struct {
    A2GamepadTargetKind kind;
    int code;
} A2GamepadTarget;

/// 一个按钮的绑定结果：最多 3 个落点（一个按钮同时按多个键的场景，例如
/// 「攻击」= 左键 + 潜行的某些整合包）。
#define A2GamepadMaxTargetsPerButton 3

typedef struct {
    int count;
    A2GamepadTarget targets[A2GamepadMaxTargetsPerButton];
} A2GamepadBinding;

/// 按下状态。按位记录 15 个按钮 + 上次各落点的引用计数。
typedef struct {
    unsigned int heldMask;                       ///< bit i = 按钮 i 当前按下
    int lastRefCount[A2GamepadButtonCount * 3];  ///< 上次各落点的按下数（按 (kind,code) 归并后）
    int lastRefCountCount;
    A2GamepadTarget lastTargets[A2GamepadButtonCount * 3];
} A2GamepadState;

/// 默认绑定。**这是默认值，不是唯一值** —— 将来读用户配置时覆盖它。
/// 取值依据：Minecraft 手柄惯例（A 跳 / B 潜行 / X 背包 / Y 丢弃 /
/// LB 攻击 / RB 使用 / Start 菜单 / Back 玩家列表 / DPad 方向键）。
/// @return 绑定条目数；未绑定的按钮（Guide、摇杆按、部分 DPad）不返回。
int A2GamepadDefaultBindings(A2GamepadBinding bindings[A2GamepadButtonCount]);

/// 取某个按钮的绑定。未绑定返回 count = 0（**不是**随机值）。
A2GamepadBinding A2GamepadBindingForButton(const A2GamepadBinding bindings[A2GamepadButtonCount],
                                           int button);

/// 清零状态。会话开始 / 结束 / 切后台时调用。
void A2GamepadStateReset(A2GamepadState *state);

/// 应用一个按钮的按下/抬起，输出需要投递的差异事件。
///
/// 调用方拿到 out 后逐个投递（press/release 各一次），这样"哪些键该按、哪些该松"
/// 全部由这一处决定，GCController 回调里不需要任何状态判断。
///
/// @param state   跨调用保持的状态。
/// @param button  0..14；越界直接返回 0（不崩）。
/// @param pressed 非 0 = 按下。
/// @param out     输出缓冲，容量 >= A2GamepadButtonCount * 3。
/// @param maxOut  缓冲容量。
/// @return 需要投递的事件数；0 表示状态没变（重复按下 / 重复抬起）。
int A2GamepadStateApply(A2GamepadState *state,
                        const A2GamepadBinding bindings[A2GamepadButtonCount],
                        int button,
                        int pressed,
                        A2GamepadTarget out[],
                        int outDown[],
                        int maxOut);

/// 强制释放所有仍按着的落点（会话结束 / 切后台用）。
/// 不释放的后果：切后台回来角色一直往前走，用户以为"卡键"。
int A2GamepadStateReleaseAll(A2GamepadState *state,
                             A2GamepadTarget out[],
                             int outDown[],
                             int maxOut);

#ifdef __cplusplus
}
#endif

#endif /* A2_GAMEPAD_BINDING_H */
