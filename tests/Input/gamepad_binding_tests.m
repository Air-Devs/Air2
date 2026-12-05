//
//  gamepad_binding_tests.m
//  Air2 —— tests/Input：物理手柄按键绑定与按下状态单测
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  测什么：Natives/Input/A2GamepadBinding.m
//    · 默认表：有绑定的按钮 / 故意不绑的按钮（Guide）
//    · 未绑定按钮按下 ⇒ 0 事件（Pojav 原实现在这里是栈上垃圾值，会随机发键）
//    · 重复按 / 重复松 ⇒ 0 事件
//    · ★同落点引用计数★：两个按钮映射同一个键，松一个不能抬
//    · ReleaseAll：会话结束 / 切后台把还按着的全部释放
//    · 越界按钮 / 空指针 ⇒ 0，不崩
//
//  为什么值得测：手柄的 bug 几乎全在"按下与抬起不配对"。
//  表现是「松手了角色还在走」「按一次触发两次」——真机上要靠手感才发现，
//  而在这里几行就能造出精确场景（两个按钮同键、按 A 松 A 只剩 B）。
//
//  运行：python3 tests/Input/run_input_tests.py   （需 macOS + clang）
//

#import <Foundation/Foundation.h>

#import "A2GamepadBinding.h"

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

static A2GamepadTarget KeyT(int code)   { A2GamepadTarget t = { A2GamepadTargetKindKey, code };   return t; }
static A2GamepadTarget MouseT(int code) { A2GamepadTarget t = { A2GamepadTargetKindMouse, code }; return t; }

/// 一张只有指定按钮有绑定的表（其余为空），用于精确构造场景。
static void MakeTable(A2GamepadBinding table[A2GamepadButtonCount]) {
    memset(table, 0, sizeof(A2GamepadBinding) * A2GamepadButtonCount);
}

static void Bind(A2GamepadBinding table[A2GamepadButtonCount], int button, A2GamepadTarget t) {
    table[button].targets[table[button].count++] = t;
}

// ---------------------------------------------------------------------------
// 1. 默认表
// ---------------------------------------------------------------------------
static void TestDefaultTable(void) {
    A2GamepadBinding table[A2GamepadButtonCount];
    int n = A2GamepadDefaultBindings(table);

    ok(n == 12, [NSString stringWithFormat:@"默认表有 12 个按钮有绑定（实际 %d）", n]);

    A2GamepadBinding a = A2GamepadBindingForButton(table, A2GamepadButtonA);
    ok(a.count == 1 && a.targets[0].kind == A2GamepadTargetKindKey && a.targets[0].code == 32,
       @"A 键 ⇒ 空格（跳跃）");

    A2GamepadBinding lb = A2GamepadBindingForButton(table, A2GamepadButtonLeftBumper);
    ok(lb.count == 1 && lb.targets[0].kind == A2GamepadTargetKindMouse && lb.targets[0].code == 0,
       @"左肩 ⇒ 鼠标左键（攻击）");

    A2GamepadBinding rb = A2GamepadBindingForButton(table, A2GamepadButtonRightBumper);
    ok(rb.count == 1 && rb.targets[0].kind == A2GamepadTargetKindMouse && rb.targets[0].code == 1,
       @"右肩 ⇒ 鼠标右键（使用）");

    A2GamepadBinding guide = A2GamepadBindingForButton(table, A2GamepadButtonGuide);
    ok(guide.count == 0, @"Guide 故意不绑（iOS 系统占用，绑了也收不到）");

    A2GamepadBinding rt = A2GamepadBindingForButton(table, A2GamepadButtonRightThumb);
    ok(rt.count == 0, @"右摇杆按下默认不绑");
}

