//
//  A2DiagnosticsSettings.h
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
//  诊断分组构建器（运行日志查看）。
//
//  与 A2AppearanceSettings 同款 buildWithHost 模式。
//

#import <UIKit/UIKit.h>
#import "A2SettingsSection.h"

NS_ASSUME_NONNULL_BEGIN

@interface A2DiagnosticsSettings : NSObject
+ (A2SettingsSection *)buildWithHost:(UIViewController *)host;

/// iPhone Duo 形态模拟（内屏整屏/分屏/折叠外屏 × 竖横屏）—— 没有真机时验证布局用。
+ (A2SettingsSection *)buildDuoSimSectionWithHost:(UIViewController *)host;

/// 启动链选择：自研启动链（runtime_native）开关。默认关；
/// 关闭时仍走原来的启动链，开箱行为不变。
+ (A2SettingsSection *)buildLaunchChainSectionWithHost:(UIViewController *)host;

/// 游戏后端：JVM 入口三态 + 包内自检 + Pojav 门面排障开关。
///
/// 三行各自的"是否真的改变启动行为"：
///   · **JVM 入口** —— ★会★。写偏好键 `A2ForceJNIPath`（nil=自动 / NO=强制 JLI /
///     YES=强制 JNI），native 的 Auto 分支直接读它 ⇒ 下一次启动就换入口。
///     这是「双后端」最可测的一层：argv / 计划 / JIT 闰门全不变，只换 JVM 入口。
///   · **包内自检** —— 不会。只读文件系统，打一行 `[BUNDLE] …` 判据。
///   · **Pojav 后端（实验）** —— 目前也不会（★默认关★，ADR-031）：协调方尚未接线，
///     没有调用点会真调 `launchWithRequest:`。探测行只实例化门面并打印 `statusLine`。
+ (A2SettingsSection *)buildBackendSectionWithHost:(UIViewController *)host;

@end

NS_ASSUME_NONNULL_END
