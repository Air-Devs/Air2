//
//  A2Settings.m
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
//  见头文件注释：收敛散落的设置 key，不新增任何外部依赖。
//  存储在 Documents/config.json（JSON 字典，key 与历史 UserDefaults 同名，
//  老用户首次启动一次性迁入，不丢值）。通知在写入线程直接 post，
//  UI 侧收到后自行切主线程（与 ThemeManager 一致）。
//

#import "A2Settings.h"
#import "A2SettingsValue.h"

NSNotificationName const A2SettingsDidChangeNotification = @"A2SettingsDidChangeNotification";
NSString *const A2SettingsChangedKeyKey = @"key";

NSErrorDomain const A2SettingsValueErrorDomain = @"A2SettingsValueErrorDomain";
NSString *const A2SettingsValueErrorPathKey = @"path";

NSString *const A2SettingsKeyVersionIsolation = @"A2GlobalVersionIsolation";
NSString *const A2SettingsKeyVersionIsolationMode = @"A2VersionIsolationMode";
NSString *const A2SettingsKeySkipIntegrityCheck = @"A2GlobalSkipIntegrityCheck";
NSString *const A2SettingsKeyRAMAllocationMB = @"A2GlobalRAM";
NSString *const A2SettingsKeyMemoryMode = @"A2GlobalRAMMode";
NSString *const A2SettingsKeyRenderer = @"A2GlobalRenderer";
NSString *const A2SettingsKeyPreferredContentPlatform = @"A2PreferredContentPlatform";
NSString *const A2SettingsKeyMirrorPriority = @"A2MirrorPriority";
NSString *const A2SettingsKeyMirrorEnabled = @"A2MirrorEnabled";
NSString *const A2SettingsKeyCurrentAccountID = @"A2CurrentAccountID";
NSString *const A2SettingsKeyCurrentVersionName = @"A2CurrentVersionName";
NSString *const A2SettingsKeyAutoLogin = @"A2AutoLogin";
NSString *const A2SettingsKeyGameHome = @"A2GameHome";
NSString *const A2SettingsKeyGameHomes = @"A2GameHomes";
NSString *const A2SettingsKeyGameHomeBookmarks = @"A2GameHomeBookmarks";
NSString *const A2SettingsKeyIsolationPreset = @"A2IsolationPreset";
NSString *const A2SettingsKeyIsolationCategories = @"A2IsolationCategories";

/// 托管 key 全集（读写与迁移共用，增减设置只改这一处）。
static NSArray<NSString *> *A2SettingsAllKeys(void) {
    return @[
        A2SettingsKeyVersionIsolation,
        A2SettingsKeyVersionIsolationMode,
        A2SettingsKeySkipIntegrityCheck,
        A2SettingsKeyRAMAllocationMB,
        A2SettingsKeyMemoryMode,
        A2SettingsKeyRenderer,
        A2SettingsKeyPreferredContentPlatform,
        A2SettingsKeyMirrorPriority,
        A2SettingsKeyMirrorEnabled,
        A2SettingsKeyCurrentAccountID,
        A2SettingsKeyCurrentVersionName,
        A2SettingsKeyAutoLogin,
        A2SettingsKeyGameHome,
        A2SettingsKeyGameHomes,
        A2SettingsKeyGameHomeBookmarks,
        A2SettingsKeyIsolationPreset,
        A2SettingsKeyIsolationCategories,
    ];
}

@interface A2Settings ()
/// 内存镜像（文件内容的 authoritative copy，读写串行化）。
@property (nonatomic, strong) NSMutableDictionary<NSString *, id> *store;
@end

@implementation A2Settings

+ (instancetype)shared {
    static A2Settings *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[A2Settings alloc] init];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    @synchronized (self) {
        _store = [[self loadStore] mutableCopy] ?: [NSMutableDictionary dictionary];
    }
    [self reloadAll];
    return self;
}

#pragma mark - 文件（唯一出口）

+ (NSString *)configPath {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                        NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:@"config.json"];
}

