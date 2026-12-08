//
//  backend_flow_tests.m
//  Air2 —— tests/Backend：一条「选后端 → 造请求 → 交给后端」的端到端数据流
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  测什么：A2BackendFacts → A2BackendPolicy → A2BackendDecision → A2BackendRequest
//          → A2PojavBackend（门面）
//
//  为什么需要这一层（其余三组各自只测自己那一格）：
//    policy 组证明「决策对不对」，request 组证明「请求形状对不对」，protocol 组证明
//    「门面偏不偏移」。但三组都通过、拼起来仍然可能是错的 —— 只要中间有任何一处
//    **忘了把 decision 的字段放进 request**。那条链的错误表现是：
//    1.16.5 在 UI 上选中 Pojav，实际却按 Auto 入口（JNI）起 VM，崩得很晚。
//    真机上一旦出现，几乎不可能从日志反推到「是接线时漏抄了一个字段」。
//
//  这组测试就是「协调方将来要写的那段代码」的可执行版本：
//    决定 → 造请求 → 交后端 → 收事件。谁改坏了中间任何一环，这里立刻红。
//
//  运行：python3 tests/Backend/run_backend_tests.py   （需 macOS + clang）
//

#import <Foundation/Foundation.h>

#import "A2BackendFacts.h"
#import "A2BackendMatrix.h"
#import "A2BackendCapabilities.h"
#import "A2BackendPolicy.h"
#import "A2BackendRequest.h"
#import "A2PojavBackend.h"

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
    BOOL same = (actual == expected) || [actual isEqualToString:expected];
    if (!same) {
        printf("      实际=%s 期望=%s\n",
               (actual ?: @"(nil)").UTF8String, (expected ?: @"(nil)").UTF8String);
    }
    ok(same, what);
}

static A2BackendFacts *Facts(NSString *versionID, NSInteger javaMajor, NSInteger lwjglMajor) {
    A2BackendFacts *f = [[A2BackendFacts alloc] init];
    f.versionID = versionID;
    f.javaMajor = javaMajor;
    f.lwjglMajor = lwjglMajor;
    f.javaInstalled = YES;
    return f;
}

/// 协调方「把决定变成请求」的最小形态。
///
/// ★这四个字段是重点★：backendID / threadPolicy / entryPolicy / javaMajor 全部来自
/// decision，一个都不许由调用点自己判断。少抄一个（尤其是 entryPolicy），
/// 就是一次「UI 说 Pojav、实际走 JNI」的静默错路。
static A2BackendRequest *RequestFromDecision(A2BackendDecision *d) {
    return [[A2BackendRequest alloc] initWithBackendID:d.chosenBackendID
                                             versionID:@"1.16.5"
                                              javaHome:@"/A2T/java-8"
                                             javaMajor:d.javaMajor
                                          threadPolicy:d.threadPolicy
                                           entryPolicy:d.entryPolicy
                                              memoryMB:2048
                                             mainClass:@"net.kdt.pojavlaunch.PojavLauncher"
                                             classpath:@"/A2T/air2-pojav-core.jar"
                                          jvmArguments:@[ @"-Dpojav.home=/A2T/data" ]
                                      programArguments:@[ @"-u" ]
                                               gameDir:@"/A2T/game"
                                              dataHome:@"/A2T/data"
                                           environment:@{ @"POJAV_HOME" : @"/A2T/data" }
                                     accountProjection:nil];
}

// ---------------------------------------------------------------------------
// 1. 1.16.5：自研跑不了 ⇒ 必须落到 pojav，且入口必须是 JLI
// ---------------------------------------------------------------------------
static void TestOldVersionFallsToPojav(void) {
    NSDictionary *caps = [A2BackendCapabilities registry];
    A2BackendDecision *d = [A2BackendPolicy decideWithFacts:Facts(@"1.16.5", 8, 3)
                                              capabilities:caps];

    eqStr(d.chosenBackendID, A2BackendIDPojav, @"1.16.5 ⇒ 选中 pojav");
    eqStr(d.reasonCode, @"matrix.1.13-1.16", @"1.16.5 的理由是矩阵那一段");
    ok(d.isLaunchable, @"1.16.5 可启动（不是「明确不支持」）");
    ok(d.entryPolicy == A2JvmEntryPolicyJLI, @"★decision 带出 entry=jli★");
    ok(d.threadPolicy == A2JvmThreadPolicyMain, @"decision 带出 thread=main");
    ok(d.javaMajor == 8, @"decision 带出 java=8");

    // 判据行是将来真机排障唯一能看的那一行，两项策略都必须在里面
    ok([d.criterionLine containsString:@"entry=jli"], @"判据行含 entry=jli");
    ok([d.criterionLine containsString:@"thread=main"], @"判据行含 thread=main");

    // ---- 决定 → 请求 ----
    A2BackendRequest *req = RequestFromDecision(d);
    eqStr(req.backendID, A2BackendIDPojav, @"请求 backendID = pojav");
    ok(req.entryPolicy == A2JvmEntryPolicyJLI, @"★请求 entryPolicy = JLI（没有退化成 Auto）★");
    ok(req.threadPolicy == A2JvmThreadPolicyMain, @"请求 threadPolicy = Main");
    ok(req.javaMajor == 8, @"请求 javaMajor = 8");

    NSDictionary *json = [req JSONObject];
    eqStr(json[@"entryPolicy"], @"jli", @"JSON 里 entryPolicy = jli（排障脚本能读到）");

    // ---- 请求 → 门面 ----
    A2PojavBackend *be = [[A2PojavBackend alloc] init];
    __block NSInteger events = 0;
    __block NSError *err = nil;
    BOOL started = [be launchWithRequest:req onEvent:^(A2BackendEvent e, NSError *error) {
        events++;
        err = error;
        ok(e == A2BackendEventDidFail, @"开关未开时事件是 DidFail");
    }];
    ok(started == NO, @"★门面返回 NO：没有假装已启动★");
    ok(events == 1 && err.code == A2PojavBackendErrorDisabled,
       @"原因是 Disabled（已接线但默认关，而不是 NotWired/未知错误）");
    ok(err.domain.length > 0, @"错误带 domain（UI 可按域区分处理）");
}

