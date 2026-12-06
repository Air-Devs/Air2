//
//  A2OptionsFile.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Minecraft options.txt 的 key:value 读写 —— 只做解析与原子写回。
//
//  为什么单独成件：资源包启用/排序（options.txt 的 resourcePacks 列表）与
//  启动前写 pauseOnLostFocus 是同一份文件的两处使用者。解析逻辑放 Core 一处，
//  Player 与资源 Provider 共用，避免两边各写一套"按冒号切"的脆弱实现。
//
//  兼容策略：保留未知键与原始顺序（按首次出现排序），不认识的行原样丢弃但不影响写回；
//  值一律当字符串保存，列表用 [a,b] 形式按需解析。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface A2OptionsFile : NSObject

/// 原始路径（写回时用）。
@property (nonatomic, copy, readonly) NSString *path;

/// 读文件。文件不存在返回空配置（首次启动前是正常状态），不算错误；
/// 读失败返回 nil 并填 error。
+ (nullable instancetype)optionsAtPath:(NSString *)path error:(NSError **)error;

- (instancetype)init NS_UNAVAILABLE;

/// 字符串值（不存在返回 nil）。
- (nullable NSString *)stringForKey:(NSString *)key;

/// 设值；value 为 nil 表示删除该键。
- (void)setString:(nullable NSString *)value forKey:(NSString *)key;

/// 列表值（解析 `["a","b"]`；无方括号时按单元素/空处理）。
- (NSArray<NSString *> *)stringListForKey:(NSString *)key;

/// 设列表值（写成 `["a","b"]`）。
- (void)setStringList:(NSArray<NSString *> *)values forKey:(NSString *)key;

/// 写回原路径。
- (BOOL)write:(NSError **)error;

/// 写到指定路径（测试用；同目录临时文件 + 原子替换）。
- (BOOL)writeToPath:(NSString *)path error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
