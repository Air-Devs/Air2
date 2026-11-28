//
//  A2IsolationMatrix.h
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
//  版本隔离矩阵 —— 13 类可隔离项 + 4 个预设档位 + 全局默认 / 实例覆盖。
//
//  语义（对齐 PCL2 口径，见 SPEC-gamedir-isolation §2/§3）：
//
//    【开隔离的某一类】<游戏文件夹>/versions/<版本id>/<类别>
//    【不开隔离】        <游戏文件夹>/<类别>            （顶层共享）
//
//  「隔离」判定是逐类的：一个版本里可以只有存档隔离、其余共享。
//  只要有任何一类隔离（或用户加了额外目录），该版本的游戏工作目录就是
//  versions/<版本id>/ —— 因为 MC 自己会把数据写进 --gameDir；未隔离的类别
//  由 A2GamePath 在版本目录里建**指向游戏根目录的软链接**来共享（只改路径，
//  不搬用户文件）。
//
//  两个层级：
//    全局默认（A2Settings：isolationPreset / isolationCategories）
//    实例覆盖（{版本目录}/.air_version/config.json：isolationPreset /
//              isolationCategories / isolationExtraDirs）
//  实例档位 = -1 表示「跟随全局」；实例逐项开关在上面再叠一层覆盖。
//
//  默认值：全新安装 = 档位 0（完全共享）；老用户从旧的三档
//  （关闭 / 仅 Mod / 全部）迁移 —— 关闭→0、全部→3、仅 Mod→自定义{mods}。
//  为什么不为新用户默认档位 3：老安装的 saves/mods 都在游戏根目录，突然隔离
//  会让用户以为存档丢了；迁移只改路径解析、不搬文件（SPEC §6）。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 可隔离类别（13 类）。顺序即设置页里的显示顺序。
typedef NS_ENUM(NSInteger, A2IsolationCategory) {
    A2IsolationCategorySaves = 0,      ///< 存档                      saves/
    A2IsolationCategoryShaderpacks,    ///< 光影包                    shaderpacks/
    A2IsolationCategoryDatapacks,      ///< 数据包                    datapacks/
    A2IsolationCategoryConfig,         ///< 配置                      config/
    A2IsolationCategoryMods,           ///< 模组                      mods/
    A2IsolationCategoryModData,        ///< 模组生成目录（.mixin.out 等）
    A2IsolationCategoryResourcepacks,  ///< 资源包                    resourcepacks/
    A2IsolationCategoryServersDat,     ///< 服务器列表                servers.dat
    A2IsolationCategoryOptionsTxt,     ///< 游戏选项                  options.txt
    A2IsolationCategoryLogs,           ///< 日志与崩溃报告            logs/ + crash-reports/
    A2IsolationCategoryScreenshots,    ///< 截图                      screenshots/
    A2IsolationCategoryStats,          ///< 统计与进度                stats/ + advancements/
    A2IsolationCategoryBackups,        ///< 备份                      backups/
    A2IsolationCategoryCount,
};

/// 预设档位。0–3 是固定组合，4 由逐项开关决定。
typedef NS_ENUM(NSInteger, A2IsolationPreset) {
    A2IsolationPresetShared = 0,   ///< 完全共享
    A2IsolationPresetLight,        ///< 轻隔离：存档 + 选项 + 日志
    A2IsolationPresetStandard,     ///< 标准：+ 配置 / 光影包 / 资源包 / 数据包
    A2IsolationPresetFull,         ///< 完全（推荐）：+ 模组 / 模组目录 / 统计 / 截图 / 备份
    A2IsolationPresetCustom,       ///< 自定义：逐项勾选
};

/// 「跟随全局」的哨兵值（只用于实例档位）。
FOUNDATION_EXPORT const NSInteger A2IsolationPresetFollowGlobal;

/// 落盘 / 配置用的稳定 key（与显示名解耦，改了显示名不影响已存配置）。
FOUNDATION_EXPORT NSString *A2IsolationCategoryKey(A2IsolationCategory category);
/// 中文显示名（设置页用）。
FOUNDATION_EXPORT NSString *A2IsolationCategoryDisplayName(A2IsolationCategory category);
/// 副标题：这一项对应游戏目录下的哪个路径（让用户知道在隔离什么）。
FOUNDATION_EXPORT NSString *A2IsolationCategoryPathHint(A2IsolationCategory category);
/// 该类别的相对子路径（logs 含 crash-reports；stats 含 advancements）。
FOUNDATION_EXPORT NSArray<NSString *> *A2IsolationCategoryRelativePaths(A2IsolationCategory category);
/// 该类别是文件而不是目录（servers.dat / options.txt）。
FOUNDATION_EXPORT BOOL A2IsolationCategoryIsFile(A2IsolationCategory category);