// 读文件；文件不存在则从 UserDefaults 一次性迁入（老用户不丢值），
// 迁完即落盘，下次不再读 UserDefaults。
- (NSDictionary<NSString *, id> *)loadStore {
    NSString *path = [A2Settings configPath];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data) {
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([json isKindOfClass:NSDictionary.class]) return json;
        // 坏文件不崩：改名备份后从空开始，避免每次读写都失败。
        NSString *broken = [path stringByAppendingString:@".broken"];
        [NSFileManager.defaultManager removeItemAtPath:broken error:nil];
        [NSFileManager.defaultManager moveItemAtPath:path toPath:broken error:nil];
    }
    NSMutableDictionary<NSString *, id> *migrated = [NSMutableDictionary dictionary];
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    for (NSString *k in A2SettingsAllKeys()) {
        id v = [d objectForKey:k];
        if (v) migrated[k] = v;
    }
    if (migrated.count > 0) {
        NSData *out = [NSJSONSerialization dataWithJSONObject:migrated options:0 error:nil];
        if (out) [out writeToFile:path atomically:YES];
    }
    return migrated;
}

// 调用方需已持有 @synchronized(self)。
- (void)saveStoreLocked {
    NSData *data = [NSJSONSerialization dataWithJSONObject:_store options:0 error:nil];
    if (data) [data writeToFile:[A2Settings configPath] atomically:YES];
}

- (void)reloadAll {
    // 直接读底层，让内存值与磁盘一致；触发 KVO 式的全量刷新由调用方决定，
    // 这里不 post 通知，避免初始化时刷屏。
    // 隔离矩阵的两项没有 ivar 镜像（getter 每次从 store 解析，内含旧档位迁移）。
    _skipIntegrityCheck = [self boolForKey:A2SettingsKeySkipIntegrityCheck defaultValue:NO];
    _ramAllocationMB = [self ramFromStore];
    _memoryMode = [self memoryModeFromStore];
    _renderer = [self stringForKey:A2SettingsKeyRenderer];
    _preferredContentPlatform = [self integerForKey:A2SettingsKeyPreferredContentPlatform
                                      defaultValue:A2SettingsPlatformModrinth];
    // 默认「镜像优先」：国内镜像的收益来自「默认就走镜像」，
    // 配成官方优先等于镜像只在官方失败后才用上 —— 那对提速没有意义。
    // 不在大陆时镜像链整体不生效（见 A2MirrorResolver），故默认值对海外无副作用。
    _mirrorPriority = [self integerForKey:A2SettingsKeyMirrorPriority
                             defaultValue:A2SettingsMirrorFirst];
    _mirrorEnabled = [self boolForKey:A2SettingsKeyMirrorEnabled defaultValue:YES];
    _currentAccountID = [self stringForKey:A2SettingsKeyCurrentAccountID];
    _currentVersionName = [self stringForKey:A2SettingsKeyCurrentVersionName];
    _autoLogin = [self boolForKey:A2SettingsKeyAutoLogin defaultValue:YES];
    _gameHome = [self stringForKey:A2SettingsKeyGameHome];

}

- (void)resetAllToDefaults {
    @synchronized (self) {
        [_store removeAllObjects];
        [self saveStoreLocked];
    }
    [self reloadAll];
    [[NSNotificationCenter defaultCenter] postNotificationName:A2SettingsDidChangeNotification
                                                        object:self
                                                      userInfo:nil];
}

#pragma mark - 取值 helpers（缺 key 或类型不对时给默认值，不崩）

- (id)objectForKey:(NSString *)key {
    @synchronized (self) {
        return _store[key];
    }
}

- (BOOL)boolForKey:(NSString *)key defaultValue:(BOOL)def {
    id v = [self objectForKey:key];
    if ([v isKindOfClass:NSNumber.class]) return [v boolValue];
    return def;
}

/// 对外短名（供 A2MultiplayerViewController 等调用方使用），语义同 boolForKey:defaultValue:。
- (BOOL)boolForKey:(NSString *)key default:(BOOL)def {
    return [self boolForKey:key defaultValue:def];
}

/// 对外布尔写入（等价 setObject:@(value) forKey:），写穿透 config.json + 发变更通知。
- (void)setBool:(BOOL)value forKey:(NSString *)key {
    [self setObject:@(value) forKey:key];
}

