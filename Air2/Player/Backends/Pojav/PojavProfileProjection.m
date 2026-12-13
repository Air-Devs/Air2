//
//  PojavProfileProjection.m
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

#import "PojavProfileProjection.h"

// 键名只在这里出现一次。上游把 "renderer" / "javaArgs" 这些字面量散在
// JavaLauncher.m 各处，改一个忘一个就是「设置里改了、启动时没生效」。
static NSString *const kKeyRenderer     = @"renderer";
static NSString *const kKeyJavaArgs     = @"javaArgs";
static NSString *const kKeyGraphicsApi  = @"graphicsApi";
static NSString *const kKeyJavaVersion  = @"javaVersion";
static NSString *const kKeyLwjglVersion = @"lwjglVersion";
static NSString *const kKeyGameDir      = @"gameDir";

static NSString *const kKeyName           = @"name";
static NSString *const kKeyLastVersionId  = @"lastVersionId";
static NSString *const kKeyServerIP       = @"serverIp";
static NSString *const kProfilesKey       = @"profiles";
static NSString *const kSelectedProfileKey = @"selectedProfile";

static NSString *const kDefaultProfileName = @"default";

@implementation PojavProfileProjection {
    NSDictionary<NSString *, id> *_profileValues;
    NSString *_settingsRenderer;
    NSString *_settingsJavaArgs;
    NSString *_settingsGraphicsApi;
    NSMutableArray<NSString *> *_errors;
    NSMutableArray<NSString *> *_warnings;
    NSMutableDictionary<NSString *, NSNumber *> *_sources;
}

#pragma mark - 构造

+ (instancetype)projectionWithInstanceName:(nullable NSString *)instanceName
                                 versionID:(nullable NSString *)versionID
                                   gameDir:(nullable NSString *)gameDir
                               accountName:(nullable NSString *)accountName
                             profileValues:(nullable NSDictionary<NSString *, id> *)profileValues
                          settingsRenderer:(nullable NSString *)settingsRenderer
                          settingsJavaArgs:(nullable NSString *)settingsJavaArgs
                        settingsGraphicsApi:(nullable NSString *)settingsGraphicsApi
                          catalogJavaMajor:(NSInteger)catalogJavaMajor
                                  serverIP:(nullable NSString *)serverIP {
    return [[self alloc] initWithInstanceName:instanceName
                                    versionID:versionID
                                      gameDir:gameDir
                                  accountName:accountName
                                profileValues:profileValues
                             settingsRenderer:settingsRenderer
                             settingsJavaArgs:settingsJavaArgs
                           settingsGraphicsApi:settingsGraphicsApi
                             catalogJavaMajor:catalogJavaMajor
                                     serverIP:serverIP];
}

