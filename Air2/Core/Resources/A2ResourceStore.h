//
//  A2ResourceStore.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  多 Provider 的聚合入口 —— 列表页的唯一数据源。
//
//  职责边界：只做「按 kind 分派」，不缓存条目、不解析模型、不碰文件。
//  缓存交给 UI 的 ViewModel；Store 每次都向 Provider 要最新结果，
//  保证「操作后重扫」语义不被一层缓存悄悄破坏。
//

#import <Foundation/Foundation.h>
#import "A2ResourceProvider.h"
#import "A2ResourceKind.h"
#import "A2ResourceCapabilities.h"

NS_ASSUME_NONNULL_BEGIN

@interface A2ResourceStore : NSObject

/// 后注册的同 kind Provider 覆盖先注册的（便于测试替换）。
- (instancetype)initWithProviders:(NSArray<id<A2ResourceProvider>> *)providers NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// 该 kind 是否已装配。
- (BOOL)hasProviderForKind:(A2ResourceKind)kind;

/// 取 Provider（未装配返回 nil）。
- (nullable id<A2ResourceProvider>)providerForKind:(A2ResourceKind)kind;

/// 能力位（未装配返回 A2ResourceCapabilityNone）。
- (A2ResourceCapabilities)capabilitiesForKind:(A2ResourceKind)kind;

/// 取条目。未装配返回 @[]（空列表，不是错误）；Provider 读失败返回 nil + error。
- (nullable NSArray<A2ResourceItem *> *)itemsForKind:(A2ResourceKind)kind error:(NSError **)error;

/// 已装配的 kind（升序，供工具栏生成类型切换项）。
- (NSArray<NSNumber *> *)availableKinds;

@end

NS_ASSUME_NONNULL_END
