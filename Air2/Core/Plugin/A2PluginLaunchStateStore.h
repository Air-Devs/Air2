//
//  A2PluginLaunchStateStore.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  P3c-1：`launchStateSink` 的宿主侧快照 + 启动时的资格过滤。
//
//  · 写入：`A2PluginJSRuntimeHost` 在每次 launchStateSink 回调时按 pluginId 覆盖一条；
//  · 读取：插件详情只读预览、`A2LaunchSession`（仅在 `A2PluginLaunchArgsEnabled` 开启时）；
//  · 资格：注册表里必须仍存在且启用，且该类别仍有对应授权（禁用/卸载/撤权立即排除）。
//

#import <Foundation/Foundation.h>

#import "A2PluginLaunchMerge.h"

@class A2PluginRegistry;
@class A2PluginInstaller;

NS_ASSUME_NONNULL_BEGIN

@interface A2PluginLaunchStateStore : NSObject

/// 进程内唯一快照（runtime 写、UI / 启动链读）。
+ (instancetype)sharedStore;

/// 按 pluginId 覆盖一条快照；`pluginId` 为空或 state 不是字典时忽略。
- (void)setState:(NSDictionary<NSString *, id> *)state forPluginId:(NSString *)pluginId;

/// 摘掉一个插件的快照（禁用 / 卸载时清）。
- (void)removeStateForPluginId:(NSString *)pluginId;

- (void)removeAllStates;

/// 某个插件的原始快照（只读副本）。
- (nullable NSDictionary<NSString *, id> *)stateForPluginId:(NSString *)pluginId;

/// 全部快照（pluginId → state），按 pluginId 字典序返回副本。
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSDictionary<NSString *, id> *> *statesByPluginId;

/// 只取「注册表存在 + 已启用 + 该类别仍有授权」的插件，再走纯合并器。
/// 被排除的插件会以 `E_PLUGIN_*` / `E_PERMISSION_REVOKED` 进 `rejections`。
///
/// @param registry 插件注册表（必须已 load；调用方负责实例与磁盘一致）
- (A2PluginMergedLaunch *)mergedLaunchWithRegistry:(A2PluginRegistry *)registry
                                 hostPropertyNames:(NSSet<NSString *> *)hostPropertyNames
                                  hostJVMArguments:(NSArray<NSString *> *)hostJVMArguments
                                 hostGameArguments:(NSArray<NSString *> *)hostGameArguments;

/// P3c-3：带 installer（解析 plugin: 文件）与 gameDir（校验 game: 文件）。
- (A2PluginMergedLaunch *)mergedLaunchWithRegistry:(A2PluginRegistry *)registry
                                          installer:(nullable A2PluginInstaller *)installer
                                            gameDir:(nullable NSString *)gameDir
                                  hostPropertyNames:(NSSet<NSString *> *)hostPropertyNames
                                   hostJVMArguments:(NSArray<NSString *> *)hostJVMArguments
                                  hostGameArguments:(NSArray<NSString *> *)hostGameArguments
                                hostClassPathEntries:(NSArray<NSString *> *)hostClassPathEntries;

@end

NS_ASSUME_NONNULL_END
