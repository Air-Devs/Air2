//
//  A2BackendFacts.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  ★ADR-026★ 一次启动的**输入事实**。
//
//  ## 它是什么，不是什么
//
//  它是「这次启动前，我们确定知道的事」的一张快照：什么版本、要哪档 Java、
//  那一档装了没有、走哪代 LWJGL、用户有没有手动指定后端。
//
//  它**不读磁盘、不读设置**。所有字段由调用方（coordinator 的预检）填好。
//  这条约束换来的是：`A2BackendPolicy` 可以在 macOS 上被几十行 clang 直接跑完
//  40 例黄金表，不需要模拟器、不需要真机、不需要 JRE。
//
//  ## 为什么字段是可写的
//
//  它是「填表」用的临时值对象，不是跨层传递的契约。真正跨层的是
//  `A2BackendRequest`（不可变）与 `A2BackendDecision`（不可变）。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface A2BackendFacts : NSObject

/// 版本标识，如 `26.2` / `1.21.1` / `1.12.2`。必填。
@property (nonatomic, copy, nullable) NSString *versionID;

/// 目标 Java 大版本（8/17/21/25）。**由版本推导**，不是用户默认值。
/// 0 = 尚未推导（policy 会判为 facts 非法，而不是猜一个）。
@property (nonatomic, assign) NSInteger javaMajor;

/// 包内（或已下载到本机）是否真有这一档 JRE。
/// NO ⇒ 结论直接是 Unsupported，理由 `jre.missing`，**不静默退到别的档**。
@property (nonatomic, assign) BOOL javaInstalled;

/// 该版本需要的 LWJGL 大版本（2 = 1.12.2 及以前，3 = 1.13+）。0 = 未知。
@property (nonatomic, assign) NSInteger lwjglMajor;

/// 用户在设置里手动指定的后端 ID。nil = 跟随矩阵默认。
/// ★覆盖不等于放行★：指到不允许的后端时，policy 会拒绝并把理由写进 decision。
@property (nonatomic, copy, nullable) NSString *userOverrideBackendID;

@end

NS_ASSUME_NONNULL_END