// ---------------------------------------------------------------------------
// 2. 未绑定 / 越界 / 空
// ---------------------------------------------------------------------------
static void TestUnboundAndBounds(void) {
    A2GamepadBinding table[A2GamepadButtonCount];
    MakeTable(table);
    Bind(table, A2GamepadButtonA, KeyT(32));

    A2GamepadState st;
    A2GamepadStateReset(&st);
    A2GamepadTarget out[8];
    int down[8];

    // 按住一个没绑定的按钮：必须 0 事件。
    // Pojav 原实现的 `int keycode;` 未初始化，这里会走到随机分支。
    int n = A2GamepadStateApply(&st, table, A2GamepadButtonGuide, 1, out, down, 8);
    ok(n == 0, @"未绑定按钮按下 ⇒ 0 事件（不是随机键）");

    n = A2GamepadStateApply(&st, table, A2GamepadButtonGuide, 0, out, down, 8);
    ok(n == 0, @"未绑定按钮抬起 ⇒ 0 事件");

    n = A2GamepadStateApply(&st, table, -1, 1, out, down, 8);
    ok(n == 0, @"按钮 -1 ⇒ 0 事件，不崩");
    n = A2GamepadStateApply(&st, table, 99, 1, out, down, 8);
    ok(n == 0, @"按钮 99 ⇒ 0 事件，不崩");

    n = A2GamepadStateApply(NULL, table, A2GamepadButtonA, 1, out, down, 8);
    ok(n == 0, @"state=NULL ⇒ 0 事件");
    n = A2GamepadStateApply(&st, NULL, A2GamepadButtonA, 1, out, down, 8);
    ok(n == 0, @"bindings=NULL ⇒ 0 事件");

    A2GamepadBinding bad = A2GamepadBindingForButton(table, 99);
    ok(bad.count == 0, @"越界取绑定 ⇒ 空（不是未初始化栈值）");
}

// ---------------------------------------------------------------------------
// 3. 单按钮按下 / 重复 / 松开
// ---------------------------------------------------------------------------
static void TestPressRelease(void) {
    A2GamepadBinding table[A2GamepadButtonCount];
    MakeTable(table);
    Bind(table, A2GamepadButtonA, KeyT(32));

    A2GamepadState st;
    A2GamepadStateReset(&st);
    A2GamepadTarget out[8];
    int down[8];

    int n = A2GamepadStateApply(&st, table, A2GamepadButtonA, 1, out, down, 8);
    ok(n == 1 && down[0] == 1 && out[0].code == 32, @"A 按下 ⇒ 1 个 press(空格)");

    n = A2GamepadStateApply(&st, table, A2GamepadButtonA, 1, out, down, 8);
    ok(n == 0, @"A 重复按下 ⇒ 0 事件（去重）");

    n = A2GamepadStateApply(&st, table, A2GamepadButtonA, 0, out, down, 8);
    ok(n == 1 && down[0] == 0 && out[0].code == 32, @"A 松开 ⇒ 1 个 release(空格)");

    n = A2GamepadStateApply(&st, table, A2GamepadButtonA, 0, out, down, 8);
    ok(n == 0, @"A 重复松开 ⇒ 0 事件");
}

// ---------------------------------------------------------------------------
// 4. ★引用计数★：两个按钮映射同一个键
// ---------------------------------------------------------------------------
static void TestRefCount(void) {
    A2GamepadBinding table[A2GamepadButtonCount];
    MakeTable(table);
    Bind(table, A2GamepadButtonA, KeyT(32));
    Bind(table, A2GamepadButtonY, KeyT(32));   // 与 A 同落点

    A2GamepadState st;
    A2GamepadStateReset(&st);
    A2GamepadTarget out[8];
    int down[8];

    int n = A2GamepadStateApply(&st, table, A2GamepadButtonA, 1, out, down, 8);
    ok(n == 1 && down[0] == 1, @"A 按下 ⇒ press(空格)");

    n = A2GamepadStateApply(&st, table, A2GamepadButtonY, 1, out, down, 8);
    ok(n == 0, @"Y 也按下（同键）⇒ 0 事件（已经按着，不重复 press）");

    // 这是 Pojav 原实现会错的地方：松 Y 就发 release，角色停了但 A 还按着。
    n = A2GamepadStateApply(&st, table, A2GamepadButtonY, 0, out, down, 8);
    ok(n == 0, @"★松 Y 但 A 还按着 ⇒ 0 事件（不许 release）★");

    n = A2GamepadStateApply(&st, table, A2GamepadButtonA, 0, out, down, 8);
    ok(n == 1 && down[0] == 0, @"A 也松开 ⇒ 此时才 release(空格)");
}

