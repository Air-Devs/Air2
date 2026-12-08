//
//  A2PojavBackend.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2PojavBackend.h"

NSString *const A2PojavBackendErrorDomain = @"A2PojavBackendErrorDomain";

@interface A2PojavBackend ()
/// 同步失败时补报一次 `DidFail`（协议没有 `NSError **`，原因只能这么带出去）。
- (void)reportSyncFailure:(A2PojavBackendErrorCode)code
                  message:(NSString *)message
                  onEvent:(nullable void (^)(A2BackendEvent event, NSError *_Nullable error))onEvent;
@end

@implementation A2PojavBackend

#pragma mark - A2GameBackend

- (A2BackendCapabilities *)capabilities {
    // 返回注册表里的**同一份**常量对象：协议要求「两次调用返回等价对象」，
    // 而这里返回的是同一个对象 —— 比"等价"更强，也顺带保证没人能改出一份副本。
    return [A2BackendCapabilities pojavCapabilities];
}

- (BOOL)launchWithRequest:(A2BackendRequest *)request
                  onEvent:(nullable void (^)(A2BackendEvent event, NSError *_Nullable error))onEvent {
    NSParameterAssert(request != nil);

    // ---- 装错后端属于编程错误，不是运行期状况 ----
    // 协调方按 `A2BackendPolicy` 选后端再实例化；拿到的 request 与门面不匹配，
    // 说明接线代码写错了。明确报出来，而不是"凑合用自己的能力声明去跑一遍"。
    if (![request.backendID isEqualToString:A2BackendIDPojav]) {
        [self reportSyncFailure:A2PojavBackendErrorWrongBackend
                        message:[NSString stringWithFormat:
                                 @"A2PojavBackend 收到 backendID=%@ 的 request（应为 pojav）",
                                 request.backendID]
                        onEvent:onEvent];
        return NO;
    }

    // ---- 未接线：明确失败，一个字节的 native 都不碰 ----
    [self reportSyncFailure:A2PojavBackendErrorNotWired
                    message:@"Pojav 后端尚未接线：启动器未搬入、jar 未进 bundle、"
                            @"host 的 forceEntry（JLI）还是 NULL。见 A2PojavBackend.h 的接线清单。"
                    onEvent:onEvent];
    return NO;
}

- (void)requestStop {
    // 幂等且无状态：本类现在没有任何需要卸载的东西（surface / 输入都还没接）。
    // 刻意不在这里做「标记已停止」之类的记账 —— JVM 归 host，会话状态归
    // `A2BackendSession`，后端再存一份就是第三份真相。
}

#pragma mark - 同步失败的上报

/// 同步失败同时补一次 `DidFail`。
///
/// ★这是协议里的一个已知缺口，不是随手多写一行★：`launchWithRequest:onEvent:`
/// 只有 BOOL 返回值，没有 `NSError **`。返回 `NO` 时协调方拿不到**原因**，
/// 只能显示一句"未知错误"；而这里的原因恰恰是必须能显示给用户的那一类
/// （「该版本需要 Pojav 后端，但后端未接线」）。
///
/// 约定（协调方按此处理，别让它变成两套语义）：
///   · **以返回值为准**：`NO` = 本次没有启动，不要进入"等待事件"的状态；
///   · 事件只用于取 `error` 显示原因，**不得**据此再触发一次失败流程/重启。
/// 将来若给协议加 `NSError **`，这个补报就可以删掉 —— 那才是干净解。
- (void)reportSyncFailure:(A2PojavBackendErrorCode)code
                  message:(NSString *)message
                  onEvent:(nullable void (^)(A2BackendEvent event, NSError *_Nullable error))onEvent {
    if (onEvent == nil) return;
    NSError *error = [NSError errorWithDomain:A2PojavBackendErrorDomain
                                         code:code
                                     userInfo:@{ NSLocalizedDescriptionKey : message ?: @"" }];
    onEvent(A2BackendEventDidFail, error);
}

#pragma mark - 诊断

- (NSString *)statusLine {
    A2BackendCapabilities *caps = self.capabilities;
    return [NSString stringWithFormat:
            @"[POJAV-BACKEND] wired=NO reason=not-wired thread=%@ entry=%@ java=%@",
            caps.threadPolicy == A2JvmThreadPolicyMain ? @"main" : @"dedicated",
            A2JvmEntryPolicyName(caps.entryPolicy),
            [[[caps.javaMajors allObjects] sortedArrayUsingSelector:@selector(compare:)]
                componentsJoinedByString:@","]];
}

@end
