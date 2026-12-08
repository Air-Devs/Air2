//
//  A2Settings.h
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
//  全局设置注册表 —— 启动器设置存 Documents/config.json，唯一读写点。
//
//  为什么需要：
//    设置曾散在各处的裸 key 里，每加一个设置要改多处，
//    且默认值/类型无人收敛（ZL2 用 AllSettings + SettingsRegistry 收敛了
//    同一问题，这里学它的设计决策，用 ObjC 重写，不照抄实现）。
//
//  约束：
//    · 只 import Foundation，保持 Core 不依赖 UIKit（CI 会查）。
//    · 只存 Foundation 类型，不 import Addons 头文件，避免
//      Settings ↔ Addons 循环依赖；枚举以 NSInteger 传递，调用方转换。
//    · Key 与旧实现完全一致，老用户升级不丢值。
//

#import <Foundation/Foundation.h>

#import "A2LaunchMemory.h"   // Utils 叶子层 —— 内存档位的枚举（A2LaunchMemoryMode）唯一来源

NS_ASSUME_NONNULL_BEGIN

/// 设置变更通知。userInfo 带 A2SettingsChangedKeyKey = 变更的 key。
FOUNDATION_EXPORT NSNotificationName const A2SettingsDidChangeNotification;
FOUNDATION_EXPORT NSString *const A2SettingsChangedKeyKey;

/// `updateObjectValue:forKey:error:` 的错误域与码。
FOUNDATION_EXPORT NSErrorDomain const A2SettingsValueErrorDomain;

typedef NS_ERROR_ENUM(A2SettingsValueErrorDomain, A2SettingsValueError) {
    /// key 为空串 —— 空字符串作为 JSON 键虽然合法，但调用方一定是搞错了。
    A2SettingsValueErrorInvalidKey = 1,
    /// 值里有进不了 JSON 的东西；userInfo 带出第一处路径（`profiles.0.icon`）。
    A2SettingsValueErrorNotJSONSafe = 2,
};

/// 错误 userInfo 里「第一处不合法路径」的键。
FOUNDATION_EXPORT NSString *const A2SettingsValueErrorPathKey;

/// 全部托管 key（与历史 key 一致，保证迁移无损）。
/// A2SettingsKeyVersionIsolation 是旧的布尔开关，仅用于迁移，不再写入新值。
FOUNDATION_EXPORT NSString *const A2SettingsKeyVersionIsolation;
FOUNDATION_EXPORT NSString *const A2SettingsKeyVersionIsolationMode;
FOUNDATION_EXPORT NSString *const A2SettingsKeySkipIntegrityCheck;
FOUNDATION_EXPORT NSString *const A2SettingsKeyRAMAllocationMB;
FOUNDATION_EXPORT NSString *const A2SettingsKeyMemoryMode;
FOUNDATION_EXPORT NSString *const A2SettingsKeyRenderer;
FOUNDATION_EXPORT NSString *const A2SettingsKeyPreferredContentPlatform;
FOUNDATION_EXPORT NSString *const A2SettingsKeyMirrorPriority;
FOUNDATION_EXPORT NSString *const A2SettingsKeyMirrorEnabled;
FOUNDATION_EXPORT NSString *const A2SettingsKeyCurrentAccountID;
FOUNDATION_EXPORT NSString *const A2SettingsKeyCurrentVersionName;
FOUNDATION_EXPORT NSString *const A2SettingsKeyAutoLogin;
/// 游戏根目录（用户选定的那个）。缺省时由 A2GamePath.defaultGameHome 给 Documents/minecraft。
FOUNDATION_EXPORT NSString *const A2SettingsKeyGameHome;
/// 已添加过的游戏目录列表（NSString 数组，最近的在前）—— 版本管理左栏用它渲染可切换项。
FOUNDATION_EXPORT NSString *const A2SettingsKeyGameHomes;
/// 上一条对应的安全作用域书签（path → base64 字典）。目录在沙盒外时必须靠它拿访问权。
FOUNDATION_EXPORT NSString *const A2SettingsKeyGameHomeBookmarks;
/// 隔离矩阵的全局默认档位（0 完全共享 / 1 轻隔离 / 2 标准 / 3 完全 / 4 自定义）。
/// 取值对应 A2IsolationPreset（Path 层），此层只存 NSInteger 不 import。
FOUNDATION_EXPORT NSString *const A2SettingsKeyIsolationPreset;
/// 隔离矩阵的全局逐项开关（categoryKey → @(BOOL)）；档位为 4 时作准。
FOUNDATION_EXPORT NSString *const A2SettingsKeyIsolationCategories;