- (instancetype)initWithInstanceName:(nullable NSString *)instanceName
                           versionID:(nullable NSString *)versionID
                             gameDir:(nullable NSString *)gameDir
                         accountName:(nullable NSString *)accountName
                       profileValues:(nullable NSDictionary<NSString *, id> *)profileValues
                    settingsRenderer:(nullable NSString *)settingsRenderer
                    settingsJavaArgs:(nullable NSString *)settingsJavaArgs
                  settingsGraphicsApi:(nullable NSString *)settingsGraphicsApi
                    catalogJavaMajor:(NSInteger)catalogJavaMajor
                            serverIP:(nullable NSString *)serverIP {
    self = [super init];
    if (!self) return nil;

    _errors   = [NSMutableArray array];
    _warnings = [NSMutableArray array];
    _sources  = [NSMutableDictionary dictionary];

    _profileValues       = profileValues ? [profileValues copy] : @{};
    _settingsRenderer    = [self nonEmpty:settingsRenderer];
    _settingsJavaArgs    = [self nonEmpty:settingsJavaArgs];
    _settingsGraphicsApi = [self nonEmpty:settingsGraphicsApi];
    _catalogJavaMajor    = catalogJavaMajor;
    _accountName         = [self nonEmpty:accountName];
    _serverIP            = [self nonEmpty:serverIP];
    _versionID           = [self nonEmpty:versionID];
    _gameDir             = [self nonEmpty:gameDir];

    // ---- ① profile 名：实例名即 profile 名 ----
    NSString *name = [self nonEmpty:instanceName];
    if (name.length == 0) {
        name = kDefaultProfileName;
        [_warnings addObject:[NSString stringWithFormat:
            @"instanceName 缺失：已用 \"%@\" 作 profile 名（多实例时会互相覆盖）", kDefaultProfileName]];
    }
    _selectedProfileName = name;

    // ---- ② lastVersionId：没有它就没有启动目标，不猜 ----
    if (_versionID.length == 0) {
        [_errors addObject:@"versionID 缺失：无法确定 lastVersionId，Pojav 侧没有启动目标"
                            "（此处不退回 latest-release —— 那是上游默认 profile 的别名）"];
    }

    // ---- ③ 逐个键做投影（顺序 = 优先级，写在这里就不用去翻上游）----
    _resolvedRenderer    = [self projectGenericKey:kKeyRenderer];
    _resolvedJavaArgs    = [self projectGenericKey:kKeyJavaArgs];
    _resolvedGraphicsApi = [self projectGenericKey:kKeyGraphicsApi];
    _resolvedJavaVersion = [self projectJavaVersion];
    _resolvedGameDir     = [self projectGameDir];

    // ---- ④ LWJGL：profile 显式值优先，其余按 MC 主版本推导 ----
    NSString *rawLwjgl = [self stringValueForKey:kKeyLwjglVersion];
    _mcMajor = [PojavProfileProjection mcMajorFromVersionID:_versionID];
    _lwjglVersion = [PojavProfileProjection lwjglVersionForProfileValue:rawLwjgl
                                                           mcVersionID:_versionID];
    if ([rawLwjgl isEqualToString:@"333"] || [rawLwjgl isEqualToString:@"341"]) {
        _sources[kKeyLwjglVersion] = @(PojavProfileValueSourceProfile);
    } else {
        _sources[kKeyLwjglVersion] = @(PojavProfileValueSourceBuiltinDefault);
        if (_versionID.length > 0 && _mcMajor == 0) {
            [_warnings addObject:[NSString stringWithFormat:
                @"无法从 versionID（%@）提取 MC 主版本 ⇒ LWJGL 落 333；"
                @"若这是别名（latest-release 等），请传真实版本 ID", _versionID]];
        }
    }

    // ---- ⑤ 组装 launcher_profiles.json ----
    _selectedProfile  = [self buildSelectedProfile];
    _launcherProfiles = @{
        kSelectedProfileKey: _selectedProfileName,
        kProfilesKey: @{ _selectedProfileName: _selectedProfile },
    };
    // ★这个断言不是洁癖★：上游 `PLProfiles.save` 里 `isValidJSONObject` 为假时
    //   只打一行 NSLog 就返回 —— 偏好静默丢失，用户看到的是「改了设置，下次又是旧的」。
    //   在投影这一侧挡掉，比在真机上追那一行日志便宜太多。
    NSAssert([NSJSONSerialization isValidJSONObject:_launcherProfiles],
             @"launcher_profiles 含非 JSON 类型：%@", _launcherProfiles);

    return self;
}

#pragma mark - 小工具

