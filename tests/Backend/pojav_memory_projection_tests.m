//
//  pojav_memory_projection_tests.m
//  Air2 —— tests/Backend：Pojav 内存档位投影的纯逻辑单测
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  测什么（★直接链接真实实现★）：
//    Air2/Player/Backends/Pojav/PojavMemoryProjection.m
//    Air2/Utils/A2LaunchMemory.m（预算算法的唯一真相，投影只调它）
//
//  为什么值得测：`-Xmx` 算错的两种失败形态都不会报错 ——
//    · 太小 ⇒ JVM 起得来但进世界 OOM（玩家看到的是"卡死"）；
//    · 太大 ⇒ iOS jetsam 直接 kill，**没有任何 Java 异常、没有堆栈**
//      （上游 `A2MemorySettings.h` 的注释原话：「进游戏几秒后闪退，没有任何错误日志」）。
//  这两条在真机上都极难归因，所以算法必须在离线就被钉死。
//
//  另外这组测试盯的是 ADR-030 的那条**语义差异**：本仓自动档按「真实 available − 预留」算，
//  上游按「物理内存 × 用户比例」算 ⇒ 同机本仓更保守。松开这条断言等于允许某天有人
//  把上游公式抄回来（然后就撑破 jetsam 阈值）。
//
//  运行：python3 tests/Backend/run_backend_tests.py   （需 macOS + clang）
//

#import <Foundation/Foundation.h>

#import "PojavMemoryProjection.h"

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

static void eqInt(NSInteger actual, NSInteger expected, NSString *what) {
    if (actual != expected) {
        gFail++;
        printf("FAIL  %s\n        期望：%ld\n        实际：%ld\n",
               what.UTF8String, (long)expected, (long)actual);
    } else {
        gPass++;
        printf("PASS  %s\n", what.UTF8String);
    }
}

// ---------------------------------------------------------------------------
// 自动档：安全顶 = available − 1200，钳到 [256, 6144]
// ---------------------------------------------------------------------------
static void TestAuto() {
    PojavMemoryPlan *p = [PojavMemoryProjection planWithAvailableMB:3000
                                                         physicalMB:6144
                                                        requestedMB:0
                                                               mode:A2LaunchMemoryModeAuto];
    eqInt(p.effectiveHeapMB, 1800, @"自动档：available=3000 ⇒ xmx=1800（3000−1200）");
    eqInt(p.processLimitMB, 1800, @"自动档：processLimit = 安全顶 1800");
    eqInt(p.deviceMemoryMB, 6144, @"自动档：deviceMemory 原样透传物理内存");
    ok(!p.clampedByCeiling, @"自动档：不报 clamped");
    ok([p.modeName isEqualToString:@"auto"], @"自动档：modeName=auto");
    ok([p.probeSource isEqualToString:@"api"], @"自动档：有 available ⇒ probeSource=api");

    // ★上游公式 vs 本仓公式的分歧点★：同一台 6144MB 设备，上游会按 phys×ratio 给 3072，
    // 本仓按 available 给 1800。这条断言就是「分歧是显式的、有意的」的书面证据。
    ok(p.effectiveHeapMB < 3072, @"自动档：本仓口径比上游 phys×0.5 更保守（ADR-030 记账）");
}

