//
//  A2LauncherRelaunch.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2LauncherRelaunch.h"

#import <UIKit/UIKit.h>
#import "A2Log.h"
#import "A2LaunchSession.h"
#import "a2_exit_guard.h"

NSString *const A2LauncherRelaunchAutoLaunchKey = @"A2AutoLaunchAfterLauncherRestart";

@implementation A2LauncherRelaunch

+ (BOOL)requiresRestartBeforeGameLaunch {
    return [A2LaunchSession jvmAlreadyCreated];
}

+ (void)restartAndLaunchGameAfterRelaunch {
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:A2LauncherRelaunchAutoLaunchKey];
    [NSUserDefaults.standardUserDefaults synchronize];

    [A2Log criterion:@"[A2-LAUNCH] 进程内 JVM 已存在 ⇒ 先重启启动器，重启后自动再启动游戏"];

    // 与崩溃页「重启启动器」同一套动作：TrollStore/越狱环境可直接拉起自身；
    // 拉不起来也只是退出，用户点图标重开时标记仍会触发自动启动。
    NSURL *selfURL = [NSURL fileURLWithPath:NSBundle.mainBundle.bundlePath];
    [UIApplication.sharedApplication openURL:selfURL
                                     options:@{}
                           completionHandler:^(BOOL ok) {
        [A2Log criterion:@"[A2-LAUNCH] 拉起自身 ok=%d（失败则由用户点图标重开）", ok ? 1 : 0];
    }];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        // 不能直接写 exit(0)：会让 exit 生成本地 stub，游戏退出拦截失效。
        a2_exit_guard_terminate_now(0);
    });
}

@end
