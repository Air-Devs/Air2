//
//  A2PluginJSRuntimeHost.h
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
//  ★P3a：JS 运行时与宿主其余部分的唯一接线点★
//
//  这里把三样东西接起来：
//    · `A2PluginContributionHost` 的 registry / installer / permission store；
//    · `A2VersionManager` 的只读版本/实例元数据；
//    · `A2Log` 的统一日志出口。
//  首帧之后由 `A2SceneDelegate` 调一次；Phase A 绝不执行插件代码。
//

#import <Foundation/Foundation.h>

#import "A2PluginJSRuntimeManager.h"

@class A2PluginMergedLaunch;
@class A2Version;
@class UIViewController;

NS_ASSUME_NONNULL_BEGIN

@interface A2PluginJSRuntimeHost : NSObject

/// 已装配的管理器（首次访问时建；真正启动仍要等 `startAfterFirstFrame`）。
+ (A2PluginJSRuntimeManager *)sharedManager;

/// P4：实例守卫的统一 UI 入口。用 `A2Version` 构造与版本列表相同的
/// `{id,name,versionId,loader,isCurrent}`，依次询问所有启用插件；
/// `allow=NO` 时在主线程弹「实例守卫拒绝」并返回 NO。
/// **必须在真正执行打开/编辑之前调用**（启动游戏、保存版本配置）。
+ (BOOL)evaluateInstanceGuardEvent:(NSString *)event
                           version:(A2Version *)version
                           changes:(nullable NSDictionary<NSString *, id> *)changes
                              from:(nullable UIViewController *)presenter;

/// 当前全部插件暂存的启动参数快照（pluginId → state；只读副本）。
+ (NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)launchStateSnapshot;

/// 单个插件的暂存快照；没有返回 nil。
+ (nullable NSDictionary<NSString *, id> *)launchStateForPluginId:(NSString *)pluginId;

/// 只合并「已启用且仍有权限」的插件；host 集合为空（详情预览 / 诊断用）。
/// 启动链要带 host 已占用参数时用 `A2PluginLaunchStateStore` 的同名方法。
+ (A2PluginMergedLaunch *)mergedLaunchStateForEnabledPlugins;

/// 清掉一个插件的暂存参数（禁用 / 卸载时由 UI 调；幂等）。
+ (void)clearLaunchStateForPluginId:(NSString *)pluginId;

/// 首帧之后调一次。内部切到后台队列读取注册表/已装目录，
/// 不把 Phase B 的磁盘校验压在首帧上。
+ (void)startAfterFirstFrame;

/// 卸载全部 JS 实例（诊断 / 测试用；正常退出进程不需要）。
+ (void)stopAll;

@end

NS_ASSUME_NONNULL_END
