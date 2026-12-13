//
//  A2PojavSessionBinder.h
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
//  Pojav 会话的「前置绑定」：环境字典 + `launcher_profiles.json` 写盘。
//
//  ★它是 PHASE3 §6.1 分工表里的 1/2/3 步，不是启动器★：
//    1. 环境字典（`POJAV_HOME` / `POJAV_GAME_DIR` / `MG_DIR_PATH` …）—— 这里算；
//    2. `launcher_profiles.json` 写盘**一次** —— 这里写；
//    3. `setenv` —— 这里做（必须紧挨着建 VM：JVM 继承进程环境，晚一步就设不进去）。
//    建 VM 那一步不在这里（O1：唯一入口是 `A2JvmHost` / 门面）。
//
//  ★为什么单独成类、而不是塞进 `A2PojavBackend`★：
//    门面要的是「已经算好的 request」；而 request 的输入（版本/实例/JRE/账号/设置）
//    只有 App 层知道。把「摊平」这一步做成独立的、可断言的类，
//    才能在不启动 JVM 的前提下验证「环境对不对」—— 真机上环境错的表现是
//    「存档写到别处」「资源找不到」，都不会崩，只能靠判据。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface A2PojavSessionBinder : NSObject

/// 唯一构造入口。全部入参可空 —— 空不是崩溃，是进 `errors`。
///
/// @param versionID     `lastVersionId`（★必须有★：没有版本就没有启动目标）。
/// @param gameDir       实例游戏根（`.minecraft` 等效目录）。
/// @param pojavHome     应用私有数据根（`POJAV_HOME`）。非绝对路径 ⇒ error。
/// @param instanceName  实例名（同时作为 profile 名）。
/// @param accountName   账号显示名（仅排障用）。
/// @param javaHome      JRE 根；空 ⇒ error（JLI 必然 -14）。
/// @param javaMajor     8 / 17 / 21 / 25。
/// @param rendererID    渲染器 dylib 名（写进 `AMETHYST_RENDERER`）。
/// @param javaArgs      profile 里的额外 JVM 参数。
/// @param graphicsApi   profile 里的图形 API。
/// @param serverIP      启动后自动进服（可空）。
+ (nullable instancetype)binderWithVersionID:(nullable NSString *)versionID
                                     gameDir:(nullable NSString *)gameDir
                                  pojavHome:(nullable NSString *)pojavHome
                                instanceName:(nullable NSString *)instanceName
                                 accountName:(nullable NSString *)accountName
                                    javaHome:(nullable NSString *)javaHome
                                   javaMajor:(NSInteger)javaMajor
                                  rendererID:(nullable NSString *)rendererID
                                    javaArgs:(nullable NSString *)javaArgs
                                 graphicsApi:(nullable NSString *)graphicsApi
                                    serverIP:(nullable NSString *)serverIP;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

/// 要注入的环境变量（★只算，不注入★，便于单测与打印）。
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSString *> *environment;

/// `launcher_profiles.json` 的完整外形（`isValidJSONObject` 为真才开始写）。
@property (nonatomic, copy, readonly) NSDictionary<NSString *, id> *launcherProfiles;

/// 不能启动的原因（空 ⇒ 可以启动）。
@property (nonatomic, copy, readonly) NSArray<NSString *> *errors;

/// 一行判据：`[POJAV-PREP] version=… java=… env=5 profiles=1 usable=1 err=0`。
- (NSString *)criterionLine;

/// 把环境写进进程（★建 VM 之前唯一一次★）。
/// @return 实际发生了变化的键 → `"旧值 → 新值"`；键本来不存在时旧值为 `(未设)`。
- (NSDictionary<NSString *, NSString *> *)applyEnvironment;

/// 把 `launcher_profiles.json` 写到 `gameDir`（原子写）。
/// @return NO ⇒ `error` 给出原因（目录不可写 / 序列化失败）。
- (BOOL)writeProfilesWithError:(NSError *_Nullable *_Nullable)error;

@end

NS_ASSUME_NONNULL_END
