//
//  A2PojavLaunchCoordinator.h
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
//  Pojav 启动的**协调方**：把「实例参数」变成「一次真的启动」。
//
//  它串起四步（PHASE3 §6.1 的分工表）：
//    1. `A2PojavSessionBinder` 算环境 + 写 `launcher_profiles.json`；
//    2. `setenv` 一次（必须在建 VM 之前：JVM 继承进程环境）；
//    3. `launchJVM(...)` —— 上游的启动器本体（它自己拼 argv、自己调 `pJLI_Launch`）；
//    4. 打一行判据，失败原因必须能显示给用户。
//
//  ★为什么调 `launchJVM` 而不是走门面 `A2PojavBackend`★（2026-12-13 的取舍，记在这里免得以后翻案）：
//    门面要求「request 里 classpath / jvmArguments 已经拼好」，而那套拼装逻辑
//    （60+ 条 `-D`、cgroup/caciocavallo 的 bootclasspath、LWJGL 目录通配）就在
//    `JavaLauncher.m` 里。要么把它整段复制进门面（= 第二套真相，O5 明令禁止），
//    要么先把 `JavaLauncher` 拆成「只拼 argv」+「只建 VM」两步（重构 3500 行）。
//    在 surface 还没接、T4 还没有画面的阶段，先走「原样调用被真机验证过的启动器」，
//    把「能不能起来」这个问题单独回答掉；门面统一属于 Phase 2 的架构收尾。
//    ★边界★：这条路径只在 `A2BackendPolicy` 选中 pojav 且开关 armed 时才会被调用；
//    自研链一行都不碰。
//
//  ★线程★：必须在**主线程**调用。上游依赖 `-XstartOnFirstThread` 在主线程建 VM，
//    而 `launchJVM` 会一直阻塞到游戏结束 —— 这与 Pojav 上游的行为一致。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 协调方自己的错误码（与 `JavaLauncher` 的 -1…-5 不重叠）。
typedef NS_ENUM(NSInteger, A2PojavCoordinatorError) {
    A2PojavCoordinatorErrorBadInput  = -20,  // 版本/账号/路径缺失（预检没拦住）
    A2PojavCoordinatorErrorNotMain   = -21,  // 非主线程调用
    A2PojavCoordinatorErrorPrep      = -22,  // 环境/profile 前置失败（看 errors）
    A2PojavCoordinatorErrorWrite     = -23,  // launcher_profiles.json 写不进去
};

@interface A2PojavLaunchCoordinator : NSObject

/// 启动一次 Pojav 会话。★阻塞到游戏结束★（与 `launchJVM` 同语义）。
///
/// @return 0 = 正常返回；负数见 `A2PojavCoordinatorError` 与 `launchJVM` 的 -1…-5。
+ (int)launchWithVersionID:(NSString *)versionID
                   gameDir:(NSString *)gameDir
                 pojavHome:(NSString *)pojavHome
              instanceName:(NSString *)instanceName
               accountName:(NSString *)accountName
                 accountID:(NSString *)accountID
                  javaHome:(NSString *)javaHome
                 javaMajor:(NSInteger)javaMajor
                rendererID:(nullable NSString *)rendererID
                  javaArgs:(nullable NSString *)javaArgs
               graphicsApi:(nullable NSString *)graphicsApi
                  serverIP:(nullable NSString *)serverIP
                     width:(int)width
                    height:(int)height;

@end

NS_ASSUME_NONNULL_END
