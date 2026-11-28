//
//  A2ShaderpackPrefs.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  光影包偏好的跨层契约键。
//
//  ★为什么单独放常量★：设置页（写）与启动侧（读）必须用同一个字符串。
//  本分支启动侧尚未接光影包（见 docs/SHADER-OPTIONS.md「限制」），但键先固定，
//  后续接 agent 时不需要再改已经落盘的 NSUserDefaults。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 当前光影包 zip 的绝对路径。缺省 = 未选择。
FOUNDATION_EXPORT NSString *const A2ShaderpackPathPrefKey;

/// 光影包总开关（BOOL，缺省 NO）。与 PR#18 / 旧设置页保持同名。
FOUNDATION_EXPORT NSString *const A2ShaderpackEnabledPrefKey;

NS_ASSUME_NONNULL_END
