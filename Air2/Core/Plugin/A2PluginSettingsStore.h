//
//  A2PluginSettingsStore.h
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
//  `settings.section` 的宿主侧持久化（P3b 贡献点补齐）。
//
//  插件只能**声明**设置项（slot / component / id / label），实际开关值属于用户，
//  由宿主写在自己的 `plugin-settings.json` 里，不写进插件包目录。这样：
//    · 插件更新 / 卸载重装不会把用户选择带进新包；
//    · 插件自己的文件 API 永远碰不到这份值；
//    · 禁用插件时设置分区随贡献点注册表一起消失，重新启用后值仍在。
//
//  当前只存布尔开关（`switch.toggle` 是 P2 slot 里唯一可编辑的叶子）。将来加
//  枚举 / 文本时在同一张表里扩值类型，主键仍是 `(pluginId, settingId)`。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString *const A2PluginSettingsErrorDomain;

typedef NS_ENUM(NSInteger, A2PluginSettingsError) {
    /// 设置文件存在但读不出来（权限 / IO）。
    A2PluginSettingsErrorRead = 1,
    /// 内容不是合法设置文件（解析失败 / 结构不符 / 超大小）。
    A2PluginSettingsErrorFormat,
    /// 写盘失败（建目录 / 写临时文件 / 原子替换）。
    A2PluginSettingsErrorWrite,
    /// pluginId / key 不合法，或单个插件的键数超过上限。
    A2PluginSettingsErrorInvalidKey,
};

/// 单个插件最多保存 64 个设置键。
FOUNDATION_EXPORT const NSUInteger A2PluginSettingsMaxKeysPerPlugin;

/// `settings.section` 的开关值（按 `(pluginId, key)`）。
@interface A2PluginSettingsStore : NSObject

/// @param pluginsDirectory 与 `A2PluginRegistry` 相同的 `.../Air2/Plugins`；
///        传 nil 使用容器的默认目录。单测传临时目录。
- (instancetype)initWithPluginsDirectory:(nullable NSString *)pluginsDirectory
    NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

/// `.../Plugins/plugin-settings.json`。
@property (nonatomic, copy, readonly) NSString *settingsPath;

/// 读表。文件不存在视为空表（返回 YES，不建文件）；内容损坏返回 NO 且不覆写。
- (BOOL)loadWithError:(NSError **)error;

/// 读一个开关；未保存过返回 `defaultValue`。读失败按默认值处理（不把错误当 YES）。
- (BOOL)boolForPluginId:(NSString *)pluginId
                    key:(NSString *)key
           defaultValue:(BOOL)defaultValue;

/// 读一个设置值（当前只有 NSNumber 布尔）；不存在返回 nil。
- (nullable id)valueForPluginId:(NSString *)pluginId key:(NSString *)key;

/// 写一个开关并原子落盘；失败时内存回滚。
- (BOOL)applyBoolValue:(BOOL)value
    forPluginId:(NSString *)pluginId
            key:(NSString *)key
          error:(NSError **)error;

/// 删除一个插件的全部值（卸载时调用）。不存在是幂等的。
- (BOOL)removeValuesForPluginId:(NSString *)pluginId error:(NSError **)error;

/// 只保留给定插件 id 的值（Phase A 清理已卸载插件的残留）。
- (BOOL)pruneToPluginIds:(NSSet<NSString *> *)pluginIds error:(NSError **)error;

/// 一个插件的只读值快照（诊断 / 单测）。
- (NSDictionary<NSString *, NSNumber *> *)valuesForPluginId:(NSString *)pluginId;

@end

NS_ASSUME_NONNULL_END