/// 内容平台取值（对应 A2ContentPlatform，存 NSInteger 避免跨层 import）。
static const NSInteger A2SettingsPlatformModrinth = 0;
static const NSInteger A2SettingsPlatformCurseForge = 1;

/// 镜像优先级取值（对应 A2MirrorPriority）。
static const NSInteger A2SettingsMirrorOfficialFirst = 0;
static const NSInteger A2SettingsMirrorFirst = 1;

/// RAM 下限（对应 ZL2 ramAllocation min = 256，避免配出开不了的值）。
static const NSInteger A2SettingsMinRAMMB = 256;

@interface A2Settings : NSObject

+ (instancetype)shared;

/// 重读 config.json（文件被外部改动后同步内存值）。
- (void)reloadAll;

/// 清掉全部托管 key，回到默认值（注销/恢复默认用）。
- (void)resetAllToDefaults;

/// 读布尔设置（缺 key 或类型不符时返回 def）。允许读未登记 key（如联机用 terracottaEnabled）。
/// 与内部私有 helper `boolForKey:defaultValue:` 同语义，对外暴露短名以匹配调用方。
- (BOOL)boolForKey:(NSString *)key default:(BOOL)def;

/// 写布尔设置（写穿透到 config.json 并 post A2SettingsDidChangeNotification）。
- (void)setBool:(BOOL)value forKey:(NSString *)key;

/// 通用数值 / 字符串读写（主页卡片统一外观这类未登记 key 用）。
- (double)doubleForKey:(NSString *)key default:(double)def;
- (void)setDouble:(double)value forKey:(NSString *)key;
- (nullable NSString *)stringForKey:(NSString *)key;
- (void)setString:(nullable NSString *)value forKey:(NSString *)key;

/// ★万能对象读写（给「需要一个 get/set 的适配层」用，例如 Pojav 的 PLPreferences 壳）★
///
/// 为什么不直接公开内部那个 `objectForKey:` / `setObject:forKey:`：
/// 那两个不做类型检查，而 `saveStoreLocked` 的失败方式是
/// `dataWithJSONObject:` 返回 nil → `if (data)` 直接跳过写盘 ——
/// **只要有一个值进不了 JSON，整次保存都静默丢失**（不是只丢那一个键）。
/// 用户看到的是「改了设置，重启又变回去」，日志里什么都没有。
///
/// 所以对外这层必须「先验后写」：不安全就返回 NO 并说明是哪一层，
/// 绝不把不合法值放进 store 里，让它在写盘时才炸（那时已经晚了）。
///
/// 安全类型见 `A2SettingsValue`：NSString / NSNumber（非 NaN/Inf）/ NSNull /
/// NSArray / NSDictionary（键为字符串），可嵌套。
- (nullable id)objectValueForKey:(NSString *)key;

/// 写入一个对象。`value == nil` 表示删除该键。
/// 返回 NO 时 `error` 给出原因（`A2SettingsValueErrorDomain`），store 不被修改。
///
/// ★不叫 `setObjectValue:`★：以 `set` 开头的方法按 Cocoa 约定必须返回 void
/// （`lint_structure.sh` 第 7 段会拦），而这里要返回「有没有写进去」。
- (BOOL)updateObjectValue:(nullable id)value
                   forKey:(NSString *)key
                    error:(NSError *_Nullable *_Nullable)error;