- (nullable NSString *)nonEmpty:(nullable NSString *)s {
    if (![s isKindOfClass:[NSString class]]) return nil;
    NSString *trimmed = [s stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return trimmed.length > 0 ? s : nil;
}

/// 只取「非空字符串」这一层。空串与 `NSNull` 都算没写 ——
/// 上游 `PLProfiles.m:74` 也是 `length > 0` 才算命中。
- (nullable NSString *)stringValueForKey:(NSString *)key {
    id raw = _profileValues[key];
    if (![raw isKindOfClass:[NSString class]]) return nil;
    return [(NSString *)raw length] > 0 ? (NSString *)raw : nil;
}

#pragma mark - 各键的投影

/// profile 值 → 本仓设置 → 没有。
- (nullable NSString *)projectGenericKey:(NSString *)key {
    NSString *fromProfile = [self stringValueForKey:key];
    if (fromProfile != nil) {
        _sources[key] = @(PojavProfileValueSourceProfile);
        return fromProfile;
    }

    NSString *fromSettings = nil;
    if ([key isEqualToString:kKeyRenderer])         fromSettings = _settingsRenderer;
    else if ([key isEqualToString:kKeyJavaArgs])    fromSettings = _settingsJavaArgs;
    else if ([key isEqualToString:kKeyGraphicsApi]) fromSettings = _settingsGraphicsApi;

    if (fromSettings.length > 0) {
        _sources[key] = @(PojavProfileValueSourceSettings);
        return fromSettings;
    }

    _sources[key] = @(PojavProfileValueSourceNone);
    return nil;
}

/// profile 字符串 → profile 的 `{majorVersion}` 字典 → 本仓 JRE 目录 → 上游默认 `"0"`。
- (NSString *)projectJavaVersion {
    NSString *fromProfile = [self stringValueForKey:kKeyJavaVersion];
    if (fromProfile != nil) {
        _sources[kKeyJavaVersion] = @(PojavProfileValueSourceProfile);
        return fromProfile;
    }

    id raw = _profileValues[kKeyJavaVersion];
    if ([raw isKindOfClass:[NSDictionary class]]) {
        id major = ((NSDictionary *)raw)[@"majorVersion"];
        if ([major isKindOfClass:[NSNumber class]] || [major isKindOfClass:[NSString class]]) {
            NSString *s = [major description];
            if (s.length > 0) {
                _sources[kKeyJavaVersion] = @(PojavProfileValueSourceJavaVersionDict);
                return s;
            }
        }
        [_warnings addObject:@"profile 的 javaVersion 是字典但取不到 majorVersion：已忽略该字段"];
    }

    if (_catalogJavaMajor > 0) {
        _sources[kKeyJavaVersion] = @(PojavProfileValueSourceCatalog);
        // ★这条 warning 就是「与上游分歧」的可见形态★：不写它，将来有人在真机上
        //   对比两个版本的行为时会以为是随机差异。理由见头文件「与上游的有意分歧」。
        [_warnings addObject:[NSString stringWithFormat:
            @"profile 未指定 javaVersion：已用 JRE 目录的 Java %ld"
            @"（上游此处是死代码，会退成 0 从而跳过 minVersion 钳制）", (long)_catalogJavaMajor]];
        return [NSString stringWithFormat:@"%ld", (long)_catalogJavaMajor];
    }

    _sources[kKeyJavaVersion] = @(PojavProfileValueSourceBuiltinDefault);
    [_warnings addObject:@"profile 未指定 javaVersion 且 JRE 目录未知：按上游默认 0，"
                        "minVersion 不会被 profile 覆盖"];
    return @"0";
}

/// profile 值 → 调用方给的 gameDir → 上游默认 `"."`。
- (NSString *)projectGameDir {
    NSString *fromProfile = [self stringValueForKey:kKeyGameDir];
    if (fromProfile != nil) {
        _sources[kKeyGameDir] = @(PojavProfileValueSourceProfile);
        return fromProfile;
    }
    if (_gameDir.length > 0) {
        _sources[kKeyGameDir] = @(PojavProfileValueSourceCaller);
        return _gameDir;
    }
    _sources[kKeyGameDir] = @(PojavProfileValueSourceBuiltinDefault);
    // 上游 `PLProfiles.m:83` 的默认就是 "."。在 iOS 上 "." 是 app 目录（只读）——
    // 存档会写不进去，而且**不会报错**。所以这条 warning 必须足够刺眼。
    [_warnings addObject:@"gameDir 缺失：退成 \".\"（上游默认）。iOS 上这是只读的 app 目录，"
                        "存档会静默写失败 —— 调用方应传 PojavRuntimeProjection.gameDir"];
    return @".";
}

#pragma mark - profile 字典

- (NSDictionary<NSString *, id> *)buildSelectedProfile {
    NSMutableDictionary<NSString *, id> *profile = [NSMutableDictionary dictionary];

    // ① 原样保留 profile 里的字符串键（`renderer` / `lwjglVersion` / `javaArgs` …）。
    //    这样「profile 里显式存了 333」这件事在字典里仍看得见，不会因为投影而丢失。
    [_profileValues enumerateKeysAndObjectsUsingBlock:^(NSString *key, id value, BOOL *stop) {
        if (![key isKindOfClass:[NSString class]]) return;
        if ([value isKindOfClass:[NSString class]]) {
            profile[key] = value;
        } else if (![value isKindOfClass:[NSDictionary class]] || ![key isEqualToString:kKeyJavaVersion]) {
            // 非字符串（NSDate / NSData / 数组…）进不了 JSON —— 上游是"保存时静默丢"，
            // 这里是"投影时就告诉人"。
            [self->_warnings addObject:[NSString stringWithFormat:
                @"profile 键 \"%@\" 的值不是字符串（%@）：已丢弃，否则 JSON 保存会静默失败",
                key, NSStringFromClass([value class])]];
        }
    }];

    // ② 归一化后的三件必备信息覆盖进去。
    profile[kKeyName] = _accountName ?: _selectedProfileName;
    if (_versionID.length > 0) profile[kKeyLastVersionId] = _versionID;
    if (_resolvedGameDir.length > 0) profile[kKeyGameDir] = _resolvedGameDir;

    // ★③a renderer：设置层的值必须**写进 profile**★（2026-12-13 真机）
    //
    //   `buildSelectedProfile` 原来只遍历 `_profileValues`（调用方传进来的旧 profile），
    //   而设置层的值只参与了「解析」（`_resolvedRenderer`），没落进写盘结果。
    //   后果：`launcher_profiles.json` 里没有 renderer ⇒ `JavaLauncher` 侧
    //   `[PLProfiles resolveKeyForCurrentProfile:@"renderer"]` 拿到 nil ⇒
    //   `AMETHYST_METAL` 不置位 ⇒ 日志
    //     [MetallumAgent] non-Metal renderer: … (render patches disabled)
    //   ⇒ 26.2 即使 JVM 起来也永远不出画面（而且看起来像渲染器坏了）。
    //
    //   ★为什么写进 profile 而不是靠环境变量★：`AMETHYST_RENDERER` 只是缓存，
    //   JavaLauncher 会用自己的解析结果**覆盖**它；profile 才是那份唯一真相。
    if (_resolvedRenderer.length > 0) {
        profile[kKeyRenderer] = _resolvedRenderer;
    }

    // ③ javaVersion：有确定答案就写成字符串，让上游 `resolveKey` 命中 profile 层。
    //    未知（"0" 且是 builtin 默认）就不写 —— 写 "0" 等于伪造一个"显式指定"。
    if (_resolvedJavaVersion.length > 0 && _catalogJavaMajor > 0) {
        profile[kKeyJavaVersion] = _resolvedJavaVersion;
    }

    // ④ serverIp：空表示"不自动进服"，与上游 `serverIpForProfile` 返回 @"" 的语义一致。
    if (_serverIP.length > 0) profile[kKeyServerIP] = _serverIP;

    return [profile copy];
}

#pragma mark - 只读属性

- (NSArray<NSString *> *)errors   { return [_errors copy]; }
- (NSArray<NSString *> *)warnings { return [_warnings copy]; }
- (NSDictionary<NSString *, NSNumber *> *)valueSources { return [_sources copy]; }
- (BOOL)isUsable { return _errors.count == 0; }

- (NSString *)criterionLine {
    NSString *javaSrc = [self sourceName:_sources[kKeyJavaVersion]];
    return [NSString stringWithFormat:
            @"[POJAV-PROFILE] name=%@ version=%@ mc=%ld lwjgl=%@ java=%@ src(javaVersion)=%@"
            @" usable=%d warn=%lu",
            _selectedProfileName,
            _versionID ?: @"(nil)",
            (long)_mcMajor,
            _lwjglVersion,
            _resolvedJavaVersion,
            javaSrc,
            self.isUsable ? 1 : 0,
            (unsigned long)_warnings.count];
}

- (NSString *)sourceName:(nullable NSNumber *)boxed {
    switch ((PojavProfileValueSource)boxed.integerValue) {
        case PojavProfileValueSourceNone:             return @"none";
        case PojavProfileValueSourceProfile:          return @"profile";
        case PojavProfileValueSourceJavaVersionDict:  return @"profile-dict";
        case PojavProfileValueSourceCaller:           return @"caller";
        case PojavProfileValueSourceSettings:         return @"settings";
        case PojavProfileValueSourceCatalog:          return @"catalog";
        case PojavProfileValueSourceBuiltinDefault:   return @"default";
    }
    return @"?";
}

#pragma mark - 与上游逐字一致的纯函数

+ (NSInteger)mcMajorFromVersionID:(nullable NSString *)versionID {
    if (![versionID isKindOfClass:[NSString class]] || versionID.length == 0) return 0;

    // ① 先判 1.x：上游顺序如此，`1.12.2-forge` 会先命中这条而返回 1。
    //    ★顺序不能换★：换成先查两位数，`1.12.2` 里的 "12" 不满足「后跟 . 或 w」，
    //    其实也不会误判，但 `26.2` 会被 `1.x` 规则放过 —— 两条规则互不重叠，
    //    顺序只在「同时满足」时有意义，而这只发生在畸形的 `1.26.2` 上。
    //    为了「与上游逐字一致」，顺序照抄。
    NSRegularExpression *legacy = [NSRegularExpression
        regularExpressionWithPattern:@"(?:^|[-_])1\\.\\d" options:0 error:nil];
    if ([legacy firstMatchInString:versionID options:0
                             range:NSMakeRange(0, versionID.length)]) {
        return 1;
    }

    NSRegularExpression *year = [NSRegularExpression
        regularExpressionWithPattern:@"(?:^|[-_])(\\d{2})(?=[.w])" options:0 error:nil];
    NSTextCheckingResult *m = [year firstMatchInString:versionID options:0
                                                 range:NSMakeRange(0, versionID.length)];
    if (m && m.numberOfRanges >= 2) {
        return [[versionID substringWithRange:[m rangeAtIndex:1]] integerValue];
    }
    return 0;
}

+ (NSString *)lwjglVersionForProfileValue:(nullable NSString *)profileValue
                              mcVersionID:(nullable NSString *)mcVersionID {
    if ([profileValue isEqualToString:@"333"] || [profileValue isEqualToString:@"341"]) {
        return profileValue;
    }
    // 26.x 起窗口/输入从 GLFW 迁到 SDL3，只有 3.4.1 带真 SDL3 绑定（上游注释原文）。
    return [self mcMajorFromVersionID:mcVersionID] >= 26 ? @"341" : @"333";
}

@end