- (double)doubleForKey:(NSString *)key default:(double)def {
    id v = [self objectForKey:key];
    if ([v isKindOfClass:NSNumber.class]) return [v doubleValue];
    return def;
}

- (void)setDouble:(double)value forKey:(NSString *)key {
    [self setObject:@(value) forKey:key];
}

- (void)setString:(nullable NSString *)value forKey:(NSString *)key {
    [self setObject:value forKey:key];
}

#pragma mark - 万能对象读写（先验后写）

- (nullable id)objectValueForKey:(NSString *)key {
    if (key.length == 0) return nil;
    return [self objectForKey:key];
}

- (BOOL)updateObjectValue:(nullable id)value
                   forKey:(NSString *)key
                    error:(NSError *_Nullable *_Nullable)error {
    if (key.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:A2SettingsValueErrorDomain
                                        code:A2SettingsValueErrorInvalidKey
                                    userInfo:@{NSLocalizedDescriptionKey:
                                                   @"key 为空：没有键就没法落盘"}];
        }
        return NO;
    }

    // ★先验后写★：不合法就**不进 store**。放进去了再靠 `saveStoreLocked` 的
    //   `if (data)` 兜底，等于让「整次保存丢失」变成一个静默的常态。
    if (value != nil) {
        NSString *badPath = [A2SettingsValue firstUnsafePathInValue:value];
        if (badPath != nil) {
            if (error) {
                *error = [NSError errorWithDomain:A2SettingsValueErrorDomain
                                            code:A2SettingsValueErrorNotJSONSafe
                                        userInfo:@{
                    NSLocalizedDescriptionKey:
                        [NSString stringWithFormat:
                            @"值进不了 config.json（第一处：%@）。"
                            @"放进 store 会让**整次**保存静默失败，所以已拒绝写入。", badPath],
                    A2SettingsValueErrorPathKey: badPath,
                }];
            }
            return NO;
        }
    }

    [self setObject:value forKey:key];
    return YES;
}

- (NSInteger)integerForKey:(NSString *)key defaultValue:(NSInteger)def {
    id v = [self objectForKey:key];
    if ([v isKindOfClass:NSNumber.class]) return [v integerValue];
    return def;
}

- (NSString *)stringForKey:(NSString *)key {
    id v = [self objectForKey:key];
    if ([v isKindOfClass:NSString.class]) return v;
    return nil;
}

- (NSInteger)ramFromStore {
    // 缺省 2048；存在则钳到下限，避免读到 0 导致启动即 OOM 配置。
    id v = [self objectForKey:A2SettingsKeyRAMAllocationMB];
    if (![v isKindOfClass:NSNumber.class]) return 2048;
    return MAX([v integerValue], A2SettingsMinRAMMB);
}

- (A2LaunchMemoryMode)memoryModeFromStore {
    // 缺省「自动」（本设置页新增的默认值）；只认两个合法档位，脏数据回落到「自动」。
    id v = [self objectForKey:A2SettingsKeyMemoryMode];
    if ([v isKindOfClass:NSNumber.class] && [v integerValue] == A2LaunchMemoryModeManual) {
        return A2LaunchMemoryModeManual;
    }
    return A2LaunchMemoryModeAuto;
}

/// 旧的三档隔离档位（0 关闭 / 1 仅 Mod / 2 全部）。
///
/// 只用于把老配置迁移到隔离矩阵：0 → 完全共享、1 → 自定义（仅 mods）、2 → 完全隔离。
/// 返回值是裸整数 —— 枚举在 Path 层（A2IsolationPreset / A2IsolationCategory），本层不 import。
- (NSInteger)isolationModeFromStore {
    // 新 key 优先。脏数据（越界值）回落到「仅 Mod」，避免解析出非法档位。
    id stored = [self objectForKey:A2SettingsKeyVersionIsolationMode];
    if ([stored isKindOfClass:NSNumber.class]) {
        NSInteger v = [stored integerValue];
        return (v == 0 || v == 2) ? v : 1;
    }
    // 老用户迁移：开过隔离的按「全部」处理，其余（含从未设置）按默认「仅 Mod」。
    // 旧布尔 key 在 UserDefaults 时代已随 loadStore 一并迁入，此处读 store 即可。
    id legacy = [self objectForKey:A2SettingsKeyVersionIsolation];
    if ([legacy isKindOfClass:NSNumber.class] && [legacy boolValue]) {
        return 2;
    }
    return 1;
}