// ---------------------------------------------------------------------------
// 2. 26.2：自研主场 ⇒ self + Auto，且不许被 Pojav 的东西污染
// ---------------------------------------------------------------------------
static void TestModernVersionStaysSelf(void) {
    NSDictionary *caps = [A2BackendCapabilities registry];
    A2BackendDecision *d = [A2BackendPolicy decideWithFacts:Facts(@"26.2", 25, 3)
                                              capabilities:caps];

    eqStr(d.chosenBackendID, A2BackendIDSelf, @"26.2 ⇒ 选中 self");
    ok(d.entryPolicy == A2JvmEntryPolicyAuto, @"self 的入口是 Auto（交给 native 按版本分流）");
    ok(d.threadPolicy == A2JvmThreadPolicyDedicated, @"self 的线程是 Dedicated");
    ok([d.criterionLine containsString:@"entry=auto"], @"判据行含 entry=auto");
    ok(![d.criterionLine containsString:@"entry=jli"], @"★self 的判据行里不许出现 jli★");
}

// ---------------------------------------------------------------------------
// 3. 覆盖到不允许的后端：拒绝但**仍可启动**（按默认）
// ---------------------------------------------------------------------------
// 用 1.16.5 + 覆盖 self 来测：矩阵这一段 allowed 只有 pojav，所以 self 必然被拒。
// 反过来（26.2 覆盖 pojav）是**合法覆盖**，会生效 —— 两种都要有，否则等于只测了一半。
//
// 这条容易被写成「拒绝 ⇒ 不可启动」，那样用户点一下"self"就变成"该版本不支持"。
static void TestRejectedOverrideStillLaunchable(void) {
    NSDictionary *caps = [A2BackendCapabilities registry];
    A2BackendFacts *f = Facts(@"1.16.5", 8, 3);
    f.userOverrideBackendID = A2BackendIDSelf;
    A2BackendDecision *d = [A2BackendPolicy decideWithFacts:f capabilities:caps];

    eqStr(d.chosenBackendID, A2BackendIDPojav, @"1.16.5 覆盖到 self 被拒 ⇒ 仍按 pojav");
    eqStr(d.reasonCode, A2BackendReasonUserOverrideRejected, @"理由是 user.override-rejected");
    ok(d.isLaunchable, @"仍然是可启动（不是「不支持」）");
    ok(d.entryPolicy == A2JvmEntryPolicyJLI,
       @"★被拒后入口是 pojav 的 JLI（不是被拒那个后端的 Auto）★");
}

// ---------------------------------------------------------------------------
// 4. 没装 java-8：1.16.5 不可启动 —— 这时**不许**造请求
// ---------------------------------------------------------------------------
static void TestMissingJavaBlocksOldVersion(void) {
    NSDictionary *caps = [A2BackendCapabilities registry];
    A2BackendFacts *f = Facts(@"1.16.5", 8, 3);
    f.javaInstalled = NO;
    A2BackendDecision *d = [A2BackendPolicy decideWithFacts:f capabilities:caps];

    ok(!d.isLaunchable, @"没装 java-8 ⇒ 1.16.5 不可启动");
    eqStr(d.chosenBackendID, nil, @"不可启动时 chosen = nil");
    // 不可启动时的策略字段只是占位：协调方必须先看 isLaunchable，不能直接拿去造请求。
    ok(d.entryPolicy == A2JvmEntryPolicyAuto && d.threadPolicy == A2JvmThreadPolicyDedicated,
       @"不可启动时策略字段是占位值（调用方必须先判 isLaunchable）");
}

int main(void) {
    @autoreleasepool {
        printf("== 1.16.5 → pojav（JLI）==\n");
        TestOldVersionFallsToPojav();
        printf("\n== 26.2 → self（Auto）==\n");
        TestModernVersionStaysSelf();
        printf("\n== 覆盖被拒仍可启动 ==\n");
        TestRejectedOverrideStillLaunchable();
        printf("\n== 缺 java-8 不可启动 ==\n");
        TestMissingJavaBlocksOldVersion();

        printf("\n[backend_flow_tests] PASS=%d FAIL=%d\n", gPass, gFail);
    }
    return gFail == 0 ? 0 : 1;
}
