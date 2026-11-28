//
//  A2PluginPageViewController.h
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
//  插件内置 HTML 页面宿主（Step 8）。
//
//  ## 边界
//
//  · 页面源只能是 `air2plugin://<pluginId>/html/...`；该 scheme 只读、只映射到本插件
//    安装目录的 html/ 下（见 A2PluginPageResource）。
//  · 默认禁网：顶层 http/https 导航由 WKNavigationDelegate 拦，子资源由
//    WKContentRuleList 拦，两层都按「manifest 申请 + 用户开关」判定。
//  · 页面顶部常驻「由 <插件名> 提供 · 插件页面」横幅与联网状态，页面本身无法隐藏。
//  · 不注入任何 JS 桥；页面不能 push 原生页面，也不能打开新窗口。
//

#import <UIKit/UIKit.h>

#import "A2BaseViewController.h"

@class A2PluginInstaller;
@class A2PluginManifest;

NS_ASSUME_NONNULL_BEGIN

@interface A2PluginPageViewController : A2BaseViewController

/// manifest 是否带一个可打开的内置页面（type=html 且 entry 是合法的 html/**.html）。
/// 详情页用它决定「打开插件页面」这一行画不画；没有页面时不显示死入口。
+ (BOOL)manifestHasBuiltinPage:(nullable A2PluginManifest *)manifest;

/// @param pluginRootDirectory 已安装版本根目录（`A2PluginInstaller` 提供，View 不自己拼路径）
- (instancetype)initWithPluginId:(NSString *)pluginId
                        manifest:(A2PluginManifest *)manifest
                   rootDirectory:(NSString *)pluginRootDirectory
                       installer:(A2PluginInstaller *)installer NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