- (void)setObject:(id)value forKey:(NSString *)key {
    @synchronized (self) {
        if (value) {
            _store[key] = value;
        } else {
            [_store removeObjectForKey:key];
        }
        [self saveStoreLocked];
    }
    [self notifyKey:key];
}

- (void)notifyKey:(NSString *)key {
    [[NSNotificationCenter defaultCenter] postNotificationName:A2SettingsDidChangeNotification
                                                        object:self
                                                      userInfo:@{A2SettingsChangedKeyKey: key}];
}

#pragma mark - 属性存取（写穿透到 config.json，保证进程重启不丢）

#pragma mark 隔离矩阵（A2IsolationPreset / 逐项开关）

- (NSInteger)isolationPreset {
    id stored = [self objectForKey:A2SettingsKeyIsolationPreset];
    if ([stored isKindOfClass:NSNumber.class]) {
        NSInteger v = [stored integerValue];
        if (v >= 0 && v <= 4) return v;          // 0 完全共享 … 4 自定义
    }
    // 迁移旧的「关闭 / 仅 Mod / 全部」三档（含更老的布尔 key），只改今后写哪里。
    NSInteger legacy = [self isolationModeFromStore];
    if (legacy == 0) return 0;                    // 关闭 → 完全共享
    if (legacy == 2) return 3;                    // 全部 → 完全隔离
    return 4;                                     // 仅 Mod → 自定义（只有 mods 隔离）
}

- (void)setIsolationPreset:(NSInteger)v {
    if (v < 0 || v > 4) v = 0;                    // 脏数据回落到「完全共享」
    [self setObject:@(v) forKey:A2SettingsKeyIsolationPreset];
}

- (NSDictionary<NSString *, NSNumber *> *)isolationCategories {
    id stored = [self objectForKey:A2SettingsKeyIsolationCategories];
    NSMutableDictionary<NSString *, NSNumber *> *out = [NSMutableDictionary dictionary];
    if ([stored isKindOfClass:NSDictionary.class]) {
        for (id key in (NSDictionary *)stored) {
            id value = ((NSDictionary *)stored)[key];
            if (![key isKindOfClass:NSString.class] || ![value isKindOfClass:NSNumber.class]) continue;
            if (!((NSString *)key).length) continue;
            out[key] = @([value boolValue]);
        }
        return out;
    }
    // 旧配置从「仅 Mod」迁过来：只把 mods 保持隔离，其余按共享处理。
    if ([self isolationModeFromStore] == 1) return @{@"mods": @YES};
    return @{};
}

- (void)setIsolationCategories:(NSDictionary<NSString *, NSNumber *> *)map {
    NSMutableDictionary<NSString *, NSNumber *> *clean = [NSMutableDictionary dictionary];
    for (id key in map) {
        id value = map[key];
        if (![key isKindOfClass:NSString.class] || ![value isKindOfClass:NSNumber.class]) continue;
        if (!((NSString *)key).length) continue;
        if ([value boolValue]) clean[key] = @YES;   // 只存「开」，缺项即关
    }
    [self setObject:clean forKey:A2SettingsKeyIsolationCategories];
}

- (void)setSkipIntegrityCheck:(BOOL)v {
    _skipIntegrityCheck = v;
    [self setObject:@(v) forKey:A2SettingsKeySkipIntegrityCheck];
}

- (void)setRamAllocationMB:(NSInteger)v {
    // 钳到下限：ZL2 同款 min = 256，0/负数配下去 JVM 起不来。
    v = MAX(v, A2SettingsMinRAMMB);
    _ramAllocationMB = v;
    [self setObject:@(v) forKey:A2SettingsKeyRAMAllocationMB];
}

- (void)setMemoryMode:(A2LaunchMemoryMode)v {
    // 只接受两个合法档位，脏数据回落到「自动」。
    if (v != A2LaunchMemoryModeManual) v = A2LaunchMemoryModeAuto;
    _memoryMode = v;
    [self setObject:@(v) forKey:A2SettingsKeyMemoryMode];
}

