//
//  backend_policy_tests.m
//  Air2 —— tests/Backend：后端选择策略的纯逻辑单测
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  测什么（★直接链接真实实现，不是文本镜像★）：
//    Air2/Core/Backend/A2BackendCapabilities.m
//    Air2/Core/Backend/A2BackendFacts.m
//    Air2/Core/Backend/A2BackendMatrix.m
//    Air2/Core/Backend/A2BackendPolicy.m
//
//  为什么这层必须被锁死：
//    「1.0~1.12.2 默认 self（lwjglx 兼容层）」「1.13~1.16.5 只能 pojav」
//    「JRE 由版本推导」这三条是本轮改造的产品事实。它们一旦被改错，
//    表现是「用户点启动 → 黑屏」，
//    而真机复现一次要装包、传 JRE、等 JVM 起来；这一层是**唯一**能在没有设备、
//    没有 JRE 的情况下把这三条变成红绿灯的地方。
//
//  运行：python3 tests/Backend/run_backend_tests.py   （需 macOS + clang）
//

#import <Foundation/Foundation.h>

#import "A2BackendCapabilities.h"
#import "A2BackendFacts.h"
#import "A2BackendMatrix.h"
#import "A2BackendPolicy.h"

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

static void eqStr(NSString *actual, NSString *expected, NSString *what) {
    BOOL same = (actual == nil && expected == nil) ||
                (actual != nil && expected != nil && [actual isEqualToString:expected]);
    if (!same) {
        printf("      实际=%s 期望=%s\n",
               (actual ?: @"(nil)").UTF8String, (expected ?: @"(nil)").UTF8String);
    }
    ok(same, what);
}

static void eqInt(NSInteger actual, NSInteger expected, NSString *what) {
    if (actual != expected) {
        printf("      实际=%ld 期望=%ld\n", (long)actual, (long)expected);
    }
    ok(actual == expected, what);
}

/// 造一份「预检已完成」的事实。默认 javaInstalled = YES（正常路径）。
static A2BackendFacts *Facts(NSString *versionID, NSInteger javaMajor, NSInteger lwjglMajor) {
    A2BackendFacts *f = [[A2BackendFacts alloc] init];
    f.versionID = versionID;
    f.javaMajor = javaMajor;
    f.lwjglMajor = lwjglMajor;
    f.javaInstalled = YES;
    return f;
}

// ---------------------------------------------------------------------------
// 1. 能力表：两张常量对象的事实
// ---------------------------------------------------------------------------
static void testCapabilities(void) {
    NSDictionary<NSString *, A2BackendCapabilities *> *registry = [A2BackendCapabilities registry];
    eqInt((NSInteger)registry.count, 2, @"能力表注册了正好 2 个后端");

    A2BackendCapabilities *selfCaps = [A2BackendCapabilities selfCapabilities];
    A2BackendCapabilities *pojavCaps = [A2BackendCapabilities pojavCapabilities];
    ok(selfCaps != nil && pojavCaps != nil, @"self / pojav 能力对象都存在");
    eqStr(selfCaps.backendID, A2BackendIDSelf, @"self 能力表的 backendID 与常量一致");
    eqStr(pojavCaps.backendID, A2BackendIDPojav, @"pojav 能力表的 backendID 与常量一致");

    ok([selfCaps.javaMajors containsObject:@8], @"★self 支持 java-8（1.12.2 及更早走 lwjglx）");
    ok([selfCaps.javaMajors containsObject:@17] &&
       [selfCaps.javaMajors containsObject:@21] &&
       [selfCaps.javaMajors containsObject:@25], @"self 支持 java 17/21/25");
    ok(selfCaps.supportsLegacyLWJGL2 == YES, @"self 支持 legacy LWJGL2（LWJGL3+lwjglx 兼容层）");
    ok(selfCaps.providesOwnSurface == NO, @"self 不自带 surface（由宿主注入）");

    ok([pojavCaps.javaMajors containsObject:@8], @"pojav 支持 java-8");
    ok(pojavCaps.supportsLegacyLWJGL2 == YES, @"★pojav 支持 LWJGL2（引入它的唯一理由）");
    ok(pojavCaps.providesOwnSurface == YES, @"pojav 自带 surface");
    ok(pojavCaps.experimental == YES, @"pojav 仍标「实验」（高版本未真机验证）");

    // ★入口策略是合并主线 cace9bd 之后新增的硬事实★：native 现在按 Java 版本分流
    //   （java-8→JLI、现代→JNI），而 Pojav 上游一直是 pJLI_Launch（java-21 也如此）。
    //   两条链在 java-21 上答案不同 ⇒ 必须显式。**这条要是翻了，B2 会静默变 JNI。**
    ok(selfCaps.entryPolicy == A2JvmEntryPolicyAuto,
       @"self 的入口策略是 Auto（交给 native 按 JRE 版本分流）");
    ok(pojavCaps.entryPolicy == A2JvmEntryPolicyJLI,
       @"★pojav 的入口策略是 JLI（不得依赖默认值）★");
}

