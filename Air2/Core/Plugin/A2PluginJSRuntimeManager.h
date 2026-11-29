//
//  A2PluginJSRuntimeManager.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  This program is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
//  This program is distributed in the hope that it will be useful,
//  but WITHOUT ANY WARRANTY; without even the implied warranty of
//  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
//  GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License
//  along with this program. If not, see <https://www.gnu.org/licenses/gpl-3.0.txt>.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  ★P3a：Phase B 的 JS 运行时管理器（纯调度，不碰注册表/磁盘布局）★
//
//  Phase A 只读 registry / 建贡献点表，不执行任何插件代码（PLUGIN-SYSTEM 5.1）。
//  首帧后本类按 Phase A 的启用集建每个插件的 JSCore 实例，并投递 onLoad/onBoot。
//  「启用集从哪来」由 `A2PluginJSRuntimePluginSource` 注入：
//    · App 里是 `A2PluginJSRuntimeHost`（读 registry + 安装器 + 权限库）；
//    · 单测里是临时目录 + 假描述符，不拖进整条安装链。
//

#import <Foundation/Foundation.h>

#import "A2PluginJSRuntime.h"

NS_ASSUME_NONNULL_BEGIN

/// 一个待启动的 JS 插件。`manifest` / `rootDirectory` / `grantedPermissions`
/// 必须来自**同一份已安装版本**；本类不再做 manifest 校验。
@interface A2PluginJSRuntimeDescriptor : NSObject

@property (nonatomic, copy, readonly) NSString *pluginId;
@property (nonatomic, copy, readonly) NSString *pluginVersion;
@property (nonatomic, copy, readonly) NSString *rootDirectory;
@property (nonatomic, strong, readonly) A2PluginManifest *manifest;
@property (nonatomic, copy, readonly) NSSet<NSString *> *grantedPermissions;

- (instancetype)initWithPluginId:(NSString *)pluginId
                   pluginVersion:(NSString *)pluginVersion
                   rootDirectory:(NSString *)rootDirectory
                        manifest:(A2PluginManifest *)manifest
              grantedPermissions:(NSSet<NSString *> *)grantedPermissions;

@end

/// Phase A → Phase B 的只读输入。
@protocol A2PluginJSRuntimePluginSource <NSObject>

/// 已启用且 `type: js` 的插件。顺序不重要（每个插件独立队列，互不阻塞）。
- (NSArray<A2PluginJSRuntimeDescriptor *> *)descriptorsForEnabledJSPlugins;

@end

@interface A2PluginJSRuntimeManager : NSObject

- (instancetype)initWithSource:(id<A2PluginJSRuntimePluginSource>)source
                      hostInfo:(NSDictionary<NSString *, id> *)hostInfo
                  dataProvider:(nullable id<A2PluginJSRuntimeDataProvider>)dataProvider
                       logSink:(nullable A2PluginJSLogSink)logSink;

/// 是否已进入 Phase B（首帧后）。重复调用 `startAfterFirstFrame` 是幂等的。
@property (nonatomic, assign, readonly, getter=hasStarted) BOOL started;

/// 新建实例时统一装配的 UI / 启动链出口（可为 nil）。
/// 必须在 `startAfterFirstFrame` 之前设置。
@property (nonatomic, copy, nullable) A2PluginJSToastSink toastSink;
@property (nonatomic, copy, nullable) A2PluginJSLaunchStateSink launchStateSink;
@property (nonatomic, copy, nullable) A2PluginJSSettingsValueProvider settingsValueProvider;
/// P4：游戏目录 / 实例目录 / 导出出口；在 `startAfterFirstFrame` 之前设置。
@property (nonatomic, copy, nullable) NSString *gameDirectory;
@property (nonatomic, copy, nullable) NSString *(^instanceDirectoryResolver)(NSString *instanceId);
@property (nonatomic, copy, nullable) A2PluginJSExportSink exportSink;
@property (nonatomic, copy, nullable) A2PluginJSNetworkRequester networkRequester;
@property (nonatomic, copy, nullable) A2PluginJSDownloadScheduler downloadScheduler;

/// 首帧之后调用一次：建上下文、按权限注入 air2.*、投递 onLoad/onBoot。
/// **不阻塞主线程**：真正的载入在每个插件自己的串行队列上执行。
- (void)startAfterFirstFrame;

/// 异步卸载全部实例（投递到各自队列；不等待，避免某个卡死的插件把宿主拖住）。
- (void)stopAll;

/// 当前实例快照（诊断 / 单测）。
- (NSArray<A2PluginJSRuntime *> *)runtimes;

/// 按 id 取实例；没有则 nil。
- (nullable A2PluginJSRuntime *)runtimeForPluginId:(NSString *)pluginId;

/// P4：实例守卫的统一实例字典（`id/name/versionId/loader/isCurrent`）。
/// 版本列表、主页启动、版本设置共用这一处，避免字段名或 isCurrent 口径漂移。
+ (NSDictionary<NSString *, id> *)instanceGuardInfoWithId:(NSString *)instanceId
                                                     name:(NSString *)name
                                                versionId:(NSString *)versionId
                                                   loader:(NSString *)loader
                                                isCurrent:(BOOL)isCurrent;

/// P4：在「打开 / 编辑实例」前依次询问所有启用的 `instance.guard` 插件。
/// **允许为默认**：没有权限 / 未定义回调 / 超时 / 回调异常都按 allow（并记诊断）。
/// 只能得到 allow/deny + message，不能修改 instance/changes。
/// 调用方可在主线程调用；内部为每个插件队列等待并泵主 RunLoop（单次上限 60s + 2s 余量）。
- (BOOL)evaluateInstanceGuardEvent:(NSString *)event
                          instance:(NSDictionary<NSString *, id> *)instance
                           changes:(nullable NSDictionary<NSString *, id> *)changes
                             allow:(BOOL *)allow
                           message:(NSString *_Nullable *_Nullable)message;

@end

NS_ASSUME_NONNULL_END
