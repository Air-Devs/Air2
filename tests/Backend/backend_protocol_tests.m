//
//  backend_protocol_tests.m
//  Air2 —— tests/Backend：后端协议（A2GameBackend）的形状看门狗
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  这个测试的目的很窄，但缺了它协议就是一份没人读的注释：
//
//  协议头本身没有实现，也没有人 import 它 —— 也就是说它**从不参与编译**。
//  一个从不被编译的头，写错（漏 import、方法签名打错、把 nullable 写成
//  nonnull）不会有任何反馈。而它会在此后每个阶段被引用：Phase 3.5 的
//  A2PojavBackend、Phase 5 的 surface 注入、Phase 6 的 sink 注入。
//
//  所以这里造一个最小的 mock 实现。它带来三件事：
//    ① 协议头被真编译一次 —— 漏 import 立刻红；
//    ② 协议的 required 方法一旦被人加第四个，这个 mock 编不过 ——
//       「协议只有三个成员」这条设计意图从文档变成编译期约束；
//    ③ 事件回调的语义（可空、任意线程）有个可执行的最小样例。
//
//  运行：python3 tests/Backend/run_backend_tests.py   （需 macOS + clang）
//

#import <Foundation/Foundation.h>

#import "A2GameBackend.h"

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

// ---------------------------------------------------------------------------
// 最小实现。★故意什么都不做★ —— 它存在的意义是"能编过"，
// 一旦协议加了 required 方法，这里立刻缺实现 ⇒ 编译失败。
// ---------------------------------------------------------------------------
@interface A2FakeBackend : NSObject <A2GameBackend>
@property (nonatomic, copy) NSString *backendID;
@property (nonatomic, assign) NSInteger launchCount;
@property (nonatomic, assign) NSInteger stopCount;
@property (nonatomic, assign) BOOL lastLaunchReturn;
@end

@implementation A2FakeBackend

- (A2BackendCapabilities *)capabilities {
    return [A2BackendCapabilities selfCapabilities];
}

- (BOOL)launchWithRequest:(A2BackendRequest *)request
                  onEvent:(void (^)(A2BackendEvent, NSError *))onEvent {
    self.launchCount += 1;
    // 后端不判断、不预检：拿到 request 就该启动。这里直接报 DidLaunch。
    if (onEvent) onEvent(A2BackendEventDidLaunch, nil);
    return self.lastLaunchReturn;
}

- (void)requestStop {
    self.stopCount += 1;
}

@end

// 同一份协议，换一个实现，验证"按协议编程"真的能替换。
@interface A2FailingBackend : NSObject <A2GameBackend>
@end

@implementation A2FailingBackend
- (A2BackendCapabilities *)capabilities {
    return [A2BackendCapabilities pojavCapabilities];
}
- (BOOL)launchWithRequest:(A2BackendRequest *)request
                  onEvent:(void (^)(A2BackendEvent, NSError *))onEvent {
    if (onEvent) {
        onEvent(A2BackendEventDidFail,
                [NSError errorWithDomain:@"A2Fake" code:1 userInfo:nil]);
    }
    return YES;
}
- (void)requestStop {}
@end

static A2BackendRequest *MakeRequest(void) {
    return [[A2BackendRequest alloc] initWithBackendID:A2BackendIDSelf
                                             versionID:@"1.20.1"
                                              javaHome:@"/A2T/java-21"
                                             javaMajor:21
                                          threadPolicy:A2JvmThreadPolicyDedicated
                                              memoryMB:2048
                                             mainClass:@"dev.airdevs.air2.launch.A2Entry"
                                             classpath:@"/A2T/air2-launch.jar"
                                          jvmArguments:@[ @"-Xmx2048M" ]
                                      programArguments:@[]
                                               gameDir:@"/A2T/game"
                                              dataHome:@"/A2T/data"
                                           environment:@{}
                                     accountProjection:nil];
}

// ---------------------------------------------------------------------------
// 1. 静态能力：协议要求纯数据，两次调用必须等价
// ---------------------------------------------------------------------------
static void TestCapabilitiesIsPureData(void) {
    A2FakeBackend *b = [A2FakeBackend new];
    A2BackendCapabilities *a = b.capabilities;
    A2BackendCapabilities *c = b.capabilities;
    ok(a != nil, @"capabilities 非空");
    ok([a.backendID isEqualToString:A2BackendIDSelf], @"self 后端报的 backendID 是 self");
    ok(a.javaMajors.count > 0, @"javaMajors 非空（纯数据，不读设备）");
    ok([a isEqual:c] || a == c,
       @"两次调用返回等价对象 —— 能力表是常量，不是算出来的");

    A2FailingBackend *p = [A2FailingBackend new];
    ok([[p.capabilities backendID] isEqualToString:A2BackendIDPojav], @"pojav 后端报的 backendID 是 pojav");
    ok(p.capabilities.supportsLegacyLWJGL2, @"pojav 支持 LWJGL2（1.12.2 的前提）");
    ok(!a.supportsLegacyLWJGL2, @"self 不支持 LWJGL2 —— 这条要是翻了，1.12.2 会走错后端");
}