// ---------------------------------------------------------------------------
// 2. 矩阵：逐段命中与边界
// ---------------------------------------------------------------------------
static void testMatrixRows(void) {
    // 表里 6 行，逐段给代表版本；行数变了这条会红，提醒同步黄金表。
    eqInt((NSInteger)[A2BackendMatrix allRowIDs].count, 6, @"矩阵正好 6 段");

    struct { const char *version; const char *row; NSInteger java; NSInteger lwjgl; } cases[] = {
        { "26.2",                  "matrix.modern-26",     25, 3 },
        { "26.1",                  "matrix.modern-26",     25, 3 },
        { "1.21.1",                "matrix.1.21",          21, 3 },
        { "1.21",                  "matrix.1.21",          21, 3 },
        { "1.20.6",                "matrix.1.17-1.20",     17, 3 },
        { "1.17",                  "matrix.1.17-1.20",     17, 3 },
        { "1.20.1",                "matrix.1.17-1.20",     17, 3 },
        { "1.16.5",                "matrix.1.13-1.16",      8, 3 },
        { "1.13",                  "matrix.1.13-1.16",      8, 3 },
        { "1.12.2",                "matrix.1.7-1.12",       8, 2 },
        { "1.7.10",                "matrix.1.7-1.12",       8, 2 },
        { "1.6.4",                 "matrix.legacy-1.0-1.6",  8, 2 },
        { "1.0",                   "matrix.legacy-1.0-1.6",  8, 2 },
        // 带加载器后缀：只取前三段数字，不能被后缀干扰
        { "1.20.1-forge-47.2.0",   "matrix.1.17-1.20",     17, 3 },
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        NSString *v = @(cases[i].version);
        eqStr([A2BackendMatrix rowIDForVersionID:v], @(cases[i].row),
              [NSString stringWithFormat:@"矩阵命中 %@", v]);
        eqInt([A2BackendMatrix javaMajorForVersionID:v], cases[i].java,
              [NSString stringWithFormat:@"%@ 的 Java 档", v]);
        eqInt([A2BackendMatrix lwjglMajorForVersionID:v], cases[i].lwjgl,
              [NSString stringWithFormat:@"%@ 的 LWJGL 代", v]);
    }
}

static void testMatrixMisses(void) {
    // 落表外/无法解析 ⇒ 一律 nil，不就近取段。
    eqStr([A2BackendMatrix rowIDForVersionID:@"1.22"], nil, @"1.22 不在表内 ⇒ 不猜成 1.21");
    eqStr([A2BackendMatrix rowIDForVersionID:@"1.22.0"], nil, @"1.22.0 不在表内");
    eqStr([A2BackendMatrix rowIDForVersionID:@"24w14a"], nil, @"快照号无法解析 ⇒ nil");
    eqStr([A2BackendMatrix rowIDForVersionID:@""], nil, @"空版本 ⇒ nil");
    eqStr([A2BackendMatrix rowIDForVersionID:nil], nil, @"nil 版本 ⇒ nil");
    eqInt([A2BackendMatrix javaMajorForVersionID:@"24w14a"], 0, @"未命中时 Java 档 = 0");
    eqInt((NSInteger)[A2BackendMatrix allowedBackendIDsForVersionID:@"1.22"].count, 0,
          @"未命中时允许集为空");
}

