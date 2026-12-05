// ============================================================================
//  Natives/Input/A2GamepadMath.m
//  Air2 —— 物理手柄纯数学层 · 实现
// ----------------------------------------------------------------------------
//  这里的每个常数都对应 Pojav ControllerInput.m 的一个字面量。
//  改动任何一项都会改变手感，而手感问题在真机上极难归因（"感觉怪"不是可报的 bug），
//  所以把常数集中在这里、并让 tests/Input 锁住边界值，比散落在回调里强。
// ============================================================================
#import "A2GamepadMath.h"

#include <math.h>

/// 单次 tick 的时间倍率上限 —— Pojav 没有，但屏幕摇杆那边有（kMaxTimeScale=4）。
/// 不加的后果：切后台 30 秒再回来，第一帧 deltaScale=1800，
/// 右摇杆会把视角瞬间甩到极限角度。这是"移植时顺手补的一致性问题"，不是手感改动。
const double A2GamepadLookMaxTimeScale = 4.0;

/// 60Hz 的帧时长。所有增量按它归一化，与屏幕摇杆的 kBaseTickMs=16 同一基准。
static const double kA2GamepadBaseFrame = 1.0 / 60.0;
/// 右摇杆基础步长（px/帧@60Hz）—— Pojav 的 `* 18`。
static const double kA2GamepadLookStep = 18.0;
/// 加速度指数 —— Pojav 的 MOUSE_MAX_ACCELERATION=2。
static const double kA2GamepadLookAccelExp = 2.0;

A2GamepadDirection A2GamepadDirectionFromAxes(double x, double y, double deadZone) {
    if (deadZone < 0) deadZone = 0;
    if (fabs(x) <= deadZone && fabs(y) <= deadZone) {
        return A2GamepadDirectionNone;
    }

    // Pojav 原式：degree ∈ [0,360)，每 45° 一个扇区，+22.5 让扇区以正方向为中心。
    // 例：正北（y>0, x=0）degree=90 ⇒ (90+22.5)/45=2.5 ⇒ 2 = North。
    double degree = atan2(y, x) * (180.0 / M_PI);
    if (degree < 0) degree += 360.0;
    int dir = ((int)((degree + 22.5) / 45.0)) % 8;
    // 浮点边界：degree 极接近 360 时上式可能得 8，%8 已归 0；负余数不可能出现，故不再兜底。
    return (A2GamepadDirection)dir;
}

A2GamepadMoveKeys A2GamepadMoveKeysForDirection(A2GamepadDirection direction) {
    A2GamepadMoveKeys keys = {0, 0, 0, 0};
    switch (direction) {
        // 正方向：单键
        case A2GamepadDirectionNorth: keys.w = 1; break;
        case A2GamepadDirectionWest:  keys.a = 1; break;
        case A2GamepadDirectionSouth: keys.s = 1; break;
        case A2GamepadDirectionEast:  keys.d = 1; break;
        // 斜向：两键同按（与屏幕摇杆一致）
        case A2GamepadDirectionNorthEast: keys.w = 1; keys.d = 1; break;
        case A2GamepadDirectionNorthWest: keys.w = 1; keys.a = 1; break;
        case A2GamepadDirectionSouthWest: keys.a = 1; keys.s = 1; break;
        case A2GamepadDirectionSouthEast: keys.s = 1; keys.d = 1; break;
        case A2GamepadDirectionNone:
        default:
            // 全 0 = 松开一切。None 落到这里，未知值也落这里（宁可松手，不可卡键）。
            break;
    }
    return keys;
}

CGPoint A2GamepadLookDelta(double x, double y, double deltaSeconds) {
    if (!(deltaSeconds > 0)) deltaSeconds = kA2GamepadBaseFrame;

    double scale = deltaSeconds / kA2GamepadBaseFrame;
    if (scale > A2GamepadLookMaxTimeScale) scale = A2GamepadLookMaxTimeScale;

    // 加速度：magnitude^2，上限 1。中心附近细调，推到边缘满速。
    double magnitude = sqrt(x * x + y * y);
    double accel = pow(magnitude, kA2GamepadLookAccelExp);
    if (accel > 1.0) accel = 1.0;

    double dx = x * accel * kA2GamepadLookStep * scale;
    // y 取反：摇杆上推 => 视角上移 => 屏幕坐标 y 减小。
    double dy = -y * accel * kA2GamepadLookStep * scale;

    // 非有限值（NaN/Inf）不许流到输入队列 —— 一个 NaN 写进视角会永久污染相机矩阵，
    // 表现为"进游戏后画面全黑但日志无异常"，是那种要查一天的故障。
    if (!isfinite(dx)) dx = 0;
    if (!isfinite(dy)) dy = 0;
    return CGPointMake(dx, dy);
}

BOOL A2GamepadMoveKeysEqual(A2GamepadMoveKeys lhs, A2GamepadMoveKeys rhs) {
    return lhs.w == rhs.w && lhs.a == rhs.a && lhs.s == rhs.s && lhs.d == rhs.d;
}
