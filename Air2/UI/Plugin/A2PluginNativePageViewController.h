//
//  A2PluginNativePageViewController.h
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
//  v3 静态页面宿主视图（P3b 最小版）：
//  只渲染安装期已校验的 JSON 组件树；不加载 HTML / 远程资源 / 脚本。
//

#import <UIKit/UIKit.h>

#import "A2BaseViewController.h"
#import "A2PluginContribution.h"

NS_ASSUME_NONNULL_BEGIN

@interface A2PluginNativePageViewController : A2BaseViewController

/// v3.1：同一插件的全部页面（`host.openPage` 只能在集合内跳）+ 当前页。
/// 返回栈由 `UINavigationController` 承担：每跳一页 push 一个实例，返回即 pop。
- (instancetype)initWithPages:(NSArray<A2PluginPageDescriptor *> *)pages
                  currentPage:(A2PluginPageDescriptor *)page
                   pluginName:(nullable NSString *)pluginName;

/// 兼容旧调用：只有当前页（没有其它页可跳）。
- (instancetype)initWithPage:(A2PluginPageDescriptor *)page
                  pluginName:(nullable NSString *)pluginName;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
