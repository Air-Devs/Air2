//
//  A2BackendMatrix.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  ★ADR-026 决策 6★ 版本段 → (Java 档, LWJGL 代, 默认后端, 允许后端) 的**纯数据表**。
//
//  ## 为什么是 const 表，不是一串 if
//
//  最容易腐化的写法是 `if (minor < 17) usePojav(); else if (minor <= 20) ...`。
//  它把「产品事实」（哪一段对应哪档 Java、哪些后端能跑）埋进控制流里，
//  既无法被表格化测试逐段核对，也没法在新增一个后端时保持不动。
//  这里把它写成一张 6 行的 C 表，`policy` 只做「查表 → 求交 → 覆盖」三件事。
//
//  ## 这张表改动的唯一门槛
//
//  改表 = 改产品事实。每次改动必须同时更新 `tests/Backend/backend_policy_tests.m`
//  的黄金表，否则测试会红 —— 这是故意设计的：一份被测试锁住的事实表，
//  改动成本高一点是好事。
//
//  ## 未命中的版本怎么办
//
//  返回 nil / 0 / @[]，由 policy 判为 `matrix.unknown-version` 并且**不可启动**。
//  不猜、不就近取段：把 1.22 猜成 1.21 会在某天变成「用户升级到新版本后启动器直接崩」。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface A2BackendMatrix : NSObject

/// 全部行 ID（★稳定顺序：新 → 旧★）。测试用它逐行核对，UI 也可能用来展示。
+ (NSArray<NSString *> *)allRowIDs;

/// 命中段的 rowID；版本号无法解析或落在表外 ⇒ nil。
+ (nullable NSString *)rowIDForVersionID:(nullable NSString *)versionID;

/// 该版本应使用的 Java 大版本；未命中 ⇒ 0。
+ (NSInteger)javaMajorForVersionID:(nullable NSString *)versionID;

/// 该版本需要的 LWJGL 大版本；未命中 ⇒ 0。
+ (NSInteger)lwjglMajorForVersionID:(nullable NSString *)versionID;

/// 矩阵给出的默认后端；未命中或该段明确不支持 ⇒ nil。
/// ★「默认」与「允许」是两件事★：高版本允许 pojav，但默认仍是 self。
+ (nullable NSString *)defaultBackendIDForVersionID:(nullable NSString *)versionID;

/// 该段允许的后端（★有序★，与行内声明一致）；未命中 ⇒ @[]。
+ (NSArray<NSString *> *)allowedBackendIDsForVersionID:(nullable NSString *)versionID;

/// 人读的版本段描述（如 `1.17–1.20.x`）；未命中 ⇒ @""。
+ (NSString *)versionRangeForVersionID:(nullable NSString *)versionID;

@end

NS_ASSUME_NONNULL_END
