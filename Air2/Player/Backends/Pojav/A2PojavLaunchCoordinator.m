//
//  A2PojavLaunchCoordinator.m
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
#import "A2PojavLaunchCoordinator.h"

#import "A2PojavSessionBinder.h"
#import "JavaLauncher.h"
// ★判据行走 A2Log，不走 NSLog★（2026-12-13 真机）：
//   真机日志里 `[A2-BACKEND] ★分流到 Pojav★` 之后直接就是
//   `[JavaLauncher] Beginning JVM launch`，中间本文件那几行 NSLog 一条都没有
//   —— 于是「协调方到底跑没跑、卡在哪一步」在设备上无法判断。
//   A2Log 是双写的（文件 + 控制台），也是本仓所有判据行的统一出口；
//   协调方的每一步都必须能在 lastlog 里被 grep 到。
#import "A2Log.h"

@implementation A2PojavLaunchCoordinator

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
                    height:(int)height {
    // ---- ① 主线程：不是风格问题，是 `-XstartOnFirstThread` 的硬要求 ----
    if (!NSThread.isMainThread) {
        [A2Log criterion:@"[POJAV-LAUNCH] ★拒绝启动★：非主线程调用（Pojav 必须在 thread 0 建 VM）"];
        return A2PojavCoordinatorErrorNotMain;
    }

    // ---- ② 预检：缺任何一项都不该走到这里（上游会在很深的地方失败） ----
    if (versionID.length == 0 || accountID.length == 0 ||
        gameDir.length == 0 || javaHome.length == 0) {
        [A2Log criterion:@"[POJAV-LAUNCH] ★拒绝启动★：入参缺失（version=%d account=%d gameDir=%d javaHome=%d）",
         versionID.length > 0, accountID.length > 0, gameDir.length > 0, javaHome.length > 0];
        return A2PojavCoordinatorErrorBadInput;
    }

    // ★JIT 预武装标记（2026-12-13 真机）★
    //   本仓的自研链闸门（`A2LaunchSession` 的 JIT 段）已经做完「拿哨兵 0x690000E0
    //   + 下发 UniversalJIT26Extension.js」两步，0x69 的语义已从「回哨兵」变成
    //   「真建区」。`JavaLauncher` 不知道这件事，会把非哨兵返回值误判成 legacy 脚本
    //   并拒绝启动（真机 14:13 的 rc=1 正是它）。这个标记就是那一句话的通知。
    setenv("A2_JIT_PREARMED", "1", 1);

    // ★2026-12-13 真机崩溃★：`-XstartOnFirstThread` 必须省略。
    //   libjli 在 iOS 上见到它会走 apple_main（thread 0）→ 调**进程 main()**
    //   → 本仓 main 是 UIApplicationMain → 重入崩溃
    //   （NSInternalInconsistencyException: There can only be one UIApplication instance）。
    //   自研链的 JLI 通道本来就过滤它；这里对 pojav 做同一件事。
    setenv("A2_NO_START_ON_FIRST_THREAD", "1", 1);

    // ---- ③ 前置绑定：环境字典 + profile 写盘（PHASE3 §6.1 的 1/2 步） ----
    A2PojavSessionBinder *binder =
        [A2PojavSessionBinder binderWithVersionID:versionID
                                          gameDir:gameDir
                                       pojavHome:pojavHome
                                     instanceName:instanceName
                                      accountName:accountName
                                         javaHome:javaHome
                                        javaMajor:javaMajor
                                       rendererID:rendererID
                                         javaArgs:javaArgs
                                      graphicsApi:graphicsApi
                                         serverIP:serverIP];
    if (binder == nil) {
        [A2Log criterion:@"[POJAV-LAUNCH] ★拒绝启动★：会话绑定构造失败（版本 ID 为空）"];
        return A2PojavCoordinatorErrorBadInput;
    }

    [A2Log criterion:@"[POJAV-PREP] %@", [binder criterionLine]];
    for (NSString *problem in binder.errors) {
        [A2Log criterion:@"[POJAV-PREP] error: %@", problem];
    }
    if (binder.errors.count > 0) {
        // ★不吞错★：环境不对时 JVM 照样能建、能跑一阵，然后以「存档在别处」
        // 「资源找不到」的形式失败 —— 那种现象查起来要几小时，不如现在拒绝。
        return A2PojavCoordinatorErrorPrep;
    }

    // ---- ④ setenv：必须在建 VM 之前（JVM 继承进程环境，晚一步就设不进去） ----
    NSDictionary<NSString *, NSString *> *changes = [binder applyEnvironment];
    for (NSString *key in [changes.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        [A2Log criterion:@"[POJAV-PREP] env %@: %@", key, changes[key]];
    }

    // ---- ⑤ launcher_profiles.json 写一次 ----
    NSError *writeError = nil;
    if (![binder writeProfilesWithError:&writeError]) {
        [A2Log criterion:@"[POJAV-LAUNCH] ★拒绝启动★：launcher_profiles.json 写盘失败：%@",
         writeError.localizedDescription ?: @"(未给原因)"];
        return A2PojavCoordinatorErrorWrite;
    }

    // ---- ⑥ 交给上游启动器（它自己拼 argv、自己调 pJLI_Launch） ----
    // ★第二参数必须是 NSDictionary，不能是字符串★（2026-12-13 真机 + Air1 对照）：
    //   `JavaLauncher.m` 的分支是
    //       if ([launchTarget isKindOfClass:NSDictionary.class]) { 正常版本路径 }
    //       else { defaultJRETag = @"execute_jar"; launchJar = YES; }
    //   传字符串会落进 else ⇒ argv 变成 `-jar 26.2` ⇒
    //   `NoSuchFileException: 26.2`（PojavLauncher 把它当 jar 路径）。
    //   字典只需带 `id`：Java 侧按 `<POJAV_GAME_DIR>/versions/<id>/<id>.json` 自己读版本。
    NSDictionary *launchTarget = @{ @"id": versionID };
    [A2Log criterion:@"[POJAV-LAUNCH] 交给 launchJVM：version=%@ java=%ld %dx%d account=%@ target=dict",
     versionID, (long)javaMajor, width, height, accountID];

    int rc = launchJVM(accountID, launchTarget, width, height, (int)javaMajor);

    // 正常路径不会走到这里（JVM 里 exit / pthread_exit 终结）。走到这里说明启动失败。
    [A2Log criterion:@"[POJAV-LAUNCH] launchJVM 返回 rc=%d（正常运行时不会返回）", rc];
    return rc;
}

@end
