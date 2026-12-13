//
//  PojavLegacyCompat.m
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
//
//  ★越狱环境遗留符号的桩★（B-4.5，2026-12-13）
//
//  `JavaLauncher.m` / `utils.m` 引用了 4 个只在越狱版里存在的符号（老线在
//  `main_hook.m` / `dyld_bypass_validation.m` / 偏好层里定义）。本仓是**沙盒 App**：
//
//  | 符号 | 越狱版做什么 | 沙盒里为什么不能做 |
//  |---|---|---|
//  | `init_bypassDyldLibValidation` | 给 dyld 打补丁，跳过库校验 | 沙盒没有 dyld 写权限；这个调用在沙盒里必然失败，失败后还会留下半改状态 |
//  | `ame_dyldBypassRequested` | 读越狱开关决定是否绕过 | 没有那个开关；恒 NO 才是真实情况 |
//  | `installZinkStrideFix` | 改 Zink 的 stride 计算（越狱 GPU 驱动问题） | 本仓不用 Zink（1.17+ 走 metallum） |
//  | `debugLogEnabled` | 越狱版的详细日志开关 | 本仓的日志走 `A2Logger` / `A2Log`，没有第二套开关 |
//
//  ★所以这里不是「偷懒的空实现」，是「本平台不存在这个动作」★。
//  将来若真需要越狱能力（TrollStore 安装形态），应当在 `Natives/` 里按权限探测实现，
//  而不是把这些桩改成"尽量试试" —— 那会让沙盒版在启动早期碰 dyld。
//

#import <Foundation/Foundation.h>

/// 详细日志开关：沙盒版恒关（本仓日志由 `A2Logger` 控制）。
/// 保留变量而不是宏：`utils.m` 用 `if (debugLogEnabled)` 读它，宏会把它变成常量条件。
BOOL debugLogEnabled = NO;

/// 沙盒里不存在「请求绕过 dyld 校验」这件事 ⇒ 恒 NO。
BOOL ame_dyldBypassRequested(void) {
    return NO;
}

/// 无操作：沙盒没有 dyld 可写权限，真做只会失败并留下半改状态。
void init_bypassDyldLibValidation(void) {
    NSLog(@"[POJAV-COMPAT] init_bypassDyldLibValidation：沙盒版不做 dyld 绕过（no-op）");
}

/// 无操作：本仓不用 Zink（1.17+ 走 metallum，1.13–1.16 走 sfpew）。
void installZinkStrideFix(void) {
    NSLog(@"[POJAV-COMPAT] installZinkStrideFix：本仓不用 Zink（no-op）");
}