// ---------------------------------------------------------------------------
// 手动档：取用户值，超顶压回，低于下限抬到 256
// ---------------------------------------------------------------------------
static void TestManual() {
    PojavMemoryPlan *under = [PojavMemoryProjection planWithAvailableMB:3000
                                                             physicalMB:6144
                                                            requestedMB:1024
                                                                   mode:A2LaunchMemoryModeManual];
    eqInt(under.effectiveHeapMB, 1024, @"手动档：1024 ≤ 顶 ⇒ xmx=1024");
    ok(!under.clampedByCeiling, @"手动档：没超顶 ⇒ clamped=0");

    PojavMemoryPlan *over = [PojavMemoryProjection planWithAvailableMB:3000
                                                            physicalMB:6144
                                                           requestedMB:4096
                                                                  mode:A2LaunchMemoryModeManual];
    eqInt(over.effectiveHeapMB, 1800, @"手动档：4096 > 顶 ⇒ 压回 1800");
    ok(over.clampedByCeiling, @"手动档：超顶 ⇒ clamped=1（预期行为，不是 bug）");
    eqInt(over.requestedMB, 4096, @"手动档：requested 原样带出（判据行要用）");

    // 边界：正好等于顶 ⇒ 不算被压（否则日志里会出现一堆"我填对了还是 clamped"）
    PojavMemoryPlan *exact = [PojavMemoryProjection planWithAvailableMB:3000
                                                             physicalMB:6144
                                                            requestedMB:1800
                                                                   mode:A2LaunchMemoryModeManual];
    eqInt(exact.effectiveHeapMB, 1800, @"手动档：requested == 顶 ⇒ xmx=1800");
    ok(!exact.clampedByCeiling, @"手动档：requested == 顶 ⇒ clamped=0（相等不算被压）");

    // 低于下限：抬到 256，但**不**报 clamped（下限不是"被顶压"，语义不同）
    PojavMemoryPlan *tiny = [PojavMemoryProjection planWithAvailableMB:3000
                                                            physicalMB:6144
                                                           requestedMB:100
                                                                  mode:A2LaunchMemoryModeManual];
    eqInt(tiny.effectiveHeapMB, 256, @"手动档：100 < 下限 ⇒ 抬到 256");
    ok(!tiny.clampedByCeiling, @"手动档：被下限抬起 ⇒ clamped 仍为 0（该字段只表示「被顶压」）");

    // 手动档但没给值（0 / 负数）⇒ 上游语义等同自动档
    PojavMemoryPlan *zero = [PojavMemoryProjection planWithAvailableMB:3000
                                                            physicalMB:6144
                                                           requestedMB:0
                                                                  mode:A2LaunchMemoryModeManual];
    eqInt(zero.effectiveHeapMB, 1800, @"手动档 req=0 ⇒ 回落安全顶 1800");
    ok(!zero.clampedByCeiling, @"手动档 req=0 ⇒ clamped=0");
    ok([zero.modeName isEqualToString:@"manual"], @"手动档 req=0 ⇒ modeName 仍是 manual（如实反映配置）");

    PojavMemoryPlan *negative = [PojavMemoryProjection planWithAvailableMB:3000
                                                               physicalMB:6144
                                                              requestedMB:-5
                                                                     mode:A2LaunchMemoryModeManual];
    eqInt(negative.effectiveHeapMB, 1800, @"手动档 req=-5 ⇒ 回落安全顶 1800");
    ok(!negative.clampedByCeiling, @"手动档 req=-5 ⇒ clamped=0");

    // 离谱值：不能溢出、不能超出天花板
    PojavMemoryPlan *huge = [PojavMemoryProjection planWithAvailableMB:3000
                                                            physicalMB:6144
                                                           requestedMB:NSIntegerMax
                                                                  mode:A2LaunchMemoryModeManual];
    eqInt(huge.effectiveHeapMB, 1800, @"手动档 req=NSIntegerMax ⇒ 压回安全顶 1800（不溢出）");
    ok(huge.clampedByCeiling, @"手动档 req=NSIntegerMax ⇒ clamped=1");
}

// ---------------------------------------------------------------------------
// 退化路径：没拿到 available ⇒ 物理内存 × 0.6；两个都没有 ⇒ 1024 保底
// ---------------------------------------------------------------------------
static void TestFallback() {
    PojavMemoryPlan *byPhys = [PojavMemoryProjection planWithAvailableMB:0
                                                              physicalMB:6144
                                                             requestedMB:0
                                                                    mode:A2LaunchMemoryModeAuto];
    eqInt(byPhys.processLimitMB, 3686, @"退化①：available=0 ⇒ 6144×0.6=3686");
    eqInt(byPhys.effectiveHeapMB, 3686, @"退化①：xmx = 3686");
    ok([byPhys.probeSource isEqualToString:@"default"], @"退化①：probeSource=default（不是绿，是「没读数」）");

    PojavMemoryPlan *none = [PojavMemoryProjection planWithAvailableMB:0
                                                            physicalMB:0
                                                           requestedMB:0
                                                                  mode:A2LaunchMemoryModeAuto];
    eqInt(none.processLimitMB, 1024, @"退化②：两个读数都没有 ⇒ 1024 保底");
    eqInt(none.deviceMemoryMB, 0, @"退化②：物理内存不臆造（如实为 0）");
    ok([none.probeSource isEqualToString:@"default"], @"退化②：probeSource=default");

    // nil 探测对象 == 「没探测」，不是「0MB 可用」
    PojavMemoryPlan *nilProbe = [PojavMemoryProjection planWithProbe:nil
                                                        requestedMB:0
                                                               mode:A2LaunchMemoryModeAuto];
    eqInt(nilProbe.effectiveHeapMB, 1024, @"nil 探测 ⇒ 与「两个读数都为 0」同一条路径（1024）");
    ok([nilProbe.probeSource isEqualToString:@"default"], @"nil 探测 ⇒ probeSource=default");
}

// ---------------------------------------------------------------------------
// 钳制边界：低于下限抬到 256；高于天花板压到 6144
// ---------------------------------------------------------------------------
static void TestClamp() {
    PojavMemoryPlan *low = [PojavMemoryProjection planWithAvailableMB:100
                                                           physicalMB:6144
                                                          requestedMB:0
                                                                 mode:A2LaunchMemoryModeAuto];
    eqInt(low.processLimitMB, 256, @"available=100 ⇒ 100−1200 < 0 ⇒ 抬到下限 256");

    PojavMemoryPlan *high = [PojavMemoryProjection planWithAvailableMB:100000
                                                            physicalMB:16384
                                                           requestedMB:0
                                                                  mode:A2LaunchMemoryModeAuto];
    eqInt(high.processLimitMB, 6144, @"available=100000 ⇒ 压到天花板 6144");

    PojavMemoryPlan *manualHigh = [PojavMemoryProjection planWithAvailableMB:100000
                                                                 physicalMB:16384
                                                                requestedMB:8192
                                                                       mode:A2LaunchMemoryModeManual];
    eqInt(manualHigh.effectiveHeapMB, 6144, @"手动 8192 ⇒ 天花板 6144（先按顶压，再按上限钳）");
    ok(manualHigh.clampedByCeiling, @"手动 8192 ⇒ clamped=1");
}

