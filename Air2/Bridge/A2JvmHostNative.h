//
//  A2JvmHostNative.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  ★A2JvmHost 的 native 装配点★（ADR-026 / O1）。
//
//  ## 为什么这个文件在 Bridge 而不在 Player
//
//  ADR-002 的依赖方向是 `App → UI → Player → Core → Bridge → Natives`：只有 Bridge
//  允许直接贴 Natives。`A2JvmHost` 住在 Player（它是会话的一部分），但它的 native
//  依赖必须由 Bridge 注入 —— 否则 Player 就多了一条直达 Natives 的隐式通道，
//  「谁在调 native」这件事将再也无法从目录看出来。
//
//  ## 这个文件只做一件事
//
//  把三个真实函数填进 `A2JvmHostNativeOps`。不判断、不记账、不打日志。
//  所有策略（JVM-once / 线程策略 / 入参校验）都在 `A2JvmHost` 里，因此都能单测。
//

#import <Foundation/Foundation.h>
#import "A2JvmHost.h"

NS_ASSUME_NONNULL_BEGIN

@interface A2JvmHostNative : NSObject

/// 装配真实函数表。★幂等★，重复调用无副作用（便于在启动路径上放心调用）。
///
/// 调用点：App 启动早期（`A2AppDelegate` 的 `didFinishLaunching` 顶部）。
/// 不放在 `+load` 里：`+load` 的执行顺序不由我们控制，而函数表必须在
/// 「任何人可能启动 JVM」之前就位 —— 显式调用是唯一能保证这件事的方式。
+ (void)install;

@end

NS_ASSUME_NONNULL_END
