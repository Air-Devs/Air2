//
//  A2PluginNetworkPolicy.h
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
//  插件内置页面（Step 8）的联网策略：**每个插件独立、默认关闭**。
//
//  ## 两个条件同时成立才放行
//
//    1. manifest 明确申请了 `network.http` 或 `ui.web`（作者声明意图）；
//    2. 用户在插件详情里把「允许联网」打开（页面级同意）。
//
//  Step 8 的页面联网不注入插件 JS / native 能力；联网的实际同意就是第 2 条，
//  安装期权限目录里的 `network.http` / `ui.web` 是作者声明门。缺任何一个都按禁网处理。
//  默认值写在注册表条目的 `networkAllowed` 字段里，旧 registry 没有这个字段 ⇒ 读成 NO。
//
//  ## 为什么放在 registry 而不是 NSUserDefaults
//
//  卸载 / 重装 / 回退时联网同意应当跟着插件条目一起消失或沿用；注册表已经是
//  插件状态的唯一事实来源，另建一份旁路状态只会留下「插件没了开关还在」的脏数据。
//

#import <Foundation/Foundation.h>

@class A2PluginManifest;
@class A2PluginRegistry;

NS_ASSUME_NONNULL_BEGIN

/// 某个插件的联网开关变化时发出（主线程）。页面宿主据此立即重装拦截规则。
extern NSString *const A2PluginNetworkPolicyDidChangeNotification;

/// 通知 userInfo：变化的插件 id。
extern NSString *const A2PluginNetworkPolicyPluginIdKey;

@interface A2PluginNetworkPolicy : NSObject

/// @param registry 插件注册表（由装配处注入；单测可传临时目录的实例）。
- (instancetype)initWithRegistry:(A2PluginRegistry *)registry NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, strong, readonly) A2PluginRegistry *registry;

/// manifest 是否声明了联网能力（`network.http` / `ui.web`）。
/// 没有声明的插件，详情页不显示开关，页面宿主也永远不放行。
+ (BOOL)manifestRequestsNetwork:(A2PluginManifest *)manifest;

/// 当前是否允许该插件的页面联网（只看注册表里的用户开关）。
/// 读注册表失败 / 插件不存在 ⇒ NO。只读，不改状态。
- (BOOL)isNetworkAllowedForPluginId:(NSString *)pluginId;

/// 页面宿主用的完整判定：manifest 已申请 + 用户开关已打开。两步缺一不可。
- (BOOL)isNetworkAllowedForPluginId:(NSString *)pluginId
                           manifest:(A2PluginManifest *)manifest;

/// 写开关。`allowed=YES` 但 manifest 没申请联网能力 ⇒ 失败且不写盘。
/// 成功写盘后发 `A2PluginNetworkPolicyDidChangeNotification`。
- (BOOL)updateNetworkAllowed:(BOOL)allowed
                 forPluginId:(NSString *)pluginId
                    manifest:(A2PluginManifest *)manifest
                       error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