- (void)setRenderer:(NSString *)v {
    _renderer = [v copy];
    [self setObject:v forKey:A2SettingsKeyRenderer];
}

- (void)setPreferredContentPlatform:(NSInteger)v {
    // 只接受两种取值，脏数据回落到 Modrinth，避免越界。
    if (v != A2SettingsPlatformCurseForge) v = A2SettingsPlatformModrinth;
    _preferredContentPlatform = v;
    [self setObject:@(v) forKey:A2SettingsKeyPreferredContentPlatform];
}

- (void)setMirrorPriority:(NSInteger)v {
    if (v != A2SettingsMirrorFirst) v = A2SettingsMirrorOfficialFirst;
    _mirrorPriority = v;
    [self setObject:@(v) forKey:A2SettingsKeyMirrorPriority];
}

- (void)setMirrorEnabled:(BOOL)v {
    _mirrorEnabled = v;
    [self setObject:@(v) forKey:A2SettingsKeyMirrorEnabled];
}

#pragma mark 游戏目录

- (void)setGameHome:(NSString *)gameHome {
    _gameHome = [gameHome copy];
    [self setObject:gameHome forKey:A2SettingsKeyGameHome];
}

/// 只认字符串项：config.json 是外部可改的，混进数字/字典时直接跳过，不让界面拿到脏值。
- (NSArray<NSString *> *)gameHomes {
    id v = [self objectForKey:A2SettingsKeyGameHomes];
    if (![v isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (id item in (NSArray *)v) {
        if ([item isKindOfClass:NSString.class] && [item length] > 0) {
            [out addObject:item];
        }
    }
    return out;
}

- (void)setGameHomes:(NSArray<NSString *> *)gameHomes {
    // 本属性没有 ivar 镜像（getter 直接从 store 解析），写入即落盘。
    [self setObject:(gameHomes ?: @[]) forKey:A2SettingsKeyGameHomes];
}

/// 书签是二进制，config.json 只能存字符串 ⇒ 统一走 base64。
/// 存成 path → base64 的字典：外部目录可能不止一个，切走再切回要靠各自的条目。
- (NSDictionary<NSString *, NSString *> *)bookmarkStore {
    id v = [self objectForKey:A2SettingsKeyGameHomeBookmarks];
    if (![v isKindOfClass:NSDictionary.class]) return @{};
    NSMutableDictionary<NSString *, NSString *> *out = [NSMutableDictionary dictionary];
    for (id key in (NSDictionary *)v) {
        id value = ((NSDictionary *)v)[key];
        if ([key isKindOfClass:NSString.class] && [value isKindOfClass:NSString.class]) {
            out[key] = value;
        }
    }
    return out;
}

- (nullable NSData *)bookmarkForGameHome:(NSString *)path {
    if (path.length == 0) return nil;
    NSString *encoded = self.bookmarkStore[path];
    if (encoded.length == 0) return nil;
    return [[NSData alloc] initWithBase64EncodedString:encoded options:0];
}

- (void)setBookmark:(nullable NSData *)bookmark forGameHome:(NSString *)path {
    if (path.length == 0) return;
    NSMutableDictionary<NSString *, NSString *> *store = [self.bookmarkStore mutableCopy];
    if (bookmark.length > 0) {
        store[path] = [bookmark base64EncodedStringWithOptions:0];
    } else {
        [store removeObjectForKey:path];
    }
    [self setObject:store forKey:A2SettingsKeyGameHomeBookmarks];
}

- (void)setCurrentAccountID:(NSString *)v {
    _currentAccountID = [v copy];
    [self setObject:v forKey:A2SettingsKeyCurrentAccountID];
}

- (void)setCurrentVersionName:(NSString *)v {
    _currentVersionName = [v copy];
    [self setObject:v forKey:A2SettingsKeyCurrentVersionName];
}

- (void)setAutoLogin:(BOOL)v {
    _autoLogin = v;
    [self setObject:@(v) forKey:A2SettingsKeyAutoLogin];
}


@end
