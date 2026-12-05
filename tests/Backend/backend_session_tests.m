//
//  backend_session_tests.m
//  Air2 —— tests/Backend：会话状态机单测
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  测什么：Air2/Core/Backend/A2BackendSession.m 的迁移表。
//
//  为什么值得单独测：状态机的 bug 不会以「崩溃」形式出现，而是以「上一个会话
//  的资源没被收干净就开了下一个」出现 —— 表现是黑屏 / 输入失效 / 第二次启动必崩。
//  这类问题的真机复现成本极高，唯一划算的办法是把迁移表在 host 上跑满。
//
//  运行：python3 tests/Backend/run_backend_tests.py   （需 macOS + clang）
//

#import <Foundation/Foundation.h>

#import "A2BackendSession.h"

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

static NSString *Name(A2SessionState s) {
    return [A2BackendSession nameForState:s];
}

static const A2SessionState kAllStates[] = {
    A2SessionStateIdle,
    A2SessionStatePreparing,
    A2SessionStateLaunching,
    A2SessionStateRunning,
    A2SessionStateStopping,
};
static const size_t kAllStateCount = sizeof(kAllStates) / sizeof(kAllStates[0]);

/// 期望合法的 7 条（与 .m 里的表逐条对应）。
static BOOL ExpectedLegal(A2SessionState from, A2SessionState to) {
    if (from == A2SessionStateIdle      && to == A2SessionStatePreparing) return YES;
    if (from == A2SessionStatePreparing && to == A2SessionStateLaunching) return YES;
    if (from == A2SessionStatePreparing && to == A2SessionStateIdle)      return YES;
    if (from == A2SessionStateLaunching && to == A2SessionStateRunning)   return YES;
    if (from == A2SessionStateLaunching && to == A2SessionStateStopping)  return YES;
    if (from == A2SessionStateRunning   && to == A2SessionStateStopping)  return YES;
    if (from == A2SessionStateStopping  && to == A2SessionStateIdle)      return YES;
    return NO;
}

// ---------------------------------------------------------------------------
// 1. 完整启动—运行—停止—复位：一条正常主线
// ---------------------------------------------------------------------------
static void testHappyPath(void) {
    A2BackendSession *s = [[A2BackendSession alloc] init];
    ok(s.state == A2SessionStateIdle, @"新建会话处于 Idle");
    ok([s transitionTo:A2SessionStatePreparing], @"Idle → Preparing 合法");
    ok([s transitionTo:A2SessionStateLaunching], @"Preparing → Launching 合法");
    ok([s transitionTo:A2SessionStateRunning], @"Launching → Running 合法");
    ok([s transitionTo:A2SessionStateStopping], @"Running → Stopping 合法");
    ok([s transitionTo:A2SessionStateIdle], @"Stopping → Idle 合法");
    ok(s.state == A2SessionStateIdle, @"走完一轮回到 Idle");
    ok(s.lastIllegalTransition == nil, @"全程没有非法迁移记录");
}

// ---------------------------------------------------------------------------
// 2. 两条失败路径（预检失败 / 启动即崩）
// ---------------------------------------------------------------------------
static void testFailurePaths(void) {
    // 预检失败：Preparing → Idle（用户改完设置能再点启动）
    A2BackendSession *s1 = [[A2BackendSession alloc] init];
    [s1 transitionTo:A2SessionStatePreparing];
    ok([s1 transitionTo:A2SessionStateIdle], @"Preparing → Idle 合法（预检失败）");
    ok([s1 transitionTo:A2SessionStatePreparing], @"失败后可以再次开始（不被状态卡住）");

    // 启动即崩：Launching → Stopping → Idle（资源必须先收）
    A2BackendSession *s2 = [[A2BackendSession alloc] init];
    [s2 transitionTo:A2SessionStatePreparing];
    [s2 transitionTo:A2SessionStateLaunching];
    ok([s2 transitionTo:A2SessionStateStopping], @"Launching → Stopping 合法（启动即崩）");
    ok([s2 transitionTo:A2SessionStateIdle], @"Stopping → Idle 合法");
}

