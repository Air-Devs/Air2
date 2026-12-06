//
//  A2WorldResourceProvider.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  saves 目录的 Provider —— 包装 A2WorldScanner。
//
//  能力：Delete | Duplicate | Preview（图标）。
//  · 没有 Toggle：世界没有「启用/禁用」的概念（不能靠改名让游戏不理它）。
//  · 没有 Rename：改名要改 level.dat 的 LevelName（NBT 写回），本期不做，
//    详见 A2World.h 头部说明 —— 宁可没有入口，也不给一个改了不生效的按钮。
//  · Duplicate = 整目录复制（备份存档最常用的操作，且完全可逆、零风险）。
//

#import <Foundation/Foundation.h>
#import "A2ResourceProvider.h"

NS_ASSUME_NONNULL_BEGIN

@interface A2WorldResourceProvider : NSObject <A2ResourceProvider>

/// directory 是该版本实际的 saves 目录。
- (instancetype)initWithSavesDirectory:(NSString *)directory NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
