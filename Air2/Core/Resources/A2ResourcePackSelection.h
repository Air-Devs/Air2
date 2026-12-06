//
//  A2ResourcePackSelection.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  options.txt 里 `resourcePacks` 列表的读写 —— 资源包「启用」与「优先级」的唯一真相。
//
//  ★为什么资源包不能像模组那样改后缀★
//    模组靠 `xxx.jar.disabled` 这种后缀被加载器跳过；资源包没有这种约定，
//    游戏只认 options.txt 里的 `resourcePacks:["vanilla","file/A.zip"]`
//    （`file/` 前缀 = resourcepacks 目录里的本地包，数组顺序 = 低→高优先级）。
//    所以这一块的「启用」本质是「改一行配置」，必须集中实现、集中测试。
//
//  ★锚点条目★
//    列表里除 `file/` 之外还有内置条目（vanilla、fabric、programmer_art …）。
//    本类只动 `file/` 条目，内置条目的数量与位置原样保留 ——
//    否则删掉 `vanilla` 会让游戏把内置资源整个排除，是用户无法自愈的坏状态。
//
//  ★顺序语义★
//    options.txt 数组下标越大 = 优先级越高（后应用、覆盖前面的）。
//    而界面里「选中列表」是从上到下 = 高→低。本类对外一律用**界面顺序**
//    （`enabledPackNamesByPriority` 第 0 个 = 最上面 = 最高优先级），
//    写回时再翻转，避免调用方各自记一套方向。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 本地资源包在选项列表里的前缀（游戏约定，不可改）。
extern NSString *const A2ResourcePackEntryPrefix;

@interface A2ResourcePackSelection : NSObject

/// 读取 options.txt（文件不存在按空列表处理，不算错误）。
+ (nullable instancetype)selectionAtOptionsPath:(NSString *)path error:(NSError **)error;

- (instancetype)init NS_UNAVAILABLE;

/// 原始条目（低→高优先级，含内置锚点）。
@property (nonatomic, copy, readonly) NSArray<NSString *> *entries;

/// 某个本地包是否已启用。
- (BOOL)isEnabledPackNamed:(NSString *)fileName;

/// 启用 / 禁用。启用时追加到末尾（= 最高优先级），禁用时移除。
/// 返回是否有实际改动（重复启用/重复禁用返回 NO，不产生写盘）。
- (BOOL)applyPackNamed:(NSString *)fileName enabled:(BOOL)enabled;

/// 调整已启用包的优先级。`index` 是**界面顺序**下标（0 = 最上 = 最高优先级）。
/// 未启用的包无法排序（返回 NO）—— 优先级对没启用的包没有意义。
- (BOOL)movePackNamed:(NSString *)fileName toDisplayIndex:(NSInteger)index;

/// 已启用的本地包，按界面顺序（高→低）。
- (NSArray<NSString *> *)enabledPackNamesByPriority;

/// 写回 options.txt（同目录临时文件 + 原子替换）。
- (BOOL)save:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