// ---------------------------------------------------------------------------
// 3. policy：黄金表
// ---------------------------------------------------------------------------
static void testPolicyGolden(void) {
    NSDictionary<NSString *, A2BackendCapabilities *> *caps = [A2BackendCapabilities registry];

    // --- 正常路径：默认后端由矩阵给出 ---
    struct { const char *version; NSInteger java; const char *backend; const char *row; } golden[] = {
        { "26.2",   25, "self",  "matrix.modern-26"   },
        { "1.21.1", 21, "self",  "matrix.1.21"        },
        { "1.20.1", 17, "self",  "matrix.1.17-1.20"   },
        { "1.12.2",  8, "self",  "matrix.1.7-1.12"    },
        { "1.16.5",  8, "pojav", "matrix.1.13-1.16"   },
        { "1.7.10",  8, "self",  "matrix.1.7-1.12"    },
    };
    for (size_t i = 0; i < sizeof(golden) / sizeof(golden[0]); i++) {
        NSString *v = @(golden[i].version);
        A2BackendDecision *d = [A2BackendPolicy decideWithFacts:Facts(v, golden[i].java, 0)
                                                   capabilities:caps];
        NSString *label = [NSString stringWithFormat:@"%@ ⇒ %@", v, @(golden[i].backend)];
        eqStr(d.chosenBackendID, @(golden[i].backend), label);
        eqStr(d.reasonCode, @(golden[i].row), [label stringByAppendingString:@"（reason=rowID）"]);
        eqInt(d.javaMajor, golden[i].java, [label stringByAppendingString:@"（Java 档）"]);
        ok(d.isLaunchable, [label stringByAppendingString:@"（可启动）"]);
        ok([d.allowedBackendIDs containsObject:d.chosenBackendID],
           [label stringByAppendingString:@"（chosen 必在 allowed 内）"]);

        // ★线程策略必须由后端能力决定★：self 走 a2_vmloader 自建大栈线程（Dedicated），
        //   Pojav 的 JLI_Launch 要 thread 0（Main）。写成「看起来都对」的默认值
        //   （比如统一 Dedicated）不会在任何崩溃日志里留下线索，只会在真机上
        //   以 SIGABRT + Cocoa 调用栈出现 —— 那种现场几乎无法反推到策略层。
        A2JvmThreadPolicy expected = caps[d.chosenBackendID].threadPolicy;
        ok(d.threadPolicy == expected,
           [NSString stringWithFormat:@"%@（线程策略与能力表一致：%@）", label,
            expected == A2JvmThreadPolicyMain ? @"main" : @"dedicated"]);

        // ★入口策略同理★：合并主线后 native 按 Java 版本分流，而 Pojav 要吃 JLI。
        //   decision 不带它，接线方就只能自己判断「Pojav 要不要 JLI」—— 判断错的表现
        //   是「VM 换了启动器、崩得很晚」，比线程策略错更难归因。
        A2JvmEntryPolicy expectedEntry = caps[d.chosenBackendID].entryPolicy;
        ok(d.entryPolicy == expectedEntry,
           [NSString stringWithFormat:@"%@（入口策略与能力表一致：%@）", label,
            A2JvmEntryPolicyName(expectedEntry)]);
    }

    // --- 1.12.2 的 allowed 应含 self 且默认 self（自研 lwjglx 兼容层）---
    A2BackendDecision *legacy = [A2BackendPolicy decideWithFacts:Facts(@"1.12.2", 8, 2)
                                                    capabilities:caps];
    ok([legacy.allowedBackendIDs containsObject:A2BackendIDSelf],
       @"1.12.2 允许 self（lwjglx 兼容层）");
    ok([legacy.allowedBackendIDs containsObject:A2BackendIDPojav],
       @"1.12.2 也允许 pojav（真 lwjgl-2 fat jar）");
    eqInt((NSInteger)legacy.allowedBackendIDs.count, 2, @"1.12.2 有 self / pojav 两个可用后端");
    eqStr(legacy.chosenBackendID, A2BackendIDSelf, @"1.12.2 默认 self");

    // --- 26.2 允许 pojav 但默认仍是 self ---
    A2BackendDecision *modern = [A2BackendPolicy decideWithFacts:Facts(@"26.2", 25, 3)
                                                    capabilities:caps];
    ok([modern.allowedBackendIDs containsObject:A2BackendIDPojav], @"26.2 允许 pojav（多一种选择）");
    eqStr(modern.chosenBackendID, A2BackendIDSelf, @"26.2 默认仍是 self（不拿实验路径当默认）");
}

