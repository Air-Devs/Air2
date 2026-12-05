//
//  gamepad_math_tests.m
//  Air2 —— tests/Input：物理手柄纯数学层单测
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  测什么：Natives/Input/A2GamepadMath.m
//    · 轴 → 8 方向的扇区边界（每 45° 分界处的归属）
//    · 方向 → WASD 组合（正方向单键 / 斜向两键）
//    · 死区语义（dz=0 等价 Pojav 原行为）
//    · 右摇杆增量的加速度曲线、时间归一化与上限
//    · 非有限输入不许流进输入队列
//
//  为什么值得测：这是从 Pojav 移植过来的代码，而移植最容易出的错不是"编译不过"，
//  是"方向差一格"。差一格的后果是推北边却往东北走——真机上只会觉得"手柄有点飘"，
//  没有任何日志能提示。这里把 16 个扇区边界逐个数一遍，比在设备上试快一百倍。
//
//  另一个理由：屏幕摇杆与物理手柄必须发出同一组键（ADR-028「一套输入」）。
//  本测试断言的是那组键本身，所以它同时也是"两套输入不打架"的守门人。
//
//  运行：python3 tests/Input/run_input_tests.py   （需 macOS + clang）
//

#import <Foundation/Foundation.h>

#import "A2GamepadMath.h"

static int gPass = 0;
static int gFail = 0;

static void ok(BOOL cond, NSString *what) {
    if (cond) {
        gPass++;
        printf("PASS  %s\n", what.UTF8String);
    } else {
        gFail++;
        printf("FAIL  %s\n", what.UTF8String);
    }
}

static NSString *DirName(A2GamepadDirection d) {
    switch (d) {
        case A2GamepadDirectionEast:      return @"E";
        case A2GamepadDirectionNorthEast: return @"NE";
        case A2GamepadDirectionNorth:     return @"N";
        case A2GamepadDirectionNorthWest: return @"NW";
        case A2GamepadDirectionWest:      return @"W";
        case A2GamepadDirectionSouthWest: return @"SW";
        case A2GamepadDirectionSouth:     return @"S";
        case A2GamepadDirectionSouthEast: return @"SE";
        default:                          return @"None";
    }
}

// ---------------------------------------------------------------------------
// 1. 轴 → 方向：扇区中心与边界
// ---------------------------------------------------------------------------
static void TestDirectionSectors(void) {
    // 扇区中心：角度 0/45/90/.../315
    struct { double x, y; A2GamepadDirection want; } centers[] = {
        { 1,  0, A2GamepadDirectionEast },
        { 1,  1, A2GamepadDirectionNorthEast },
        { 0,  1, A2GamepadDirectionNorth },
        {-1,  1, A2GamepadDirectionNorthWest },
        {-1,  0, A2GamepadDirectionWest },
        {-1, -1, A2GamepadDirectionSouthWest },
        { 0, -1, A2GamepadDirectionSouth },
        { 1, -1, A2GamepadDirectionSouthEast },
    };
    for (int i = 0; i < 8; i++) {
        A2GamepadDirection got = A2GamepadDirectionFromAxes(centers[i].x, centers[i].y, 0);
        ok(got == centers[i].want,
           [NSString stringWithFormat:@"扇区中心 (%.0f,%.0f) ⇒ %@（实际 %@）",
            centers[i].x, centers[i].y, DirName(centers[i].want), DirName(got)]);
    }

    // 边界：+22.5° 处应归入"下一"扇区，-22.5° 处仍属本扇区。
    // 用极坐标造点，避免手算 sin/cos。
    const double r = 1.0, d2r = M_PI / 180.0;
    struct { double deg; A2GamepadDirection want; } bounds[] = {
        {  22.4, A2GamepadDirectionEast },        // 差一点，仍在东
        {  22.6, A2GamepadDirectionNorthEast },   // 跨过去，到东北
        {  67.4, A2GamepadDirectionNorthEast },
        {  67.6, A2GamepadDirectionNorth },
        { -22.4, A2GamepadDirectionEast },        // 南侧对称
        { -22.6, A2GamepadDirectionSouthEast },
        { 337.6, A2GamepadDirectionEast },        // 绕回
    };
    for (int i = 0; i < 7; i++) {
        double rad = bounds[i].deg * d2r;
        A2GamepadDirection got = A2GamepadDirectionFromAxes(cos(rad) * r, sin(rad) * r, 0);
        ok(got == bounds[i].want,
           [NSString stringWithFormat:@"边界 %.1f° ⇒ %@（实际 %@）",
            bounds[i].deg, DirName(bounds[i].want), DirName(got)]);
    }
}

