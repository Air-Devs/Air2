//
//  A2ResourcePackResourceProvider.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  resourcepacks 目录的 Provider —— 包装既有 A2ResourceScanner。
//
//  P1 只开 Delete|Preview：资源包的「启用/排序」靠 options.txt 的 resourcePacks 列表
//  （不是改名），那部分在 P3 单独实现并在此追加 Toggle|Reorder 能力位。
//  这也是能力矩阵存在的意义：UI 不会因为「资源包还没实现开关」而显示一个坏开关。
//

#import <Foundation/Foundation.h>
#import "A2ResourceProvider.h"

NS_ASSUME_NONNULL_BEGIN

@interface A2ResourcePackResourceProvider : NSObject <A2ResourceProvider>

/// directory 是该版本实际的 resourcepacks 目录。
- (instancetype)initWithResourcePacksDirectory:(NSString *)directory NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
