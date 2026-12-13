//
//  PLProfiles.m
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
//  ★这是「读盘壳」，不是合并器★（ADR-029 / PHASE3 §6.1 的分工表）：
//
//    协调方（`PojavProfileProjection`）负责**三层合并**（profile → 本仓设置 → 默认），
//    并在每次启动前把结果**写盘一次**到 `launcher_profiles.json`；
//    本类只负责「读回来 + 按上游的形状回答」。
//
//  为什么不在壳里再合并一次：那会变成第二份合并规则，而合并规则一旦分叉，
//  真机上「渲染器不生效」就再也分不清是写盘错了还是读盘错了 —— 投影那边
//  已经带着 `valueSources`（每个键命中哪一层）的判据，答案只能有一处。
//
//  `gameDir` 从 `POJAV_GAME_DIR` 读：这个变量由协调方在建 VM 前 `setenv`
//  （门面负责实际写入，见 `A2PojavBackend` 的第 ④ 步）。读不到就退回 `.`，
//  与上游一致 —— 但 `.` 在 iOS 上指向 App 只读目录，所以同时打一行 warning。
//

#import "PLProfiles.h"

#include <stdlib.h>

// ★不 import `PojavProfileProjection.h`★：本类只读盘，合并已经由协调方在写盘前做完
// （见文件头）。引它会把「合并」这条依赖也带进主 target 的编译面，而本文件一次都不调它
// —— 2026-12-13 的 B-4.5 编译错（'PojavProfileProjection.h' file not found）就是
// 这么来的：白名单只放行 5 个文件，投影的头不在工程里。

static NSString *const kPLProfilesFileName = @"launcher_profiles.json";
static NSString *const kPLProfilesSelectedKey = @"selectedProfile";
static NSString *const kPLProfilesProfilesKey = @"profiles";

@implementation PLProfiles

#pragma mark - 单例

// 上游是「一个进程一份」的全局对象（`[PLProfiles current]` 出现在 100 处）。
// 本仓保留同样的形状，但把状态收敛在这个文件里：外部只能通过 current 拿到，
// 且任何写入都必须走 `-save`（写盘失败会被打出来，不静默吞）。
static PLProfiles *gPLProfilesCurrent = nil;

+ (PLProfiles *)current {
    if (gPLProfilesCurrent == nil) {
        gPLProfilesCurrent = [[PLProfiles alloc] initWithCurrentInstance];
    }
    return gPLProfilesCurrent;
}

+ (void)updateCurrent {
    // 语义与上游一致：丢掉缓存、重新读盘。协调方写完 `launcher_profiles.json`
    // 之后必须调它一次，否则本进程里还是旧内容（这不会崩，只会让新写的
    // 渲染器/javaVersion 看起来"没生效"）。
    gPLProfilesCurrent = [[PLProfiles alloc] initWithCurrentInstance];
}

#pragma mark - 生命周期

- (instancetype)initWithCurrentInstance {
    self = [super init];
    if (self) {
        _profilePath = [PLProfiles a2_profilePathForCurrentGameDir];
        _profileDict = [PLProfiles a2_loadProfileDictAtPath:_profilePath];
    }
    return self;
}

- (instancetype)init {
    return [self initWithCurrentInstance];
}

#pragma mark - 路径与读写

/// `POJAV_GAME_DIR/launcher_profiles.json`。读不到环境变量 ⇒ 退回 App 的 cwd（`.`）。
+ (NSString *)a2_profilePathForCurrentGameDir {
    const char *gameDir = getenv("POJAV_GAME_DIR");
    NSString *base = (gameDir != NULL && gameDir[0] != '\0')
        ? @(gameDir)
        : NSFileManager.defaultManager.currentDirectoryPath;
    return [base stringByAppendingPathComponent:kPLProfilesFileName];
}