/// ★隔离矩阵：全局默认档位★（取值对应 A2IsolationPreset：0 完全共享 … 4 自定义）。
/// 缺 key 时按旧的三档 key（A2SettingsKeyVersionIsolationMode / 更老的布尔）迁移：
///   关闭 → 0；全部 → 3；仅 Mod（旧默认）→ 4（自定义，仅 mods 隔离）。
/// 迁移只影响「今后写到哪里」，不搬动任何已存在的文件。
@property (nonatomic, assign) NSInteger isolationPreset;

/// ★隔离矩阵：全局逐项开关★（categoryKey → @(BOOL)，只写「开」的项）。
/// 档位不是 4（自定义）时由档位推导，此属性仅作自定义档的依据。
@property (nonatomic, copy) NSDictionary<NSString *, NSNumber *> *isolationCategories;

/// 全局跳过完整性检查。默认 NO。
@property (nonatomic, assign) BOOL skipIntegrityCheck;

/// 全局内存分配（MB）。默认 2048，写入时钳到 >= 256。
/// ★它是「手动档」的堆上限★；自动档下不参与取值（见 memoryMode）。
@property (nonatomic, assign) NSInteger ramAllocationMB;

/// 内存档位（自动/手动）。默认「自动」—— 按设备可用内存动态定 `-Xmx`（见 A2LaunchMemory）。
/// 手动档用 `ramAllocationMB`，但仍受设备安全顶钳制。
@property (nonatomic, assign) A2LaunchMemoryMode memoryMode;

/// 全局渲染器标识。默认 nil（未选择）。
@property (nonatomic, copy, nullable) NSString *renderer;

/// 首选资源平台（见上方取值常量）。默认 Modrinth。
@property (nonatomic, assign) NSInteger preferredContentPlatform;

/// 镜像优先级（见上方取值常量）。默认镜像优先 ——
/// 「默认国内才启用」由 A2MirrorResolver 的大陆判定兜底，
/// 海外时镜像链整体不生效，故默认镜像优先对海外无副作用。
@property (nonatomic, assign) NSInteger mirrorPriority;

/// 是否允许镜像（★一键关闭的开关★）。默认 YES。
/// 真正生效还要同时满足「大陆时区」（见 A2MirrorResolver），二者取与。
/// 关掉的入口有两个（写的是同一个 key）：
///   · 设置页 → 「使用国内镜像加速」开关；
///   · 偏好键 `A2MirrorEnabled`（存 Documents/config.json）。
@property (nonatomic, assign) BOOL mirrorEnabled;

/// 当前账号 uniqueID。默认 nil。
@property (nonatomic, copy, nullable) NSString *currentAccountID;

/// 当前版本名。默认 nil。
@property (nonatomic, copy, nullable) NSString *currentVersionName;

/// 启动时自动登录（校验/续期当前账号凭据）。默认 YES。
@property (nonatomic, assign) BOOL autoLogin;

#pragma mark 游戏目录

/// 用户选定的游戏根目录；未选过时为 nil（调用方回落到 A2GamePath.defaultGameHome）。
/// 写入只走 A2GamePath.setGameHome:bookmark:error: —— 它还会校验目录、维护列表与书签。
@property (nonatomic, copy, nullable) NSString *gameHome;
/// 已添加过的游戏目录（最近的在前）。至少包含当前目录；未设置过为空数组。
@property (nonatomic, copy) NSArray<NSString *> *gameHomes;

/// 某个游戏目录的安全作用域书签（沙盒内目录返回 nil）。
/// 按目录记：外部目录不止一个，切走再切回时仍要拿得到访问权。
- (nullable NSData *)bookmarkForGameHome:(NSString *)path;
- (void)setBookmark:(nullable NSData *)bookmark forGameHome:(NSString *)path;

@end

NS_ASSUME_NONNULL_END
