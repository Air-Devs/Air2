//
//  A2ModResourceProvider.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  mods 目录的 Provider —— 包装既有 A2ModScanner，不复制其解析逻辑。
//
//  只做映射（A2LocalMod → A2ResourceItem）与转发（toggle 走 applyMod:，
//  delete 走 A2GameFiles）。解析仍是 A2ModScanner 的唯一起点。
//

#import <Foundation/Foundation.h>
#import "A2ResourceProvider.h"

NS_ASSUME_NONNULL_BEGIN

@interface A2ModResourceProvider : NSObject <A2ResourceProvider>

/// directory 是该版本实际的 mods 目录（隔离后可能位于版本目录下）。
- (instancetype)initWithModsDirectory:(NSString *)directory NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
