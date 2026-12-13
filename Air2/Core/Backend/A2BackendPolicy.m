//
//  A2BackendPolicy.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2BackendPolicy.h"
#import "A2BackendMatrix.h"
#import "A2BackendCapabilities.h"

NSString *const A2BackendReasonUserOverride         = @"user.override";
NSString *const A2BackendReasonUserOverrideRejected = @"user.override-rejected";
NSString *const A2BackendReasonJreMissing           = @"jre.missing";
NSString *const A2BackendReasonUnknownVersion       = @"matrix.unknown-version";
NSString *const A2BackendReasonUnsupported          = @"matrix.unsupported";
NSString *const A2BackendReasonNoCapableBackend     = @"none.no-capable-backend";
NSString *const A2BackendReasonFactsInvalid         = @"facts.invalid";

// 私有工厂（实现在文件末尾）。先声明，避免 `[self decisionWithChosen:...]`
// 在其定义之前被调用时报 "class method not found"。
@interface A2BackendPolicy ()
+ (A2BackendDecision *)decisionWithChosen:(nullable NSString *)chosen
                                    allow:(NSArray<NSString *> *)allow
                               reasonCode:(NSString *)reasonCode
                                   detail:(NSString *)detail
                                javaMajor:(NSInteger)javaMajor
                               lwjglMajor:(NSInteger)lwjglMajor;
@end

@implementation A2BackendDecision

- (instancetype)initWithChosenBackendID:(nullable NSString *)chosenBackendID
                       allowedBackendIDs:(NSArray<NSString *> *)allowedBackendIDs
                              javaMajor:(NSInteger)javaMajor
                             lwjglMajor:(NSInteger)lwjglMajor
                            threadPolicy:(A2JvmThreadPolicy)threadPolicy
                             entryPolicy:(A2JvmEntryPolicy)entryPolicy
                             reasonCode:(NSString *)reasonCode
                           reasonDetail:(NSString *)reasonDetail {
    NSParameterAssert(reasonCode.length > 0);
    self = [super init];
    if (self) {
        _chosenBackendID = [chosenBackendID copy];
        _allowedBackendIDs = [allowedBackendIDs copy] ?: @[];
        _javaMajor = javaMajor;
        _lwjglMajor = lwjglMajor;
        _threadPolicy = threadPolicy;
        _entryPolicy = entryPolicy;
        _reasonCode = [reasonCode copy];
        _reasonDetail = [reasonDetail copy] ?: @"";
        // 不变式：chosen 必须在 allowed 里（否则 UI 会拿到一个「不可用却被选中」的后端）。
        // 这里用 NSAssert 而不是静默纠正 —— 静默纠正会把策略 bug 藏到用户面前才炸。
        NSAssert(chosenBackendID == nil || [_allowedBackendIDs containsObject:chosenBackendID],
                 @"chosen=%@ 不在 allowed=%@ 内", chosenBackendID, _allowedBackendIDs);
    }
    return self;
}

- (instancetype)init {
    NSAssert(NO, @"A2BackendDecision 必须用 initWithChosenBackendID:... 构造");
    return nil;
}

- (BOOL)isLaunchable {
    return self.chosenBackendID != nil;
}

- (NSString *)criterionLine {
    return [NSString stringWithFormat:@"[BACKEND] chosen=%@ allowed=%@ reason=%@ java=%ld lwjgl=%ld thread=%@ entry=%@",
            self.chosenBackendID ?: @"none",
            [self.allowedBackendIDs componentsJoinedByString:@","] ?: @"",
            self.reasonCode,
            (long)self.javaMajor,
            (long)self.lwjglMajor,
            self.threadPolicy == A2JvmThreadPolicyMain ? @"main" : @"dedicated",
            A2JvmEntryPolicyName(self.entryPolicy)];
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<A2BackendDecision %@>", [self criterionLine]];
}

@end

@implementation A2BackendPolicy

+ (A2BackendDecision *)decideWithFacts:(A2BackendFacts *)facts {
    return [self decideWithFacts:facts capabilities:[A2BackendCapabilities registry]];
}