// ---------------------------------------------------------------------------
// 5. 一键多码
// ---------------------------------------------------------------------------
static void TestMultiTarget(void) {
    A2GamepadBinding table[A2GamepadButtonCount];
    MakeTable(table);
    Bind(table, A2GamepadButtonA, KeyT(32));
    Bind(table, A2GamepadButtonA, MouseT(0));

    A2GamepadState st;
    A2GamepadStateReset(&st);
    A2GamepadTarget out[8];
    int down[8];

    int n = A2GamepadStateApply(&st, table, A2GamepadButtonA, 1, out, down, 8);
    ok(n == 2, [NSString stringWithFormat:@"一键双落点 ⇒ 2 个 press（实际 %d）", n]);
    BOOL sawKey = NO, sawMouse = NO;
    for (int i = 0; i < n; i++) {
        if (out[i].kind == A2GamepadTargetKindKey && out[i].code == 32 && down[i] == 1) sawKey = YES;
        if (out[i].kind == A2GamepadTargetKindMouse && out[i].code == 0 && down[i] == 1) sawMouse = YES;
    }
    ok(sawKey && sawMouse, @"两个落点分别是 键盘空格 + 鼠标左键");

    n = A2GamepadStateApply(&st, table, A2GamepadButtonA, 0, out, down, 8);
    ok(n == 2, @"松开 ⇒ 2 个 release");
}

// ---------------------------------------------------------------------------
// 6. ReleaseAll
// ---------------------------------------------------------------------------
static void TestReleaseAll(void) {
    A2GamepadBinding table[A2GamepadButtonCount];
    MakeTable(table);
    Bind(table, A2GamepadButtonA, KeyT(32));
    Bind(table, A2GamepadButtonLeftBumper, MouseT(0));

    A2GamepadState st;
    A2GamepadStateReset(&st);
    A2GamepadTarget out[8];
    int down[8];

    A2GamepadStateApply(&st, table, A2GamepadButtonA, 1, out, down, 8);
    A2GamepadStateApply(&st, table, A2GamepadButtonLeftBumper, 1, out, down, 8);

    int n = A2GamepadStateReleaseAll(&st, out, down, 8);
    ok(n == 2, [NSString stringWithFormat:@"会话结束释放全部 ⇒ 2 个 release（实际 %d）", n]);
    BOOL allRelease = YES;
    for (int i = 0; i < n; i++) if (down[i] != 0) allRelease = NO;
    ok(allRelease, @"释放事件全部是 release");

    // 释放之后再按，必须能重新 press（状态确实清了）
    n = A2GamepadStateApply(&st, table, A2GamepadButtonA, 1, out, down, 8);
    ok(n == 1 && down[0] == 1, @"ReleaseAll 之后重新按下 ⇒ 能正常 press");

    // 空状态 ReleaseAll 不产生事件
    A2GamepadState empty;
    A2GamepadStateReset(&empty);
    ok(A2GamepadStateReleaseAll(&empty, out, down, 8) == 0, @"空状态 ReleaseAll ⇒ 0 事件");
}

// ---------------------------------------------------------------------------
// 7. 输出缓冲不足（整帧回滚，不许"发一半"）
// ---------------------------------------------------------------------------
static void TestSmallBuffer(void) {
    A2GamepadBinding table[A2GamepadButtonCount];
    MakeTable(table);
    Bind(table, A2GamepadButtonA, KeyT(32));
    Bind(table, A2GamepadButtonA, KeyT(69));
    Bind(table, A2GamepadButtonA, KeyT(81));

    A2GamepadState st;
    A2GamepadStateReset(&st);
    A2GamepadTarget out[8];
    int down[8];

    // 需要 3 条，缓冲只有 2 ⇒ 整帧回滚，一条都不发。
    // 只发 2 条的话，第 3 个键的 press 会永久丢失：记账已经前进，
    // 下帧重算时认为"它已经按着了"，于是永远不发 press —— 那就是卡键。
    A2GamepadTarget small[2];
    int smallDown[2];
    int n = A2GamepadStateApply(&st, table, A2GamepadButtonA, 1, small, smallDown, 2);
    ok(n == 0, @"缓冲不足 ⇒ 整帧回滚，0 事件（不许发一半）");

    // 回滚之后状态必须没变，下一次给够缓冲能完整投递。
    n = A2GamepadStateApply(&st, table, A2GamepadButtonA, 1, out, down, 8);
    ok(n == 3, [NSString stringWithFormat:@"缓冲够 ⇒ 完整投递 3 个 press（实际 %d）", n]);

    ok(A2GamepadStateApply(&st, table, A2GamepadButtonA, 1, out, down, 0) == 0,
       @"maxOut=0 ⇒ 0 事件");
}

int main(void) {
    @autoreleasepool {
        printf("=== A2GamepadBinding 单测 ===\n");
        TestDefaultTable();
        TestUnboundAndBounds();
        TestPressRelease();
        TestRefCount();
        TestMultiTarget();
        TestReleaseAll();
        TestSmallBuffer();
        printf("\n合计：PASS=%d FAIL=%d\n", gPass, gFail);
    }
    return gFail == 0 ? 0 : 1;
}