// ---------------------------------------------------------------------------
// 判据行：可 grep、字段齐全、大小写稳定
// ---------------------------------------------------------------------------
static void TestSummaryLine() {
    PojavMemoryPlan *p = [PojavMemoryProjection planWithAvailableMB:3000
                                                         physicalMB:6144
                                                        requestedMB:4096
                                                               mode:A2LaunchMemoryModeManual];
    NSString *line = [p summaryLine];
    ok([line hasPrefix:@"[POJAV-MEM] "], @"判据行以 [POJAV-MEM] 开头（可 grep）");
    ok([line containsString:@"mode=manual"], @"判据行含 mode=manual");
    ok([line containsString:@"req=4096"], @"判据行含 req=4096");
    ok([line containsString:@"ceiling=1800"], @"判据行含 ceiling=1800");
    ok([line containsString:@"xmx=1800"], @"判据行含 xmx=1800");
    ok([line containsString:@"clamped=1"], @"判据行含 clamped=1");
    ok([line containsString:@"phys=6144"], @"判据行含 phys=6144");
    ok([line containsString:@"src=api"], @"判据行含 src=api");

    // 幂等：同一输入两次调用 ⇒ 判据行逐字相同（否则日志无法对账）
    PojavMemoryPlan *again = [PojavMemoryProjection planWithAvailableMB:3000
                                                            physicalMB:6144
                                                           requestedMB:4096
                                                                  mode:A2LaunchMemoryModeManual];
    ok([[again summaryLine] isEqualToString:line], @"同一输入两次投影 ⇒ 判据行逐字相同");
}

// ---------------------------------------------------------------------------
// 注入点：门面没设 provider 时必须「可辨识地退化」，而不是悄悄给个值
// ---------------------------------------------------------------------------
static void TestInjection() {
    PojavMemoryProjectionClearInputProvider();
    ok(![PojavMemoryProjection hasInjectedInputs], @"未注入 ⇒ hasInjectedInputs=NO");

    PojavMemoryPlan *fallback = [PojavMemoryProjection planWithInjectedInputs];
    eqInt(fallback.effectiveHeapMB, 1024, @"未注入 ⇒ 走「没探测」保底 1024");
    ok([fallback.probeSource isEqualToString:@"default"], @"未注入 ⇒ 判据行标 src=default（可辨识）");

    // 注入一个「真实读数」的 provider：3000MB 可用 ⇒ 1800
    PojavMemoryProjectionSetInputProvider(^PojavMemoryPlan *(void) {
        return [PojavMemoryProjection planWithAvailableMB:3000
                                               physicalMB:6144
                                              requestedMB:0
                                                     mode:A2LaunchMemoryModeAuto];
    });
    ok([PojavMemoryProjection hasInjectedInputs], @"注入后 ⇒ hasInjectedInputs=YES");
    eqInt([[PojavMemoryProjection planWithInjectedInputs] effectiveHeapMB], 1800,
          @"注入后 ⇒ 用注入的读数算（1800），不再走保底");

    // 重复设置以最后一次为准（门面换了设备读数/用户改了档位都走这条）
    PojavMemoryProjectionSetInputProvider(^PojavMemoryPlan *(void) {
        return [PojavMemoryProjection planWithAvailableMB:3000
                                               physicalMB:6144
                                              requestedMB:1024
                                                     mode:A2LaunchMemoryModeManual];
    });
    eqInt([[PojavMemoryProjection planWithInjectedInputs] effectiveHeapMB], 1024,
          @"重复设置 ⇒ 以最后一次为准（手动 1024）");

    PojavMemoryProjectionClearInputProvider();
    ok(![PojavMemoryProjection hasInjectedInputs], @"清空后 ⇒ hasInjectedInputs=NO");
    eqInt([[PojavMemoryProjection planWithInjectedInputs] effectiveHeapMB], 1024,
          @"清空后 ⇒ 回到保底 1024");
}

int main(void) {
    @autoreleasepool {
        printf("== PojavMemoryProjection 单测 ==\n");

        printf("== 自动档 ==\n");
        TestAuto();
        printf("== 手动档 ==\n");
        TestManual();
        printf("== 退化路径 ==\n");
        TestFallback();
        printf("== 钳制边界 ==\n");
        TestClamp();
        printf("== 判据行 ==\n");
        TestSummaryLine();
        printf("== 注入点 ==\n");
        TestInjection();

        printf("\n合计：PASS %d / FAIL %d\n", gPass, gFail);
        return gFail == 0 ? 0 : 1;
    }
}