static void testPolicyRejections(void) {
    NSDictionary<NSString *, A2BackendCapabilities *> *caps = [A2BackendCapabilities registry];

    // ≤1.6.4：self 可跑（实测 1.1），默认 self；pojav 对这段未验证，不放开
    A2BackendDecision *tooOld = [A2BackendPolicy decideWithFacts:Facts(@"1.6.4", 8, 2)
                                                    capabilities:caps];
    eqStr(tooOld.chosenBackendID, A2BackendIDSelf, @"1.6.4 可启动，默认 self");
    eqStr(tooOld.reasonCode, @"matrix.legacy-1.0-1.6", @"1.6.4 的理由是 matrix.legacy-1.0-1.6");
    ok(tooOld.isLaunchable, @"1.6.4 isLaunchable = YES");
    eqInt((NSInteger)tooOld.allowedBackendIDs.count, 1, @"1.6.4 只允许 self（pojav 未验证）");

    // JRE 未安装
    A2BackendFacts *noJre = Facts(@"1.12.2", 8, 2);
    noJre.javaInstalled = NO;
    A2BackendDecision *d1 = [A2BackendPolicy decideWithFacts:noJre capabilities:caps];
    eqStr(d1.chosenBackendID, nil, @"JRE 未安装 ⇒ 不可启动");
    eqStr(d1.reasonCode, A2BackendReasonJreMissing, @"JRE 未安装的理由是 jre.missing");

    // 版本落表外
    A2BackendDecision *d2 = [A2BackendPolicy decideWithFacts:Facts(@"1.22", 21, 3)
                                                capabilities:caps];
    eqStr(d2.chosenBackendID, nil, @"表外版本 ⇒ 不可启动");
    eqStr(d2.reasonCode, A2BackendReasonUnknownVersion, @"表外版本的理由是 matrix.unknown-version");

    // facts 自相矛盾：矩阵说 1.20.1 要 java-17，facts 说 21
    A2BackendDecision *d3 = [A2BackendPolicy decideWithFacts:Facts(@"1.20.1", 21, 3)
                                                capabilities:caps];
    eqStr(d3.chosenBackendID, nil, @"facts 与矩阵 Java 档冲突 ⇒ 不可启动（不静默纠正）");
    eqStr(d3.reasonCode, A2BackendReasonFactsInvalid, @"冲突的理由是 facts.invalid");

    // facts 缺 javaMajor
    A2BackendDecision *d4 = [A2BackendPolicy decideWithFacts:Facts(@"1.20.1", 0, 3)
                                                capabilities:caps];
    eqStr(d4.reasonCode, A2BackendReasonFactsInvalid, @"javaMajor=0 ⇒ facts.invalid");

    // facts 缺 versionID
    A2BackendDecision *d5 = [A2BackendPolicy decideWithFacts:Facts(nil, 17, 3)
                                                capabilities:caps];
    eqStr(d5.reasonCode, A2BackendReasonFactsInvalid, @"versionID=nil ⇒ facts.invalid");

    // 能力表为空（未注册任何后端）
    A2BackendDecision *d6 = [A2BackendPolicy decideWithFacts:Facts(@"1.12.2", 8, 2)
                                                capabilities:@{}];
    eqStr(d6.chosenBackendID, nil, @"能力表为空 ⇒ 不可启动");
    eqStr(d6.reasonCode, A2BackendReasonNoCapableBackend, @"能力表为空的理由是 none.no-capable-backend");

    // 自造一个「声称支持 java8 但不支持 LWJGL2」的后端：1.12.2 段必须把它过滤掉
    A2BackendCapabilities *fake = [[A2BackendCapabilities alloc] initWithBackendID:@"fake"
                                                                        javaMajors:[NSSet setWithObject:@8]
                                                             supportsLegacyLWJGL2:NO
                                                                providesOwnSurface:YES
                                                                      experimental:YES
                                                                      threadPolicy:A2JvmThreadPolicyDedicated];
    A2BackendDecision *d7 = [A2BackendPolicy decideWithFacts:Facts(@"1.12.2", 8, 2)
                                                capabilities:@{ @"fake" : fake }];
    eqStr(d7.chosenBackendID, nil, @"不支持 LWJGL2 的后端不能用于 1.12.2");
    eqStr(d7.reasonCode, A2BackendReasonNoCapableBackend, @"同上，理由 none.no-capable-backend");
}