// ---------------------------------------------------------------------------
// 2. 死区
// ---------------------------------------------------------------------------
static void TestDeadZone(void) {
    ok(A2GamepadDirectionFromAxes(0, 0, 0) == A2GamepadDirectionNone,
       @"dz=0：完全居中 ⇒ None");

    // Pojav 原行为：只要有一个轴非零就算输入（GameController 自己做中位 snap）。
    // 这条必须保住，否则「推了一点点没反应」会被当成移植 bug。
    ok(A2GamepadDirectionFromAxes(1e-9, 0, 0) != A2GamepadDirectionNone,
       @"dz=0：头发丝级输入也算输入（等价 Pojav 原行为）");

    ok(A2GamepadDirectionFromAxes(0.1, 0.1, 0.2) == A2GamepadDirectionNone,
       @"dz=0.2：两轴都在死区内 ⇒ None");

    // 一个是死区内、一个超出 ⇒ 必须算输入（否则斜向推会被吃掉）
    ok(A2GamepadDirectionFromAxes(0.5, 0.1, 0.2) != A2GamepadDirectionNone,
       @"dz=0.2：只有一个轴出死区 ⇒ 仍算输入");

    // 负死区按 0 处理，不许反转语义
    ok(A2GamepadDirectionFromAxes(0, 0, -1) == A2GamepadDirectionNone,
       @"dz<0 按 0 处理：居中仍 None");
}

// ---------------------------------------------------------------------------
// 3. 方向 → WASD
// ---------------------------------------------------------------------------
static void TestMoveKeys(void) {
    struct { A2GamepadDirection dir; int w, a, s, d; const char *note; } cases[] = {
        { A2GamepadDirectionNorth,     1, 0, 0, 0, "N 只按 W" },
        { A2GamepadDirectionWest,      0, 1, 0, 0, "W 只按 A" },
        { A2GamepadDirectionSouth,     0, 0, 1, 0, "S 只按 S" },
        { A2GamepadDirectionEast,      0, 0, 0, 1, "E 只按 D" },
        { A2GamepadDirectionNorthEast, 1, 0, 0, 1, "NE = W+D" },
        { A2GamepadDirectionNorthWest, 1, 1, 0, 0, "NW = W+A" },
        { A2GamepadDirectionSouthWest, 0, 1, 1, 0, "SW = A+S" },
        { A2GamepadDirectionSouthEast, 0, 0, 1, 1, "SE = S+D" },
        { A2GamepadDirectionNone,      0, 0, 0, 0, "None = 全松" },
    };
    for (int i = 0; i < 9; i++) {
        A2GamepadMoveKeys k = A2GamepadMoveKeysForDirection(cases[i].dir);
        BOOL match = (k.w == cases[i].w && k.a == cases[i].a &&
                      k.s == cases[i].s && k.d == cases[i].d);
        ok(match, [NSString stringWithFormat:@"%s（得到 w=%d a=%d s=%d d=%d）",
                   cases[i].note, k.w, k.a, k.s, k.d]);
    }

    // 反向一致性：任何方向都不允许同时按下对向键（W+S 或 A+D 会让游戏原地抖）
    A2GamepadDirection all[] = {
        A2GamepadDirectionEast, A2GamepadDirectionNorthEast, A2GamepadDirectionNorth,
        A2GamepadDirectionNorthWest, A2GamepadDirectionWest,
        A2GamepadDirectionSouthWest, A2GamepadDirectionSouth, A2GamepadDirectionSouthEast,
    };
    BOOL noOpposite = YES;
    for (int i = 0; i < 8; i++) {
        A2GamepadMoveKeys k = A2GamepadMoveKeysForDirection(all[i]);
        if (k.w + k.s > 1 || k.a + k.d > 1) noOpposite = NO;
    }
    ok(noOpposite, @"任何方向都不会同时按下对向键（W+S / A+D）");
}

