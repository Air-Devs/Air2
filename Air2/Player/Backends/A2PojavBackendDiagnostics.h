//
//  A2PojavBackendDiagnostics.h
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
//  ★Pojav 门面的「外层装配 + 只读探测」★
//
//  ## 为什么单独一个文件，而不是塞回门面
//
//  `A2PojavBackend` 刻意不依赖设置系统（见其头文件「开关」一节）：provider 由外层注入，
//  判断在内层完成 —— 这样测试里能在同一进程跑「关 → 开 → 关」三态而不碰磁盘。
//  本文件就是那个**外层**，它只做两件事：
//
//    ① `+installEnablementProvider`：把设置开关接成 provider（App 启动调一次）；
//    ② `+diagnosticLine`：实例化门面并打印**只读**状态。
//
//  ## 为什么需要 ②（这不是"多余的一行日志"）
//
//  真机上「后端起不来」有三种在日志里长得几乎一样的形态：
//    · 根本没有这一行        → 没人走到这条路径（协调方没接）；
//    · `armed=0`             → 走到了，但开关没开（或 provider 没注入）；
//    · `armed=1` 且无 launch → 开关开了，但没人实例化门面去 launch。
//  ② 让第一种与前两种**可区分**：有 probe 行就说明类被加载、门面能实例化。
//
//  ## 它明确不做什么
//
//  · **不启动 JVM**。`launchWithRequest:` 需要一个 `A2BackendRequest`，而 request 的
//    产出属于协调方（Phase 2：`A2LaunchRunner` 切到 `A2JvmHost`）。在这里复制那套准备
//    逻辑（plan 产出 / 内存预算 / JRE 解析）就是「第二份真相」，ADR-026 第一条就禁这个。
//  · **不碰 self 链**：不 import `A2LaunchSession`，也不改它的任何调用点。
//
//  ## 开关为什么放 NSUserDefaults，而不是 A2Settings
//
//  A2Settings 是**用户可见**的设置（config.json + 设置页 + 迁移面）；这是排障开关，
//  与「自研启动链（`debug.rt_p1_runtime`）」「Duo 形态模拟」同款：只在诊断页出现、
//  默认关、不进用户配置的迁移面。★两个存储都只各有一处读写点，不构成第二份真相★。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 排障开关的键。★唯一读写点在本类的 `isEnabled`/`setEnabled:`★；
/// 设置页只调这两个方法，不自己拼 key（否则就是第二份真相）。
FOUNDATION_EXPORT NSString *const A2PojavBackendEnabledDefaultsKey;

@interface A2PojavBackendDiagnostics : NSObject

/// 当前是否允许 Pojav 后端真启动。★缺键 ⇒ NO★（默认关，生产行为不变）。
+ (BOOL)isEnabled;

/// 写开关并打一行判据日志（含新旧值，方便与启动日志对齐时间线）。
+ (void)setEnabled:(BOOL)enabled;

/// 把 `isEnabled` 接成门面的 provider。幂等：重复调用只是再设一次同样的 block。
///
/// ★调用点只有一个★：`A2AppDelegate` 的 `didFinishLaunching`。
/// 为什么在那里：provider 必须在**任何** launch 之前就位，而 AppDelegate 是最早的、
/// 与具体页面无关的位置。
+ (void)installEnablementProvider;

/// provider 是否已经注入过（诊断行用；门面本身不暴露这个状态，也不该暴露）。
+ (BOOL)isProviderInstalled;

/// 实例化一个门面并返回只读诊断行（同时写进日志）。★不启动 JVM、不碰 native★。
///
/// 形如：
/// `[POJAV-BACKEND] probe provider=installed armed=1 | wired=YES armed=1 thread=dedicated entry=jli java=8,17,21,25`
///
/// 前半段是本类的事实（provider 在不在），后半段是门面自己的 `statusLine`（逐字拼接，
/// 不重写 —— 两处各写一份格式就是两份真相）。
+ (NSString *)diagnosticLine;

@end

NS_ASSUME_NONNULL_END