/// 全部 13 类的编号（按显示顺序）。
FOUNDATION_EXPORT NSArray<NSNumber *> *A2IsolationAllCategories(void);

FOUNDATION_EXPORT NSString *A2IsolationPresetDisplayName(A2IsolationPreset preset);
FOUNDATION_EXPORT NSString *A2IsolationPresetSummary(A2IsolationPreset preset);
/// 预设包含的类别；自定义返回空集合（由逐项开关决定）。
FOUNDATION_EXPORT NSSet<NSNumber *> *A2IsolationCategoriesForPreset(A2IsolationPreset preset);

/// 把一个整数收敛成合法档位（脏数据回落到「完全共享」）。
FOUNDATION_EXPORT A2IsolationPreset A2IsolationPresetFromInteger(NSInteger value);

/// 额外目录名校验（单段、非 . / ..、不以 . 开头、不含 / 与 \）。
FOUNDATION_EXPORT BOOL A2IsolationValidExtraDirectoryName(NSString *name);

#pragma mark - 生效计划

/**
 * 一个版本（或全局默认）实际生效的隔离计划 —— 只读快照。
 *
 * 由「实例档位 + 实例逐项覆盖 + 全局档位 + 全局逐项 + 额外目录」解析出来，
 * 路径解析只认这个对象，不再各处自己算一遍。
 */
@interface A2IsolationPlan : NSObject

/// 生效档位（实例覆盖了就是实例的，否则是全局的）。
@property (nonatomic, assign, readonly) A2IsolationPreset preset;
/// "实例" / "全局" —— 界面与日志用来说明这个计划从哪来。
@property (nonatomic, copy, readonly) NSString *presetSource;
/// 额外隔离目录（用户在实例里自由填的相对目录名）。
@property (nonatomic, copy, readonly) NSArray<NSString *> *extraDirectories;

- (BOOL)isolatesCategory:(A2IsolationCategory)category;

/// 有任何一类（或额外目录）隔离 ⇒ 版本目录就是游戏工作目录。
@property (nonatomic, readonly) BOOL hasAnyIsolation;
@property (nonatomic, readonly) NSUInteger isolatedCategoryCount;

/// 一行摘要：如 "标准隔离 · 隔离 8/13 类"。
- (NSString *)summaryText;

/**
 * 解析计划。
 * @param instancePreset 实例档位；A2IsolationPresetFollowGlobal(-1) = 跟随全局
 * @param overrides      实例逐项覆盖 key→@(BOOL)；nil/空表示不覆盖
 * @param globalPreset   全局档位
 * @param globalMap      全局逐项开关（仅全局档位=自定义时作准）
 * @param extras         实例额外目录（已校验的）
 */
+ (instancetype)planWithInstancePreset:(NSInteger)instancePreset
                            overrides:(nullable NSDictionary<NSString *, NSNumber *> *)overrides
                         globalPreset:(A2IsolationPreset)globalPreset
                            globalMap:(nullable NSDictionary<NSString *, NSNumber *> *)globalMap
                               extras:(nullable NSArray<NSString *> *)extras;

@end

#pragma mark - 全局默认

/// 全局默认档位与其逐项开关的唯一读写点（落盘在 Documents/config.json）。
@interface A2IsolationMatrix : NSObject

+ (instancetype)shared;

/// 全局默认档位。写入非自定义档位时会把逐项开关重置成该档位的组合。
@property (nonatomic, assign) A2IsolationPreset globalPreset;

/// 全局默认里某一类是否隔离。
- (BOOL)globalIsolatesCategory:(A2IsolationCategory)category;
/// 逐项改全局开关；档位不是「自定义」时自动切成「自定义」（否则改了不生效）。
- (void)setGlobalIsolates:(BOOL)isolates forCategory:(A2IsolationCategory)category;

/// 全局逐项开关快照（key→@(BOOL)）。
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSNumber *> *globalCategoryOverrides;

/// 全局生效计划（实例「跟随全局」时用的就是它）。
@property (nonatomic, strong, readonly) A2IsolationPlan *globalPlan;

/// 按版本配置解析生效计划（版本页 / 路径解析共用的唯一入口）。
+ (A2IsolationPlan *)planForInstancePreset:(NSInteger)instancePreset
                                 overrides:(nullable NSDictionary<NSString *, NSNumber *> *)overrides
                                    extras:(nullable NSArray<NSString *> *)extras;

@end

NS_ASSUME_NONNULL_END