+ (A2BackendDecision *)decideWithFacts:(A2BackendFacts *)facts
                          capabilities:(NSDictionary<NSString *, A2BackendCapabilities *> *)capabilities {
    NSString *versionID = facts.versionID ?: @"";

    // ---- 1. 事实自检：缺东西就明确说缺什么，不猜 ----
    if (versionID.length == 0) {
        return [self decisionWithChosen:nil
                                  allow:@[]
                              reasonCode:A2BackendReasonFactsInvalid
                                  detail:@"没有版本标识：无法判定用哪档 Java"
                               javaMajor:0
                              lwjglMajor:0];
    }
    if (facts.javaMajor <= 0) {
        return [self decisionWithChosen:nil
                                  allow:@[]
                              reasonCode:A2BackendReasonFactsInvalid
                                  detail:[NSString stringWithFormat:
                                          @"版本 %@ 没有推导出 Java 档（facts.javaMajor=0）", versionID]
                               javaMajor:0
                              lwjglMajor:0];
    }

    // ---- 2. 查表 ----
    NSString *rowID = [A2BackendMatrix rowIDForVersionID:versionID];
    if (rowID == nil) {
        return [self decisionWithChosen:nil
                                  allow:@[]
                              reasonCode:A2BackendReasonUnknownVersion
                                  detail:[NSString stringWithFormat:
                                          @"版本 %@ 不在支持矩阵内（矩阵是代码事实，需人工确认后才能加入）",
                                          versionID]
                               javaMajor:0
                              lwjglMajor:0];
    }
    const NSInteger matrixJava = [A2BackendMatrix javaMajorForVersionID:versionID];
    const NSInteger matrixLwjgl = [A2BackendMatrix lwjglMajorForVersionID:versionID];

    // 事实与矩阵必须一致。不一致 ⇒ 调用方推导错了，直接判非法。
    // ★这里绝不能「以矩阵为准」静默纠正★：那会让预检层的 bug 变成「用户以为改了设置却没生效」。
    if (facts.javaMajor != matrixJava) {
        return [self decisionWithChosen:nil
                                  allow:@[]
                              reasonCode:A2BackendReasonFactsInvalid
                                  detail:[NSString stringWithFormat:
                                          @"版本 %@ 的 Java 档自相矛盾：facts=%ld，矩阵=%ld",
                                          versionID, (long)facts.javaMajor, (long)matrixJava]
                               javaMajor:matrixJava
                              lwjglMajor:matrixLwjgl];
    }

    // ---- 3. JRE 未安装 ⇒ 不可启动（不静默退到别的档）----
    if (!facts.javaInstalled) {
        return [self decisionWithChosen:nil
                                  allow:@[]
                              reasonCode:A2BackendReasonJreMissing
                                  detail:[NSString stringWithFormat:
                                          @"版本 %@ 需要 java-%ld，但本机没有这一档运行时",
                                          versionID, (long)matrixJava]
                               javaMajor:matrixJava
                              lwjglMajor:matrixLwjgl];
    }

    // ---- 4. 矩阵允许集为空 ⇒ 该段明确不支持 ----
    NSArray<NSString *> *matrixAllowed = [A2BackendMatrix allowedBackendIDsForVersionID:versionID];
    if (matrixAllowed.count == 0) {
        return [self decisionWithChosen:nil
                                  allow:@[]
                              reasonCode:A2BackendReasonUnsupported
                                  detail:[NSString stringWithFormat:
                                          @"版本 %@ 明确不支持（%@）",
                                          versionID,
                                          [A2BackendMatrix versionRangeForVersionID:versionID]]
                               javaMajor:matrixJava
                              lwjglMajor:matrixLwjgl];
    }

    // ---- 5. 与能力求交 ----
    NSMutableArray<NSString *> *available = [NSMutableArray arrayWithCapacity:matrixAllowed.count];
    for (NSString *backendID in matrixAllowed) {
        A2BackendCapabilities *caps = capabilities[backendID];
        if (caps == nil) continue;                                  // 未注册 = 不存在
        if (![caps.javaMajors containsObject:@(facts.javaMajor)]) continue;
        if (facts.lwjglMajor > 0 && facts.lwjglMajor != matrixLwjgl) {
            // 事实与矩阵的 LWJGL 代不一致：同样是调用方 bug，不参与求交。
            continue;
        }
        if (matrixLwjgl == 2 && !caps.supportsLegacyLWJGL2) continue;
        [available addObject:backendID];
    }

    if (available.count == 0) {
        return [self decisionWithChosen:nil
                                  allow:@[]
                              reasonCode:A2BackendReasonNoCapableBackend
                                  detail:[NSString stringWithFormat:
                                          @"版本 %@ 允许的后端（%@）都不支持 java-%ld / LWJGL%ld",
                                          versionID,
                                          [matrixAllowed componentsJoinedByString:@","],
                                          (long)matrixJava,
                                          (long)matrixLwjgl]
                               javaMajor:matrixJava
                              lwjglMajor:matrixLwjgl];
    }

    // ---- 6. 默认项：矩阵默认能用就用它，否则取允许集的第一个 ----
    NSString *chosen = [A2BackendMatrix defaultBackendIDForVersionID:versionID];
    if (chosen == nil || ![available containsObject:chosen]) {
        chosen = available.firstObject;
    }
    NSString *reason = rowID;
    NSString *detail = [NSString stringWithFormat:@"%@ 段（%@）默认 %@",
                        [A2BackendMatrix versionRangeForVersionID:versionID], rowID, chosen];

    // ---- 7. 用户覆盖：生效或明确拒绝（绝不静默忽略）----
    NSString *override = facts.userOverrideBackendID;
    if (override.length > 0) {
        if ([available containsObject:override]) {
            chosen = override;
            reason = A2BackendReasonUserOverride;
            detail = [NSString stringWithFormat:@"用户指定 %@（可用于 %@）", override, versionID];
        } else {
            reason = A2BackendReasonUserOverrideRejected;
            detail = [NSString stringWithFormat:
                      @"用户指定 %@，但该后端不能跑 %@；仍按 %@ 启动",
                      override, versionID, chosen];
        }
    }

    return [self decisionWithChosen:chosen
                              allow:available
                          reasonCode:reason
                              detail:detail
                           javaMajor:matrixJava
                          lwjglMajor:matrixLwjgl];
}