// ---------------------------------------------------------------------------
// 3. 非法迁移：全组合遍历（5×5 = 25，合法 7，非法 18）
// ---------------------------------------------------------------------------
static void testAllCombinations(void) {
    int legalSeen = 0;
    int illegalSeen = 0;
    int mismatches = 0;

    for (size_t i = 0; i < kAllStateCount; i++) {
        for (size_t j = 0; j < kAllStateCount; j++) {
            A2SessionState from = kAllStates[i];
            A2SessionState to = kAllStates[j];
            BOOL expected = ExpectedLegal(from, to);
            BOOL declared = [A2BackendSession isTransitionFrom:from to:to];

            if (expected) legalSeen++; else illegalSeen++;
            if (expected != declared) {
                mismatches++;
                printf("      不一致: %s→%s 期望=%d 实得=%d\n",
                       Name(from).UTF8String, Name(to).UTF8String, expected, declared);
            }

            // 同一个组合在实例上也要表现一致：合法改状态、非法保持原状并留痕
            A2BackendSession *s = [[A2BackendSession alloc] init];
            // 先把实例推到 from 状态（走一条合法路径，避免直接改私有字段）
            switch (from) {
                case A2SessionStateIdle:
                    break;
                case A2SessionStatePreparing:
                    [s transitionTo:A2SessionStatePreparing];
                    break;
                case A2SessionStateLaunching:
                    [s transitionTo:A2SessionStatePreparing];
                    [s transitionTo:A2SessionStateLaunching];
                    break;
                case A2SessionStateRunning:
                    [s transitionTo:A2SessionStatePreparing];
                    [s transitionTo:A2SessionStateLaunching];
                    [s transitionTo:A2SessionStateRunning];
                    break;
                case A2SessionStateStopping:
                    [s transitionTo:A2SessionStatePreparing];
                    [s transitionTo:A2SessionStateLaunching];
                    [s transitionTo:A2SessionStateStopping];
                    break;
            }
            if (s.state != from) {
                mismatches++;
                printf("      前置失败: 期望 %s 实得 %s\n",
                       Name(from).UTF8String, Name(s.state).UTF8String);
                continue;
            }

            BOOL applied = [s transitionTo:to];
            if (expected) {
                if (!applied || s.state != to) {
                    mismatches++;
                    printf("      合法迁移未生效: %s→%s\n",
                           Name(from).UTF8String, Name(to).UTF8String);
                }
            } else {
                if (applied || s.state != from) {
                    mismatches++;
                    printf("      非法迁移被接受: %s→%s\n",
                           Name(from).UTF8String, Name(to).UTF8String);
                }
                if (s.lastIllegalTransition == nil) {
                    mismatches++;
                    printf("      非法迁移未留痕: %s→%s\n",
                           Name(from).UTF8String, Name(to).UTF8String);
                }
            }
        }
    }

    printf("      组合：合法 %d 条，非法 %d 条\n", legalSeen, illegalSeen);
    ok(legalSeen == 7, @"迁移表恰好 7 条合法迁移");
    ok(illegalSeen == 18, @"其余 18 种组合全部非法");
    ok(mismatches == 0, @"25 种组合的声明与实例行为逐一对齐");
}

// ---------------------------------------------------------------------------
// 4. 非法迁移后的留痕与清除
// ---------------------------------------------------------------------------
static void testIllegalTransitionTrace(void) {
    A2BackendSession *s = [[A2BackendSession alloc] init];
    ok([s transitionTo:A2SessionStateRunning] == NO, @"Idle → Running 被拒绝");
    ok([s.lastIllegalTransition isEqualToString:@"Idle→Running"], @"留痕为 Idle→Running");
    ok(s.state == A2SessionStateIdle, @"被拒绝后状态不变（不自动纠正）");

    ok([s transitionTo:A2SessionStatePreparing], @"随后合法迁移成功");
    ok(s.lastIllegalTransition == nil, @"合法迁移后清掉陈旧留痕");

    ok([s transitionTo:A2SessionStatePreparing] == NO, @"Preparing → Preparing 不是合法迁移");
    ok([s.lastIllegalTransition isEqualToString:@"Preparing→Preparing"], @"自迁移也算非法并留痕");
}

int main(void) {
    @autoreleasepool {
        printf("== 正常主线 ==\n");
        testHappyPath();
        printf("== 两条失败路径 ==\n");
        testFailurePaths();
        printf("== 全组合遍历 ==\n");
        testAllCombinations();
        printf("== 非法迁移留痕 ==\n");
        testIllegalTransitionTrace();

        printf("\n[backend_session_tests] PASS=%d FAIL=%d\n", gPass, gFail);
    }
    return gFail == 0 ? 0 : 1;
}
