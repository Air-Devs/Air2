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
//  资源包的「启用 / 排序」不靠改文件名，而是改 options.txt 的 `resourcePacks` 列表
//  （见 A2ResourcePackSelection）。因此本 Provider 需要两个目录：
//    · resourcepacks 目录 —— 列出有哪些包
//    · 游戏目录        —— 找 options.txt（隔离后两者可能不在同一处）
//
//  ★写入门控★
//    游戏运行时会周期性回写 options.txt，此时改列表会被覆盖成「没改」。
//    所以 `optionsWritable` 由装配层（UI，知道游戏是否在跑）传入；
//    不可写时 capabilities 里没有 Toggle/Reorder —— UI 自然不显示开关，
//    而不是显示一个点了必然失败的开关。
//

#import <Foundation/Foundation.h>
#import "A2ResourceProvider.h"

NS_ASSUME_NONNULL_BEGIN

@interface A2ResourcePackResourceProvider : NSObject <A2ResourceProvider>

/// directory = 该版本实际的 resourcepacks 目录；gameDirectory = 该版本的游戏目录
/// （options.txt 所在处，可为 nil 表示「只读」）。
- (instancetype)initWithResourcePacksDirectory:(NSString *)directory
                                 gameDirectory:(nullable NSString *)gameDirectory
                               optionsWritable:(BOOL)optionsWritable NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