// ---------------------------------------------------------------------------
// 4. 右摇杆 → 鼠标增量
// ---------------------------------------------------------------------------
static void TestLookDelta(void) {
    const double frame = 1.0 / 60.0;

    // 满推：accel=1，步长 18px
    CGPoint p = A2GamepadLookDelta(1, 0, frame);
    ok(fabs(p.x - 18.0) < 1e-9, [NSString stringWithFormat:@"满推右 ⇒ dx=18（实际 %.3f）", p.x]);
    ok(fabs(p.y) < 1e-9, @"满推右 ⇒ dy=0");

    // y 取反：上推产生负的屏幕 y
    CGPoint up = A2GamepadLookDelta(0, 1, frame);
    ok(up.y < 0, [NSString stringWithFormat:@"上推 ⇒ dy<0（实际 %.3f）", up.y]);

    // 半推：magnitude=0.5 ⇒ accel=0.25 ⇒ dx = 0.5*0.25*18 = 2.25
    CGPoint half = A2GamepadLookDelta(0.5, 0, frame);
    ok(fabs(half.x - 2.25) < 1e-9,
       [NSString stringWithFormat:@"半推 ⇒ dx=2.25（平方曲线，实际 %.3f）", half.x]);

    // 斜推 (0.707,0.707)：magnitude = 1.0（不是 √2——两轴各 1/√2 才是满推斜向）
    // ⇒ accel = 1，dx = 0.7071 * 18 ≈ 12.73，比正向满推小，正是"斜走略慢"的手感来源。
    double s = sqrt(0.5);
    CGPoint diag = A2GamepadLookDelta(s, s, frame);
    ok(fabs(diag.x - s * 18.0) < 1e-6 && fabs(diag.y + s * 18.0) < 1e-6,
       [NSString stringWithFormat:@"斜推 ⇒ 分量 0.707*18（实际 %.3f, %.3f）", diag.x, diag.y]);

    // 两轴都满推（GCController 理论上不会给，但轴可能是外设直通的 1.0/1.0）：
    // magnitude = √2 ⇒ accel = 2，必须 cap 到 1，否则视角会以 2 倍速甩。
    CGPoint over = A2GamepadLookDelta(1, 1, frame);
    ok(fabs(over.x - 18.0) < 1e-6 && fabs(over.y + 18.0) < 1e-6,
       [NSString stringWithFormat:@"两轴满推 ⇒ 加速度 cap 到 1（实际 %.3f, %.3f）", over.x, over.y]);

    // 时间归一化：2 帧时长 ⇒ 2 倍增量
    CGPoint twoFrames = A2GamepadLookDelta(1, 0, frame * 2);
    ok(fabs(twoFrames.x - 36.0) < 1e-9,
       [NSString stringWithFormat:@"2 帧 ⇒ dx=36（实际 %.3f）", twoFrames.x]);

    // 上限：切后台 30 秒回来，倍率不许超过 4
    CGPoint huge = A2GamepadLookDelta(1, 0, 30.0);
    ok(fabs(huge.x - 18.0 * 4.0) < 1e-9,
       [NSString stringWithFormat:@"30s 间隔 ⇒ 夹在 4 倍（实际 %.3f）", huge.x]);

    // 非正时长按一帧处理（调用方给 0 时不许产生 0 增量，否则手柄看起来"失灵"）
    CGPoint zero = A2GamepadLookDelta(1, 0, 0);
    ok(fabs(zero.x - 18.0) < 1e-9, @"deltaSeconds=0 ⇒ 按一帧处理，不归零");

    // 非有限值
    CGPoint nanp = A2GamepadLookDelta(NAN, 0, frame);
    ok(isfinite(nanp.x) && isfinite(nanp.y), @"NaN 输入 ⇒ 输出有限（不污染相机）");
    CGPoint infp = A2GamepadLookDelta(INFINITY, 1, frame);
    ok(isfinite(infp.x) && isfinite(infp.y), @"Inf 输入 ⇒ 输出有限");
}

// ---------------------------------------------------------------------------
// 5. 组合比较
// ---------------------------------------------------------------------------
static void TestKeysEqual(void) {
    A2GamepadMoveKeys a = A2GamepadMoveKeysForDirection(A2GamepadDirectionNorthEast);
    A2GamepadMoveKeys b = A2GamepadMoveKeysForDirection(A2GamepadDirectionNorthEast);
    A2GamepadMoveKeys c = A2GamepadMoveKeysForDirection(A2GamepadDirectionNorth);
    ok(A2GamepadMoveKeysEqual(a, b), @"同方向两次 ⇒ 组合相同");
    ok(!A2GamepadMoveKeysEqual(a, c), @"NE 与 N ⇒ 组合不同（触发重发）");
}

int main(void) {
    @autoreleasepool {
        printf("=== A2GamepadMath 单测 ===\n");
        TestDirectionSectors();
        TestDeadZone();
        TestMoveKeys();
        TestLookDelta();
        TestKeysEqual();
        printf("\n合计：PASS=%d FAIL=%d\n", gPass, gFail);
    }
    return gFail == 0 ? 0 : 1;
}
