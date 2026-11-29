//
//  A2LaunchTapGate.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  启动按钮的串行状态。只做状态，不碰 UI / 插件 / 启动链。
//
//  为什么需要它：instance.guard 的插件回调是同步等待的，等待期间会泵主 RunLoop；
//  用户连点启动会让 launchGame 重入。守卫期间只允许一次评估；放行后到启动链
//  完成前也只允许一次启动，避免重复建 VM / 重复拒绝提示。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface A2LaunchTapGate : NSObject

/// 正在等 instance.guard 回调。
@property (nonatomic, assign, readonly) BOOL guardInFlight;
/// 已放行并进入启动链（或正在重启启动器等待下一次自动启动）。
@property (nonatomic, assign, readonly) BOOL launchInFlight;

/// 尝试开始一次 guard 评估。guard / launch 在飞时返回 NO。
- (BOOL)beginGuard;
/// guard 回调已返回（无论 allow 还是 deny），清除 guardInFlight。
- (void)finishGuard;

/// 尝试开始真正启动。guard / launch 在飞时返回 NO。
- (BOOL)beginLaunch;
/// 启动链返回（成功或失败）后清除 launchInFlight。
- (void)finishLaunch;

@end

NS_ASSUME_NONNULL_END
