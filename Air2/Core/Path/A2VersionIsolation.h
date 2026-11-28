//
//  A2VersionIsolation.h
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
//  版本隔离 —— 三档，语义对齐 PCL2 / HMCL 的三档模型。
//
//  三档（设置页选一个，作为全局档位）：
//
//    关闭   gameDir = 游戏根目录          mods = {根}/mods
//    仅 Mod gameDir = 游戏根目录          mods = versions/{版本名}/mods
//          只作用于「能装模组的版本」（装了 Fabric / Quilt / LegacyFabric /
//          Forge / NeoForge 的版本）；原版与仅装 OptiFine 的版本不隔离。
//          生效版本的根目录 mods 会被换成指向版本 mods 的符号链接，
//          这样游戏读 {根}/mods 时实际读到的是该版本的模组。
//    全部   gameDir = versions/{版本名}   mods = versions/{版本名}/mods
//          所有版本都隔离，存档、资源包、光影、截图等一并搬进版本目录。
//
//  libraries 与 assets 始终共用，不随档位变化。
//
//  注意：本层只按「传入的隔离计划」解析路径，不判断版本能否装模组、也不读设置。
//  生效计划由 A2IsolationMatrix 解析（实例覆盖 + 全局默认），由 Version 层传进来。
//
//  ★fab22 起★：上面的三档模型已由 A2IsolationMatrix（13 类 × 5 档位，
//  全局默认 + 实例覆盖）取代。本文件保留「版本级配置（.air_version/config.json）」
//  与「路径解析出口（A2GamePath）」，隔离判定统一走 A2IsolationPlan —— 单一真相。

#import <Foundation/Foundation.h>
#import "A2IsolationMatrix.h"

NS_ASSUME_NONNULL_BEGIN

/// 单个模块的覆盖开关状态（用于「跳过完整性检查」这类版本级覆盖项）。
typedef NS_ENUM(NSInteger, A2SettingState) {
    A2SettingStateFollowGlobal = 0,  ///< 跟随全局设置
    A2SettingStateEnable,            ///< 强制开启
    A2SettingStateDisable,           ///< 强制关闭
};

/// 可隔离的模块。
typedef NS_ENUM(NSInteger, A2VersionFolder) {
    A2VersionFolderMods = 0,
    A2VersionFolderResourcePacks,
    A2VersionFolderSaves,
    A2VersionFolderShaderPacks,
    A2VersionFolderScreenshots,
    A2VersionFolderCount
};

FOUNDATION_EXPORT NSString *A2VersionFolderDisplayName(A2VersionFolder folder);

#pragma mark - 版本配置

/**
 * 版本级配置。挂在每个版本上，存在 {版本目录}/.air_version/config.json。
 *
 * 注意：隔离的「默认」是全局的（见 A2Settings.isolationPreset），
 * 这里只放「这个版本自己的」覆盖项（档位 / 逐项开关 / 额外目录）。
 */
@interface A2VersionIsolation : NSObject <NSCopying>

/// 是否跳过游戏完整性检查
@property (nonatomic, assign) A2SettingState skipGameIntegrityCheck;
/// 是否置顶
@property (nonatomic, assign, getter=isPinned) BOOL pinned;
/// 内存分配（MB），-1 表示跟随全局
@property (nonatomic, assign) NSInteger ramAllocation;

// ---- ★隔离矩阵：实例覆盖★ ----
/// 实例隔离档位（A2IsolationPreset）；A2IsolationPresetFollowGlobal(-1) = 跟随全局。
/// 落盘键：`isolationPreset`。
@property (nonatomic, assign) NSInteger isolationPreset;
/// 实例逐项覆盖（categoryKey → @(BOOL)）；nil/空 = 完全跟随档位。
/// 落盘键：`isolationCategories`。
@property (nonatomic, copy, nullable) NSDictionary<NSString *, NSNumber *> *isolationOverrides;
/// 实例额外隔离目录（相对游戏目录的单段名，用户自由填）。
/// 一经添加即按实例隔离（不随档位联动）。落盘键：`isolationExtraDirs`。
@property (nonatomic, copy, nullable) NSArray<NSString *> *isolationExtraDirs;

// ---- 版本级覆盖项 ----
@property (nonatomic, copy, nullable) NSString *renderer;
/// ★[A2-SFPEW] 「SFPEW 兼容层」开关★（实例级，★默认 NO★）。
/// 语义：在**当前选中的渲染器之上**叠一层固定管线模拟层（SFPEW），启动时让 GL 解析先问它；
/// 只对「自身没有固定管线」的渲染器生效（gl4es / NG-GL4ES / KW / 自研 GL2 层一律不叠加），
/// 且该实例 mods 里已启用 angelica / actinium 时自动不启用（判定全在 A2LaunchSession，
/// 本属性只存用户的选择 —— ★判定不改写它★）。
/// 落盘键：`sfpewCompatLayer`（`{版本目录}/.air_version/config.json`）。
@property (nonatomic, assign) BOOL sfpewCompatLayer;

