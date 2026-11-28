//
//  A2PluginUpdateListViewController.h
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
//  插件列表 → 「检查更新」的可用更新页。
//  只展示更新源清单与已装版本的差集；点一行走现有安装器（含启动链确认）。
//

#import <UIKit/UIKit.h>

#import "A2BaseViewController.h"
#import "A2PluginUpdateService.h"

@class A2PluginInstaller;
@class A2PluginRegistry;

NS_ASSUME_NONNULL_BEGIN

@interface A2PluginUpdateListViewController : A2BaseViewController

- (instancetype)initWithItems:(NSArray<A2PluginUpdateItem *> *)items
                     registry:(A2PluginRegistry *)registry
                    installer:(A2PluginInstaller *)installer
                      service:(A2PluginUpdateService *)service;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