/// 构造 decision 的唯一出口（保持全部字段一处赋值，避免漏填）。
///
/// ★threadPolicy / entryPolicy 在这里查、不劳调用方传★：它们都是选中后端的固有属性，
/// 让调用方传就等于把「Pojav 要主线程」「Pojav 要 JLI」这两条知识复制到每一个调用点。
/// 8 个调用点里漏一个，前者是一次 SIGABRT，后者更隐蔽 —— VM 换了启动器，崩得晚且日志里看不出来。
+ (A2BackendDecision *)decisionWithChosen:(nullable NSString *)chosen
                                    allow:(NSArray<NSString *> *)allow
                               reasonCode:(NSString *)reasonCode
                                   detail:(NSString *)detail
                                javaMajor:(NSInteger)javaMajor
                               lwjglMajor:(NSInteger)lwjglMajor {
    A2JvmThreadPolicy thread = A2JvmThreadPolicyDedicated;   // 不可启动时无意义，取默认
    A2JvmEntryPolicy entry = A2JvmEntryPolicyAuto;           // 同上
    if (chosen != nil) {
        A2BackendCapabilities *caps = [A2BackendCapabilities registry][chosen];
        // 走到这里 chosen 一定来自 registry（policy 只会从注册表里选），caps 为 nil
        // 说明有人绕过了 policy 直接构造 —— 保持默认值而不是崩，但断言出来。
        NSAssert(caps != nil, @"chosen=%@ 不在 registry 里，无法取线程策略", chosen);
        if (caps != nil) {
            thread = caps.threadPolicy;
            entry  = caps.entryPolicy;
        }
    }
    return [[A2BackendDecision alloc] initWithChosenBackendID:chosen
                                            allowedBackendIDs:allow
                                                   javaMajor:javaMajor
                                                  lwjglMajor:lwjglMajor
                                                 threadPolicy:thread
                                                  entryPolicy:entry
                                                   reasonCode:reasonCode
                                                 reasonDetail:detail];
}


+ (A2BackendFacts *)factsByForcingPojav:(A2BackendFacts *)facts {
    A2BackendFacts *copy = [[A2BackendFacts alloc] init];
    copy.versionID = facts.versionID;
    copy.javaMajor = facts.javaMajor;
    copy.javaInstalled = facts.javaInstalled;
    copy.lwjglMajor = facts.lwjglMajor;
    copy.userOverrideBackendID = A2BackendIDPojav;
    return copy;
}

+ (BOOL)decisionIsPojav:(nullable A2BackendDecision *)decision {
    return [decision.chosenBackendID isEqualToString:A2BackendIDPojav];
}

@end
