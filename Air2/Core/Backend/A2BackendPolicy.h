//
//  A2BackendPolicy.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  ★ADR-026 决策 1 / 原则 1★ 后端选择的**纯函数策略**。
//
//  ## 三条硬约束（少一条这个类就失去存在意义）
//
//  1. **无 IO**：不读 NSUserDefaults、不碰文件、不查 JRE 目录。所有事实由
//     `A2BackendFacts` 传入。
//  2. **无 UI**：不 import UIKit，不弹窗、不提示。
//  3. **无副作用**：同样输入永远同样输出；不在内部缓存、不在内部打日志。
//
//  只有同时满足这三条，40 例黄金表才能在 macOS 上用 clang 跑完（`tests/Backend`），
//  而这是整个改造里唯一能在没有真机的情况下锁住「1.12.2 只能 pojav」的手段。
//
//  ## 它做三件事，仅三件
//
//  查表（`A2BackendMatrix`）→ 与能力求交（`A2BackendCapabilities`）→ 应用用户覆盖。
//  不写 `if (minor < 17)`，不猜版本，不在失败时"就近退一档"。
//

#import <Foundation/Foundation.h>
#import "A2BackendFacts.h"
// `A2JvmThreadPolicy` 的来源。★不能只靠传递引入★：这个头被 policy/decision 的
// 使用者直接 include（含 tests/Backend 的独立编译），少一个 import 就在那边炸。
#import "A2BackendRequest.h"

NS_ASSUME_NONNULL_BEGIN

@class A2BackendCapabilities;

/// `reasonCode` 的合法取值（★判据行的内容★，日志与 UI 都只认这些）。
///
/// 矩阵命中时 reasonCode 直接用 rowID（形如 `matrix.1.7-1.12`），
/// 这样「为什么选了 pojav」在日志里能一眼看出是哪一段版本事实决定的。
FOUNDATION_EXPORT NSString *const A2BackendReasonUserOverride;          // 用户覆盖生效
FOUNDATION_EXPORT NSString *const A2BackendReasonUserOverrideRejected;  // 用户覆盖被拒（不在允许集）
FOUNDATION_EXPORT NSString *const A2BackendReasonJreMissing;            // 该档 JRE 未安装
FOUNDATION_EXPORT NSString *const A2BackendReasonUnknownVersion;        // 版本落表外/无法解析
FOUNDATION_EXPORT NSString *const A2BackendReasonUnsupported;           // 该段明确不支持
FOUNDATION_EXPORT NSString *const A2BackendReasonNoCapableBackend;      // 允许集与能力求交为空
FOUNDATION_EXPORT NSString *const A2BackendReasonFactsInvalid;          // 事实缺失或自相矛盾

/// 一次选择的结果。不可变。
@interface A2BackendDecision : NSObject

/// 选中的后端；nil = 不可启动（UI 应显示「该版本暂不支持」而不是静默失败）。
@property (nonatomic, copy, readonly, nullable) NSString *chosenBackendID;

/// 本次**实际可用**的后端（有序）。`chosenBackendID` 必在其中；不可启动时为 @[]。
/// ★语义是「求交后」而不是「矩阵允许」★：矩阵允许 pojav 但包内没有 java-8 时，
/// 这里不会出现 pojav —— 避免 UI 让用户选一个必然失败的组合。
@property (nonatomic, copy, readonly) NSArray<NSString *> *allowedBackendIDs;

/// 见上方常量；矩阵命中时为 rowID。
@property (nonatomic, copy, readonly) NSString *reasonCode;

/// 人读理由（中文，可直接进日志/失败页）。
@property (nonatomic, copy, readonly) NSString *reasonDetail;

/// 由矩阵推出的 Java 大版本（0 = 未命中）。调用方拿它去取 JRE，**不要自己再算一遍**。
@property (nonatomic, assign, readonly) NSInteger javaMajor;

/// 由矩阵推出的 LWJGL 大版本（0 = 未命中）。
@property (nonatomic, assign, readonly) NSInteger lwjglMajor;

