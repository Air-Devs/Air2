//
//  A2PluginPageBinding.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  v3.2：静态页面的只读数据绑定（**不执行 JS**）。
//
//  支持的绑定只有下面三类，安装期逐条校验；页面里没有表达式、没有函数调用：
//    · `air2.settings.get(<key>)` —— 该插件自己的 settings.section 开关值；
//    · `air2.plugin.version`     —— 插件版本（页面声明里的 version）；
//    · `air2.currentVersion.name`—— 当前选中的游戏版本名。
//
//  `state.*` / `item.*` 仍按文档保留为「合法路径但静态页取不到值」⇒ 显示空串，
//  不把空值伪装成错误。绑定永远只读；写设置只能走按钮动作 `host.setSetting`。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 按 pluginId + key 取插件设置值（宿主注入；UI 里就是 A2PluginSettingsStore）。
typedef id _Nullable (^A2PluginPageSettingsValueProvider)(NSString *pluginId, NSString *key);

@interface A2PluginPageBinding : NSObject

/// 安装期校验：合法返回 YES。非法绑定拒装（不是渲染期静默）。
+ (BOOL)isValidBinding:(NSString *)binding;

/// `air2.settings.get(key)` → key；其余形式返回 nil。
+ (nullable NSString *)settingsKeyForBinding:(NSString *)binding;

/// 解析绑定；不存在 / 权限外的数据返回 nil（调用方按空串渲染）。
+ (nullable id)resolveBinding:(NSString *)binding
                     pluginId:(NSString *)pluginId
                pluginVersion:(NSString *)pluginVersion
           settingsValueProvider:(nullable A2PluginPageSettingsValueProvider)provider
            currentVersionName:(nullable NSString *)currentVersionName;

/// 展示文本：nil → 空串；布尔 → 开/关；其它标量按 description。
+ (NSString *)displayStringForValue:(nullable id)value;

@end

NS_ASSUME_NONNULL_END
