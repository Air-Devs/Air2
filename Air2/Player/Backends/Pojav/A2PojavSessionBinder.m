//
//  A2PojavSessionBinder.m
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
#import "A2PojavSessionBinder.h"

#include <stdlib.h>

#import "PojavProfileProjection.h"
#import "PojavRuntimeProjection.h"
#import "PLProfiles.h"

static NSString *const kProfilesFileName = @"launcher_profiles.json";

@implementation A2PojavSessionBinder {
    PojavRuntimeProjection *_runtime;
    PojavProfileProjection *_profile;
    NSString *_gameDir;
}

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
                                    serverIP:(nullable NSString *)serverIP {
    // 版本 ID 是唯一的硬前提：没有它，profile 的 lastVersionId 就是空，
    // 上游会在 Java 侧抛「找不到版本」—— 那种失败离真正的原因很远。
    if (versionID.length == 0) return nil;

    A2PojavSessionBinder *binder = [[A2PojavSessionBinder alloc] init];
    if (binder == nil) return nil;

    binder->_gameDir = gameDir.copy;

    binder->_runtime = [PojavRuntimeProjection projectionWithGameDir:gameDir
                                                           pojavHome:pojavHome
                                                            javaHome:javaHome
                                                           javaMajor:javaMajor
                                                          rendererID:rendererID
                                                        instanceName:instanceName
                                                               flags:PojavRuntimeFlagNone];
    binder->_profile = [PojavProfileProjection projectionWithInstanceName:instanceName
                                                               versionID:versionID
                                                                 gameDir:gameDir
                                                             accountName:accountName
                                                           profileValues:nil
                                                        settingsRenderer:rendererID
                                                        settingsJavaArgs:javaArgs
                                                     settingsGraphicsApi:graphicsApi
                                                       catalogJavaMajor:javaMajor
                                                               serverIP:serverIP];
    return binder;
}

#pragma mark - 派生

- (NSDictionary<NSString *, NSString *> *)environment {
    return _runtime.environmentVariables ?: @{};
}

- (NSDictionary<NSString *, id> *)launcherProfiles {
    return _profile.launcherProfiles ?: @{};
}

- (NSArray<NSString *> *)errors {
    // 两个投影的 errors 都要收：环境错与 profile 错是两类不同的失败，
    // 合并后按「环境 → profile」顺序给，读的人先看到更前置的那条。
    NSMutableArray<NSString *> *all = [NSMutableArray array];
    [all addObjectsFromArray:_runtime.errors ?: @[]];
    [all addObjectsFromArray:_profile.errors ?: @[]];
    return all;
}

- (NSString *)criterionLine {
    // 键名列表只取前 6 个：判据行要能一眼看完；完整列表在 applyEnvironment 的改动里。
    NSArray<NSString *> *keys = self.environment.allKeys;
    keys = [keys sortedArrayUsingSelector:@selector(compare:)];
    NSString *envKeys = keys.count <= 6
        ? [keys componentsJoinedByString:@","]
        : [NSString stringWithFormat:@"%@,…(+%lu)",
           [[keys subarrayWithRange:NSMakeRange(0, 6)] componentsJoinedByString:@","],
           (unsigned long)(keys.count - 6)];

    return [NSString stringWithFormat:
            @"[POJAV-PREP] version=%@ java=%ld env=%lu profiles=%d usable=%d err=%lu",
            _profile.versionID ?: @"(空)",
            (long)_runtime.javaMajor,
            (unsigned long)self.environment.count,
            self.launcherProfiles.count > 0 ? 1 : 0,
            self.errors.count == 0 ? 1 : 0,
            (unsigned long)self.errors.count];
}

#pragma mark - 落盘

- (NSDictionary<NSString *, NSString *> *)applyEnvironment {
    NSMutableDictionary<NSString *, NSString *> *changes = [NSMutableDictionary dictionary];

    [self.environment enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
        // `setenv` 只接受合法键名：含 '=' 或空串会让调用失败且 errno 不会告诉你哪个键。
        if (key.length == 0 || [key containsString:@"="]) return;

        const char *name = key.UTF8String;
        const char *old = getenv(name);
        NSString *oldText = (old != NULL) ? @(old) : @"(未设)";
        if (old != NULL && strcmp(old, value.UTF8String) == 0) return;  // 没变，不记

        if (setenv(name, value.UTF8String, 1) == 0) {
            changes[key] = [NSString stringWithFormat:@"%@ → %@", oldText, value];
        } else {
            // 失败必须留痕：环境没设进去，症状是「资源/存档跑到别处」，不会崩。
            changes[key] = [NSString stringWithFormat:@"%@ → %@（★setenv 失败★）",
                            oldText, value];
        }
    }];

    return changes;
}

- (BOOL)writeProfilesWithError:(NSError *_Nullable *_Nullable)error {
    NSDictionary *profiles = self.launcherProfiles;
    if (profiles.count == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"A2PojavSessionBinder"
                                         code:1
                                     userInfo:@{NSLocalizedDescriptionKey:
                                                    @"launcherProfiles 为空（投影没产出，先看 errors）"}];
        }
        return NO;
    }
    if (![NSJSONSerialization isValidJSONObject:profiles]) {
        if (error) {
            *error = [NSError errorWithDomain:@"A2PojavSessionBinder"
                                         code:2
                                     userInfo:@{NSLocalizedDescriptionKey:
                                                    @"launcherProfiles 不是合法 JSON（写盘会静默失败）"}];
        }
        return NO;
    }
    if (_gameDir.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"A2PojavSessionBinder"
                                         code:3
                                     userInfo:@{NSLocalizedDescriptionKey: @"gameDir 为空，无法定位写盘位置"}];
        }
        return NO;
    }

    NSString *path = [_gameDir stringByAppendingPathComponent:kProfilesFileName];
    NSError *jsonError = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:profiles
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:&jsonError];
    if (data == nil) {
        if (error) *error = jsonError;
        return NO;
    }

    NSError *writeError = nil;
    if (![data writeToFile:path options:NSDataWritingAtomic error:&writeError]) {
        if (error) *error = writeError;
        return NO;
    }

    // ★写完必须让 PLProfiles 重新读盘★（`PLProfiles.h` 的 `+updateCurrent` 原文：
    //   「协调方写完 launcher_profiles.json 之后必须调它一次，否则本进程里还是旧内容」）。
    //   不调的后果不会崩，只会让刚写进去的 renderer / javaVersion "看起来没生效"
    //   —— 2026-12-13 真机就是这样：文件里有值，`AMETHYST_RENDERER` 却是 (null)。
    [PLProfiles updateCurrent];
    return YES;
}

@end