static void testPolicyOverride(void) {
    NSDictionary<NSString *, A2BackendCapabilities *> *caps = [A2BackendCapabilities registry];

    // 覆盖到允许的后端 ⇒ 生效
    A2BackendFacts *f1 = Facts(@"26.2", 25, 3);
    f1.userOverrideBackendID = A2BackendIDPojav;
    A2BackendDecision *d1 = [A2BackendPolicy decideWithFacts:f1 capabilities:caps];
    eqStr(d1.chosenBackendID, A2BackendIDPojav, @"用户指定 pojav ⇒ 生效");
    eqStr(d1.reasonCode, A2BackendReasonUserOverride, @"覆盖生效的理由是 user.override");

    // 覆盖到不允许的后端 ⇒ 明确拒绝，仍按默认启动（不静默忽略，也不变成不可启动）
    // 1.16.5 段自研不支持（固定管线 GL），只允许 pojav；此处指定 self 应被拒。
    A2BackendFacts *f2 = Facts(@"1.16.5", 8, 3);
    f2.userOverrideBackendID = A2BackendIDSelf;
    A2BackendDecision *d2 = [A2BackendPolicy decideWithFacts:f2 capabilities:caps];
    eqStr(d2.chosenBackendID, A2BackendIDPojav, @"1.16.5 指定 self 被拒 ⇒ 仍按 pojav 启动");
    eqStr(d2.reasonCode, A2BackendReasonUserOverrideRejected,
          @"覆盖被拒的理由是 user.override-rejected");

    // 1.12.2 现在 self 可跑 ⇒ 指定 self 应生效（改动前是拒绝）
    A2BackendFacts *f2b = Facts(@"1.12.2", 8, 2);
    f2b.userOverrideBackendID = A2BackendIDSelf;
    A2BackendDecision *d2b = [A2BackendPolicy decideWithFacts:f2b capabilities:caps];
    eqStr(d2b.chosenBackendID, A2BackendIDSelf, @"1.12.2 指定 self ⇒ 生效");
    eqStr(d2b.reasonCode, A2BackendReasonUserOverride, @"生效理由是 user.override");

    // 覆盖到根本不存在的后端 ⇒ 同样拒绝
    A2BackendFacts *f3 = Facts(@"26.2", 25, 3);
    f3.userOverrideBackendID = @"does-not-exist";
    A2BackendDecision *d3 = [A2BackendPolicy decideWithFacts:f3 capabilities:caps];
    eqStr(d3.chosenBackendID, A2BackendIDSelf, @"未注册的后端 ID 被拒 ⇒ 仍按 self 启动");
    eqStr(d3.reasonCode, A2BackendReasonUserOverrideRejected, @"未注册 ID 也算拒绝");

    // 判据行：必须带 chosen 与 reason，供真机排障
    A2BackendDecision *d4 = [A2BackendPolicy decideWithFacts:Facts(@"1.12.2", 8, 2)
                                                capabilities:caps];
    ok([d4.criterionLine containsString:@"chosen=self"], @"判据行含 chosen=self");
    ok([d4.criterionLine containsString:@"reason=matrix.1.7-1.12"], @"判据行含 reason=rowID");
    // 判据行必须带入口策略：真机上「这次到底走 JLI 还是 JNI」只能从这一行看。
    ok([d4.criterionLine containsString:@"entry=auto"], @"判据行含 entry=auto（self 走版本分流）");
}

// ---------------------------------------------------------------------------
// 4. 不变式：任何决策的 chosen 都在 allowed 内（遍历所有用例再兜一遍）
// ---------------------------------------------------------------------------
static void testDecisionInvariant(void) {
    NSDictionary<NSString *, A2BackendCapabilities *> *caps = [A2BackendCapabilities registry];
    NSString *versions[] = { @"26.2", @"1.21.1", @"1.20.1", @"1.16.5", @"1.12.2", @"1.6.4", @"1.22" };
    NSInteger javas[] = { 8, 17, 21, 25 };
    int checked = 0;
    int violations = 0;
    for (size_t v = 0; v < sizeof(versions) / sizeof(versions[0]); v++) {
        for (size_t j = 0; j < sizeof(javas) / sizeof(javas[0]); j++) {
            A2BackendDecision *d = [A2BackendPolicy decideWithFacts:Facts(versions[v], javas[j], 0)
                                                        capabilities:caps];
            checked++;
            if (d.chosenBackendID != nil && ![d.allowedBackendIDs containsObject:d.chosenBackendID]) {
                violations++;
                printf("      违规: %s java=%ld chosen=%s allowed=%s\n",
                       versions[v].UTF8String, (long)javas[j],
                       d.chosenBackendID.UTF8String,
                       [d.allowedBackendIDs componentsJoinedByString:@","].UTF8String);
            }
            if (d.chosenBackendID == nil && d.allowedBackendIDs.count != 0) {
                violations++;
            }
        }
    }
    if (violations) {
        printf("      共检查 %d 组，违规 %d 组\n", checked, violations);
    }
    ok(violations == 0, @"遍历 7 版本 × 4 Java 档：chosen 必在 allowed 内，且不可启动时 allowed 为空");
}

int main(void) {
    @autoreleasepool {
        printf("== 能力表 ==\n");
        testCapabilities();
        printf("== 矩阵：逐段命中 ==\n");
        testMatrixRows();
        printf("== 矩阵：表外与解析失败 ==\n");
        testMatrixMisses();
        printf("== policy：黄金表 ==\n");
        testPolicyGolden();
        printf("== policy：拒绝路径 ==\n");
        testPolicyRejections();
        printf("== policy：用户覆盖 ==\n");
        testPolicyOverride();
        printf("== 不变式 ==\n");
        testDecisionInvariant();

        printf("\n[backend_policy_tests] PASS=%d FAIL=%d\n", gPass, gFail);
    }
    return gFail == 0 ? 0 : 1;
}
