//
//  front_order_tests.m
//  Air2 —— tests/Backend：front 项顺序判据（自研 GLFW ⇄ LWJGL 补丁 jar）的单测
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  测什么（★直接链接真实实现★）：
//    Air2/Utils/A2LaunchContract.m 的 A2LaunchFrontPrefersOwnGlfw()
//
//  为什么这件事值得单测：
//    这条判据的失败形态**不在构建期**，也不在「明显崩」的位置 ——
//      · 26.2：`NoSuchMethodError: GLFW.getLibrary()`（NativeLibrariesBootstrap.loadGlfw）
//      · 1.12.2：`ExceptionInInitializerError`（glfwInit）
//    两种都不指向 classpath，日志里也看不出「两个 jar 换了先后」。
//    而它又不是本分支发明的新逻辑：B1 基线（2026-12-05，26.2 进世界）用的就是
//    patch→ownGlfw；12-06 为 1.12.2 全局翻成 ownGlfw→patch 时没人复测 26.2，
//    于是 26.2 哑了六天。用一条纯函数把它钉住，比在 Runner 里写条件更抗「顺手简化」。
//
//  边界：只看目录名最后一段（调用方给的是完整路径）；尾斜杠必须先去掉，
//  否则 "…/lwjgl-333/" 会被 hasSuffix 判成「非 333 档」——静默错档，正是要防的。
//

#import <Foundation/Foundation.h>

#import "A2LaunchContract.h"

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

/// 期望：lwjglx 档（≤1.12.2 走 lwjgl-333）⇒ 自研 GLFW 在前。
static void TestLwjglxRange(void) {
    const NSString *base = @"/private/var/containers/Bundle/Application/XXXX/Air2.app/libs";

    ok(A2LaunchFrontPrefersOwnGlfw([base stringByAppendingPathComponent:@"lwjgl-333"]),
       @"lwjgl-333 ⇒ ownGlfw 在前（1.12.2 的 lwjglx 要自研 GLFW）");

    ok(A2LaunchFrontPrefersOwnGlfw([base stringByAppendingPathComponent:@"lwjgl-333/"]),
       @"lwjgl-333/（尾斜杠）⇒ 仍判 333 档（hasSuffix 会失配，先 trim）");

    ok(A2LaunchFrontPrefersOwnGlfw(@"lwjgl-333"),
       @"只有一个目录名、无父路径 ⇒ 也认");
}

/// 期望：其余档 ⇒ 补丁 jar 在前（B1 基线的顺序；26.2 要 patch 的 getLibrary）。
static void TestOtherRanges(void) {
    ok(!A2LaunchFrontPrefersOwnGlfw(@"…/libs/lwjgl-331"),
       @"lwjgl-331（1.13–1.20）⇒ patch 在前");
    ok(!A2LaunchFrontPrefersOwnGlfw(@"…/libs/lwjgl-341"),
       @"lwjgl-341（1.21+/26.2–26.3）⇒ patch 在前（26.2 的 getLibrary 只在 patch 里）");
    ok(!A2LaunchFrontPrefersOwnGlfw(@"…/libs/lwjgl-343"),
       @"lwjgl-343（26.4+）⇒ patch 在前");
    ok(!A2LaunchFrontPrefersOwnGlfw(@"…/libs/lwjgl-2"),
       @"lwjgl-2（已弃用档）⇒ patch 在前（不在分流白名单里就不动默认）");
}

/// 期望：拿不到目录时退回默认（patch 在前），不能反着来。
///
/// 为什么默认必须是 patch：默认是「按 B1 已验证的老行为」，自研在前是 12-06 引入的
/// 例外（只为 lwjglx 档）。例外判不出来时，宁可回到宽的那条。
static void TestDegenerate(void) {
    ok(!A2LaunchFrontPrefersOwnGlfw(nil), @"nil ⇒ patch 在前（默认）");
    ok(!A2LaunchFrontPrefersOwnGlfw(@""), @"空串 ⇒ patch 在前（默认）");
    ok(!A2LaunchFrontPrefersOwnGlfw(@"/"),
       @"只有 / ⇒ patch 在前（trim 后为空，别把空路径当成 333 档）");
}

int main(void) {
    @autoreleasepool {
        printf("== A2LaunchFrontPrefersOwnGlfw 单测 ==\n");

        printf("== lwjglx 档（≤1.12.2）==\n");
        TestLwjglxRange();
        printf("== 其余档（≥1.13）==\n");
        TestOtherRanges();
        printf("== 退化输入 ==\n");
        TestDegenerate();

        printf("\n合计：PASS %d / FAIL %d\n", gPass, gFail);
        return gFail == 0 ? 0 : 1;
    }
}
