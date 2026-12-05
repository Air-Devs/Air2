// ============================================================================
//  Natives/Input/A2GamepadMath.h
//  Air2 —— 物理手柄的纯数学层（无 GameController 依赖，可单测）
// ----------------------------------------------------------------------------
//  为什么单独拆一层：手柄逻辑里只有「轴 → 方向 → WASD」「右摇杆 → 鼠标增量」
//  这两段是真正会算错的地方，而它们不需要 GCController 就能算。
//  把这两段留在 A2GamepadInput.m 里，就只能等真机插手柄才验证得到；
//  拆到这里，macOS 上一次 clang 编译就能锁住边界值。
//
//  算法来源：Pojav `Air2/Player/Input/ControllerInput.m`（ADR-028 迁入），
//  逐条保留原有手感参数，不做"顺手优化"——改手感要单独提，不能混在移植里。
//
//  坐标约定：与 GCController 一致，x 向右为正，y 向上为正（数学坐标）。
//  屏幕 y 轴向下，所以鼠标增量在 A2GamepadLookDelta 内部取反，调用方不必管。
// ============================================================================
#ifndef A2_GAMEPAD_MATH_H
#define A2_GAMEPAD_MATH_H

#import <CoreGraphics/CoreGraphics.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 8 方向。数值与 Pojav 的 DIRECTION_* 对齐（东=0 顺时针增），
/// 因为 A2GamepadMoveKeysForDirection 的区间判定直接来自那套编号。
typedef enum {
    A2GamepadDirectionNone     = -1,
    A2GamepadDirectionEast     = 0,
    A2GamepadDirectionNorthEast = 1,
    A2GamepadDirectionNorth    = 2,
    A2GamepadDirectionNorthWest = 3,
    A2GamepadDirectionWest     = 4,
    A2GamepadDirectionSouthWest = 5,
    A2GamepadDirectionSouth    = 6,
    A2GamepadDirectionSouthEast = 7,
} A2GamepadDirection;

/// 一次方向判定对应的 WASD 组合（1 = 该键应按下）。
/// 斜向是两个键同时按下，与屏幕摇杆的输出完全一致——这是"一套输入"的判据：
/// 物理手柄推东北、屏幕摇杆推东北，游戏侧收到的必须是同一组键。
typedef struct {
    int w;
    int a;
    int s;
    int d;
} A2GamepadMoveKeys;

/// 轴 → 方向。
///
/// @param x,y      左摇杆轴值，GCController 给的是 [-1, 1]。
/// @param deadZone 死区半径。`0` 表示"任何非零值都算输入"，与 Pojav 原行为一致
///                 （它依赖 GameController 自己在中位做 snap，不再叠一层死区）。
///                 给正数则两轴都在死区内时返回 None。
/// @return 8 方向之一；死区内返回 `A2GamepadDirectionNone`。
A2GamepadDirection A2GamepadDirectionFromAxes(double x, double y, double deadZone);

/// 方向 → WASD 组合。`None` 返回全 0（松开一切）。
A2GamepadMoveKeys A2GamepadMoveKeysForDirection(A2GamepadDirection direction);

/// 右摇杆 → 鼠标增量（像素）。
///
/// 加速度曲线沿用 Pojav：`accel = min(magnitude^2, 1)`，基础步长 18px，
/// 再按帧时长归一化到 60Hz。`deltaSeconds` 会被夹在上限内——切后台回来时
/// 帧间隔可能是几十秒，不夹会让视角瞬间旋转，用户表现为"游戏卡了一下然后视角飞了"。
///
/// @param x,y          右摇杆轴值 [-1, 1]。
/// @param deltaSeconds 距上次 tick 的秒数；<= 0 视为 1/60。
CGPoint A2GamepadLookDelta(double x, double y, double deltaSeconds);

/// 两个 WASD 组合是否相同（用于"方向没变就不重复发键"）。
BOOL A2GamepadMoveKeysEqual(A2GamepadMoveKeys lhs, A2GamepadMoveKeys rhs);

/// 鼠标增量的时间倍率上限（4 倍，与屏幕摇杆的 kMaxTimeScale 同值）。
extern const double A2GamepadLookMaxTimeScale;

#ifdef __cplusplus
}
#endif

#endif /* A2_GAMEPAD_MATH_H */