/// 选中的后端要求的 JVM 线程策略（★由 capabilities 决定，不由调用方决定★）。
/// 不可启动（`chosenBackendID == nil`）时无意义，取 `Dedicated` 作占位。
///
/// 让 decision 携带它，是为了让「选后端」与「怎么起 VM」之间不再需要第二次判断：
/// 接线方拿到的如果只有 backendID，就必须自己再查一次「Pojav 要不要主线程」——
/// 那一刻就出现了第二个决定点，而它错了的表现是 SIGABRT + Cocoa 调用栈。
@property (nonatomic, assign, readonly) A2JvmThreadPolicy threadPolicy;

/// 选中的后端要求的 **JVM 入口**策略（同样由 capabilities 决定）。
/// 不可启动时取 `Auto` 作占位。
///
/// 与 threadPolicy 同一理由：接线方如果只拿到 backendID，就得自己再判断一次
/// 「Pojav 要用 JLI 吗」，而判断错的表现是「VM 换了启动器、游戏在很晚才崩」——
/// 比线程策略错更难归因，因为日志里两边都只写 a2_launch。
@property (nonatomic, assign, readonly) A2JvmEntryPolicy entryPolicy;

/// `chosenBackendID != nil` 的语义糖。
@property (nonatomic, assign, readonly, getter=isLaunchable) BOOL launchable;

- (instancetype)initWithChosenBackendID:(nullable NSString *)chosenBackendID
                       allowedBackendIDs:(NSArray<NSString *> *)allowedBackendIDs
                              javaMajor:(NSInteger)javaMajor
                             lwjglMajor:(NSInteger)lwjglMajor
                            threadPolicy:(A2JvmThreadPolicy)threadPolicy
                             entryPolicy:(A2JvmEntryPolicy)entryPolicy
                             reasonCode:(NSString *)reasonCode
                           reasonDetail:(NSString *)reasonDetail NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

/// 写进日志的判据行（`[BACKEND] chosen=… reason=… java=… lwjgl=… thread=…`）。
/// thread 一并打出来：线程策略错了的现场，事后只能从这一行看出「当时是怎么决定的」。
- (NSString *)criterionLine;

@end

@interface A2BackendPolicy : NSObject

/// 纯函数：同样输入永远同样输出。
/// @param capabilities 后端 ID → 能力表。生产传 `[A2BackendCapabilities registry]`；
///        单测可传子集（缺项即「未注册」，该后端不会被选中）。
+ (A2BackendDecision *)decideWithFacts:(A2BackendFacts *)facts
                          capabilities:(NSDictionary<NSString *, A2BackendCapabilities *> *)capabilities;

/// 便利入口：capabilities 取 `[A2BackendCapabilities registry]`。
+ (A2BackendDecision *)decideWithFacts:(A2BackendFacts *)facts;

/// 这次决策选中的是不是 pojav？
///
/// ★为什么需要它★：`A2BackendIDPojav` 这个常量按 R4 只许出现在策略层与适配层；
/// `A2LaunchSession` 是启动编排层，直接比字符串会触边界检查。
/// 把「比较」收在策略层，调用方只问一个是非题 —— 常量仍然只有一处真相。
+ (BOOL)decisionIsPojav:(nullable A2BackendDecision *)decision;

/// 把 facts 复制一份并把 `userOverrideBackendID` 设成 pojav。
///
/// ★为什么需要它★：矩阵对 26.x / 1.17–1.21 / 1.7–1.12.2 的默认后端都是 **self**
/// （pojav 只是「允许」）。所以「用户打开 pojav 开关」这件事如果不写进 override，
/// 决策永远是 self —— 分流点永远不会触发，而日志上看不出哪里错了。
/// 语义边界：override 仍受矩阵约束（该段不允许 pojav 时会被拒并记 reason）。
+ (A2BackendFacts *)factsByForcingPojav:(A2BackendFacts *)facts;

@end

NS_ASSUME_NONNULL_END