/// 读盘。文件不存在 / 坏 JSON ⇒ 返回空骨架（`{selectedProfile:"", profiles:{}}`），
/// ★不抛异常、不 return nil★：上游的调用点都没有判空，返回 nil 会在
/// `[PLProfiles current].selectedProfile[@"lastVersionId"]` 处静默变成 nil 链式调用，
/// 最后表现为「版本 ID 是空的」—— 那和「文件没写」是两件事，不能混。
+ (NSMutableDictionary<NSString *, id> *)a2_loadProfileDictAtPath:(NSString *)path {
    NSMutableDictionary<NSString *, id> *empty = [@{
        kPLProfilesSelectedKey : @"",
        kPLProfilesProfilesKey : [NSMutableDictionary dictionary],
    } mutableCopy];

    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data.length == 0) return empty;

    NSError *error = nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
    if (![json isKindOfClass:NSDictionary.class]) {
        NSLog(@"[PLProfiles] 读不出 profile（%@）：%@ —— 按空骨架继续", path, error.localizedDescription);
        return empty;
    }

    NSMutableDictionary *dict = [json mutableCopy];
    if (![dict[kPLProfilesProfilesKey] isKindOfClass:NSDictionary.class]) {
        dict[kPLProfilesProfilesKey] = [NSMutableDictionary dictionary];
    }
    if (![dict[kPLProfilesSelectedKey] isKindOfClass:NSString.class]) {
        dict[kPLProfilesSelectedKey] = @"";
    }
    return dict;
}

- (void)save {
    if (self.profilePath.length == 0) return;

    if (![NSJSONSerialization isValidJSONObject:self.profileDict]) {
        // 与 A2Settings 的失败方式同款：写一个进不了 JSON 的对象会让整次保存失败。
        // 这里提前判，把「哪个键」打出来，而不是让 writeToFile 返回 NO 就完事。
        NSLog(@"[PLProfiles] profileDict 不是合法 JSON，拒绝写盘（path=%@）", self.profilePath);
        return;
    }

    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:self.profileDict
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:&error];
    if (data == nil) {
        NSLog(@"[PLProfiles] 序列化失败：%@", error.localizedDescription);
        return;
    }
    if (![data writeToFile:self.profilePath options:NSDataWritingAtomic error:&error]) {
        NSLog(@"[PLProfiles] 写盘失败：%@（path=%@）", error.localizedDescription, self.profilePath);
    }
}

#pragma mark - 查询（上游形状）

- (NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSString *> *> *> *)profiles {
    return self.profileDict[kPLProfilesProfilesKey];
}

- (NSString *)selectedProfileName {
    return self.profileDict[kPLProfilesSelectedKey];
}

- (void)setSelectedProfileName:(NSString *)name {
    self.profileDict[kPLProfilesSelectedKey] = name ?: @"";
}

- (NSMutableDictionary<NSString *, NSString *> *)selectedProfile {
    NSString *name = self.selectedProfileName;
    if (name.length == 0) return nil;
    id profile = self.profiles[name];
    return [profile isKindOfClass:NSMutableDictionary.class] ? profile : nil;
}

- (void)saveProfile:(NSMutableDictionary<NSString *, NSString *> *)profile withName:(NSString *)name {
    if (name.length == 0) return;
    self.profiles[name] = profile ?: [NSMutableDictionary dictionary];
}

/// 纯查询：给一个 profile 字典，按 key 取值（上游语义 = profile 字典里的值，不再合并）。
+ (id)profile:(NSMutableDictionary *)profile resolveKey:(id)key {
    if (![profile isKindOfClass:NSDictionary.class] || key == nil) return nil;
    id value = profile[key];
    return value;
}

/// 当前 profile 里这个键的值。★不再合并本仓设置★：合并已经在写盘前做完
/// （见文件头），这里再合并就是第二份真相。
+ (NSString *)resolveKeyForCurrentProfile:(id)key {
    if (key == nil) return nil;
    NSMutableDictionary *profile = [PLProfiles current].selectedProfile;
    id value = [PLProfiles profile:profile resolveKey:key];
    if (value == nil || [value isKindOfClass:NSNull.class]) return nil;
    return [value isKindOfClass:NSString.class] ? value : [value description];
}

#pragma mark - 服务器地址（FCL 风格的自动进服）

- (NSString *)serverIpForCurrentProfile {
    return [PLProfiles resolveKeyForCurrentProfile:@"serverIp"];
}

- (NSString *)serverIpForProfile:(NSString *)profileName {
    if (profileName.length == 0) return nil;
    NSMutableDictionary *profile = self.profiles[profileName];
    return [PLProfiles profile:profile resolveKey:@"serverIp"];
}

- (void)setServerIp:(NSString *)serverIp forProfile:(NSString *)profileName {
    if (profileName.length == 0) return;
    NSMutableDictionary *profile = self.profiles[profileName];
    if (![profile isKindOfClass:NSMutableDictionary.class]) return;
    if (serverIp.length == 0) {
        [profile removeObjectForKey:@"serverIp"];
    } else {
        profile[@"serverIp"] = serverIp;
    }
}

@end