/// ★[A2-GL2] 「自研固定管线层」开关★（实例级；`Set=NO` 表示没设置过 ⇒ 按版本自动）。
/// 语义：用我们自己的 GL2 层（JNI 抢占 org.lwjgl.opengl.GL11）接管 glBegin/矩阵栈/立即模式，
///       不依赖第三方 FPE 包装，也不改 `org.lwjgl.opengl.libname`。
/// 自动档：mcMinor ≤ 12 默认开；1.13–1.16 需手动打开（逐版本验证后再考虑放开）。
/// 落盘键：`gl2FixedPipeline` / `gl2FixedPipelineSet`（`{版本目录}/.air_version/config.json`）。
@property (nonatomic, assign) BOOL gl2FixedPipeline;
@property (nonatomic, assign) BOOL gl2FixedPipelineSet;
@property (nonatomic, copy, nullable) NSString *driver;
@property (nonatomic, copy, nullable) NSString *javaRuntime;
@property (nonatomic, copy, nullable) NSString *jvmArgs;
@property (nonatomic, copy, nullable) NSString *gameArgs;
@property (nonatomic, copy, nullable) NSString *controlLayout;
@property (nonatomic, copy, nullable) NSString *serverIp;
@property (nonatomic, copy, nullable) NSString *versionSummary;

/// 把 SettingState 解析为布尔值（FOLLOW_GLOBAL 时取 global）
+ (BOOL)resolveState:(A2SettingState)state globalValue:(BOOL)global;

/// 是否跳过完整性检查
- (BOOL)shouldSkipIntegrityCheckWithGlobal:(BOOL)globalSkip;

+ (instancetype)fromDictionary:(NSDictionary *)dict;
- (NSDictionary *)toDictionary;

@end

#pragma mark - 路径解析

/**
 * 路径解析器 —— 所有游戏路径的唯一出口。
 *
 * 硬性约束：业务代码禁止手写 [NSString stringWithFormat:@"%@/versions/..."]。
 */
@interface A2GamePath : NSObject

@property (nonatomic, copy, readonly) NSString *gameHome;

+ (instancetype)pathWithGameHome:(NSString *)gameHome;

/// 默认游戏根目录（Documents/minecraft），与 A2VersionManager 一致。
/// 用户在「版本管理」里换过目录时返回那个目录 —— 下载落点 / 清单 / 收藏 / 版本扫描
/// 全部读这一处，换目录才会整体生效，而不是只有版本列表换了。
+ (NSString *)defaultGameHome;

/// 当前游戏目录的显示名（最后一级目录名，如 minecraft、我的整合包）。
/// 界面上展示目录名而不是整条长路径。
+ (NSString *)gameHomeDisplayName;

/// 切换游戏根目录。
/// @param path     目标目录，必须已存在且可写；不满足时返回 NO 并给出原因。
/// @param bookmark 目录的安全作用域书签（沙盒内目录可传 nil）。
/// 写入 A2Settings（当前目录 / 已知目录列表 / 书签）。
+ (BOOL)setGameHome:(NSString *)path bookmark:(nullable NSData *)bookmark error:(NSError **)error;

/// 恢复上次选定目录的安全作用域访问权。启动最早期调用一次，进程内一直持有。
+ (void)restoreGameHomeAccess;

- (NSString *)versionsHome;
- (NSString *)librariesHome;
- (NSString *)assetsHome;
/// 游戏文件夹顶层的 shaderpacks（未隔离时的共享落点；光影包搜索链第 ② 层）。
- (NSString *)shaderpacksHome;
- (NSString *)versionPath:(NSString *)versionName;
- (NSString *)versionJSONPath:(NSString *)versionName;
- (NSString *)versionJarPath:(NSString *)versionName;
- (NSString *)launcherDataPath:(NSString *)versionName;
- (NSString *)versionIconPath:(NSString *)versionName;

/// 下载落盘目标：gameHome/<subdir>/<fileName>，按需建好子目录。
/// 失败返回 nil（目录建不出，后续写必失败，早报比晚报好）。
- (nullable NSString *)downloadDestinationInSubdir:(NSString *)subdir
                                          fileName:(NSString *)fileName
                                             error:(NSError **)error;

/// 该版本实际使用的游戏目录。plan 为调用方算好的「生效隔离计划」。
///   计划里任一类（或额外目录）隔离 → versions/{版本名}（未隔离的类别由软链接共享）
///   完全共享                      → 游戏根目录
- (NSString *)gameDirectoryForVersion:(NSString *)versionName
                                 plan:(A2IsolationPlan *)plan;

/// 某个可隔离类别的实际路径（隔离 ⇒ 版本目录下；否则 ⇒ 游戏根目录下）。
/// servers.dat / options.txt 返回文件路径，其余返回目录路径。
- (NSString *)pathForCategory:(A2IsolationCategory)category
                  versionName:(NSString *)versionName
                         plan:(A2IsolationPlan *)plan;

/// 按计划建好该版本需要的目录，并为「不隔离」的类别在版本目录里建/修
/// 指向游戏根目录的软链接（只改路径解析，不搬任何用户文件）。
/// 已有同名真实目录时不覆盖、不删除 —— 保留原状并记一行日志。
- (void)prepareDirectoriesForVersion:(NSString *)versionName plan:(A2IsolationPlan *)plan;

/// 光影包三级搜索链（SPEC §4）：
///   ① versions/{版本名}/shaderpacks（该类别隔离时）
///   ② {游戏根}/shaderpacks
///   ③ Documents/minecraft/shaderpacks（全局回落，兼容旧口径）
- (NSArray<NSString *> *)shaderpackSearchDirectoriesForVersion:(NSString *)versionName
                                                          plan:(A2IsolationPlan *)plan;

@end

NS_ASSUME_NONNULL_END
