//
//  A2WorldScanner.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  saves 目录扫描 —— 目录内容与 A2World 之间的唯一桥梁。
//
//  · 只认「子目录」：saves 目录下的散文件不是世界，跳过；
//  · 缺 level.dat 的子目录仍然列出（valid=NO）：那是用户能看到的残骸，
//    藏起来只会让人以为启动器吃掉了存档；
//  · level.dat 解析失败同样列出并标 NO，不让一个坏存档炸掉整页；
//  · 排序：最后游玩时间倒序（最近玩的在最上面），没有时间的排后面按名字。
//
//  同步执行，大目录请放后台线程调（与 A2ModScanner / A2ResourceScanner 一致）。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class A2World;

@interface A2WorldScanner : NSObject

/// saves 目录（不存在时扫出空列表，不算错误）。
- (instancetype)initWithSavesDirectory:(NSString *)directory NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

- (nullable NSArray<A2World *> *)scanWorlds:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