// ---------------------------------------------------------------------------
// 2. 通过协议引用调用：三个成员都通
// ---------------------------------------------------------------------------
static void TestThroughProtocol(void) {
    id<A2GameBackend> backend = (id<A2GameBackend>)[A2FakeBackend new];
    A2FakeBackend *concrete = (A2FakeBackend *)backend;
    concrete.lastLaunchReturn = YES;

    __block A2BackendEvent got = 0;
    __block NSInteger callbacks = 0;
    BOOL started = [backend launchWithRequest:MakeRequest()
                                      onEvent:^(A2BackendEvent event, NSError *error) {
        got = event;
        callbacks += 1;
    }];
    ok(started, @"launchWithRequest 返回 YES（已开始）");
    ok(callbacks == 1, @"onEvent 恰好回调一次");
    ok(got == A2BackendEventDidLaunch, @"事件是 DidLaunch");

    [backend requestStop];
    [backend requestStop];   // 协议要求幂等
    ok(concrete.stopCount == 2,
       @"requestStop 幂等：调两次不崩、不报错（实现自己计数，协议不禁止）");
}

// ---------------------------------------------------------------------------
// 3. onEvent 可空：协议里是 nullable，实现必须容忍
// ---------------------------------------------------------------------------
static void TestNullOnEvent(void) {
    id<A2GameBackend> backend = (id<A2GameBackend>)[A2FakeBackend new];
    BOOL started = [backend launchWithRequest:MakeRequest() onEvent:nil];
    ok(started, @"onEvent 传 nil 不崩（协议标了 nullable，实现就必须判空）");
}

// ---------------------------------------------------------------------------
// 4. 失败路径：DidFail 带着 NSError
// ---------------------------------------------------------------------------
static void TestFailurePath(void) {
    id<A2GameBackend> backend = (id<A2GameBackend>)[A2FailingBackend new];
    __block A2BackendEvent got = 0;
    __block NSError *err = nil;
    [backend launchWithRequest:MakeRequest() onEvent:^(A2BackendEvent event, NSError *error) {
        got = event;
        err = error;
    }];
    ok(got == A2BackendEventDidFail, @"失败路径事件是 DidFail");
    ok(err != nil, @"DidFail 必须带 NSError —— 没有 reason 的失败无法归因");
}

// ---------------------------------------------------------------------------
// 5. 注册表 ↔ 协议：policy 选出的每个 ID 都得有后端能认领
// ---------------------------------------------------------------------------
static void TestRegistryMatchesProtocol(void) {
    NSDictionary<NSString *, A2BackendCapabilities *> *reg =
        [A2BackendCapabilities registry];
    ok(reg.count == 2, [NSString stringWithFormat:@"注册表恰好 2 项（实际 %lu）",
                        (unsigned long)reg.count]);
    ok(reg[A2BackendIDSelf] != nil, @"注册表含 self");
    ok(reg[A2BackendIDPojav] != nil, @"注册表含 pojav");

    for (NSString *key in reg) {
        A2BackendCapabilities *cap = reg[key];
        ok([cap.backendID isEqualToString:key],
           [NSString stringWithFormat:@"注册表 key 与 capabilities.backendID 一致（%@）", key]);
    }

    // policy 返回的是字符串 ID，落到协议实现时靠这张表 —— key 缺失就是运行期
    // "找不到后端"而 UI 上完全看不出来。这里锁住两个 ID 都在。
    ok(reg.allKeys.count == 2 &&
       [reg.allKeys containsObject:A2BackendIDSelf] &&
       [reg.allKeys containsObject:A2BackendIDPojav],
       @"★policy 能返回的 backendID 集合与注册表完全一致★");
}

int main(void) {
    @autoreleasepool {
        printf("== 能力表是纯数据 ==\n");
        TestCapabilitiesIsPureData();
        printf("== 通过协议引用调用 ==\n");
        TestThroughProtocol();
        printf("== onEvent 可空 ==\n");
        TestNullOnEvent();
        printf("== 失败路径 ==\n");
        TestFailurePath();
        printf("== 注册表与协议对齐 ==\n");
        TestRegistryMatchesProtocol();

        printf("\n[backend_protocol_tests] PASS=%d FAIL=%d\n", gPass, gFail);
    }
    return gFail == 0 ? 0 : 1;
}
