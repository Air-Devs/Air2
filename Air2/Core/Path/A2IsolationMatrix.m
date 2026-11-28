//
//  A2IsolationMatrix.m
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

#import "A2IsolationMatrix.h"
#import "A2Settings.h"
#import "A2Log.h"

const NSInteger A2IsolationPresetFollowGlobal = -1;

#pragma mark - 类别表

NSString *A2IsolationCategoryKey(A2IsolationCategory category) {
    switch (category) {
        case A2IsolationCategorySaves:         return @"saves";
        case A2IsolationCategoryShaderpacks:   return @"shaderpacks";
        case A2IsolationCategoryDatapacks:     return @"datapacks";
        case A2IsolationCategoryConfig:        return @"config";
        case A2IsolationCategoryMods:          return @"mods";
        case A2IsolationCategoryModData:       return @"modData";
        case A2IsolationCategoryResourcepacks: return @"resourcepacks";
        case A2IsolationCategoryServersDat:    return @"serversDat";
        case A2IsolationCategoryOptionsTxt:    return @"optionsTxt";
        case A2IsolationCategoryLogs:          return @"logs";
        case A2IsolationCategoryScreenshots:   return @"screenshots";
        case A2IsolationCategoryStats:         return @"stats";
        case A2IsolationCategoryBackups:       return @"backups";
        default:                               return @"";
    }
}

NSString *A2IsolationCategoryDisplayName(A2IsolationCategory category) {
    switch (category) {
        case A2IsolationCategorySaves:         return @"存档";
        case A2IsolationCategoryShaderpacks:   return @"光影包";
        case A2IsolationCategoryDatapacks:     return @"数据包";
        case A2IsolationCategoryConfig:        return @"配置";
        case A2IsolationCategoryMods:          return @"模组";
        case A2IsolationCategoryModData:       return @"模组生成目录";
        case A2IsolationCategoryResourcepacks: return @"资源包";
        case A2IsolationCategoryServersDat:    return @"服务器列表";
        case A2IsolationCategoryOptionsTxt:    return @"游戏选项";
        case A2IsolationCategoryLogs:          return @"日志与崩溃报告";
        case A2IsolationCategoryScreenshots:   return @"截图";
        case A2IsolationCategoryStats:         return @"统计与进度";
        case A2IsolationCategoryBackups:       return @"备份";
        default:                               return @"";
    }
}

NSString *A2IsolationCategoryPathHint(A2IsolationCategory category) {
    NSArray<NSString *> *paths = A2IsolationCategoryRelativePaths(category);
    if (paths.count == 0) return @"";
    NSMutableArray<NSString *> *pretty = [NSMutableArray arrayWithCapacity:paths.count];
    for (NSString *p in paths) {
        [pretty addObject:A2IsolationCategoryIsFile(category) ? p : [p stringByAppendingString:@"/"]];
    }
    return [pretty componentsJoinedByString:@" + "];
}

NSArray<NSString *> *A2IsolationCategoryRelativePaths(A2IsolationCategory category) {
    switch (category) {
        case A2IsolationCategorySaves:         return @[@"saves"];
        case A2IsolationCategoryShaderpacks:   return @[@"shaderpacks"];
        case A2IsolationCategoryDatapacks:     return @[@"datapacks"];
        case A2IsolationCategoryConfig:        return @[@"config"];
        case A2IsolationCategoryMods:          return @[@"mods"];
        // 模组在游戏目录里自己建的目录：目前只有 Mixin 的调试输出是确定存在的
        // （仓库里 A2ModPackExporter 也把它当「模组产物」跳过）。其余模组自建目录
        // 无法穷举，交给实例的「额外隔离目录」，不在这里猜。
        case A2IsolationCategoryModData:       return @[@".mixin.out"];
        case A2IsolationCategoryResourcepacks: return @[@"resourcepacks"];
        case A2IsolationCategoryServersDat:    return @[@"servers.dat"];
        case A2IsolationCategoryOptionsTxt:    return @[@"options.txt"];
        case A2IsolationCategoryLogs:          return @[@"logs", @"crash-reports"];
        case A2IsolationCategoryScreenshots:   return @[@"screenshots"];
        case A2IsolationCategoryStats:         return @[@"stats", @"advancements"];
        case A2IsolationCategoryBackups:       return @[@"backups"];
        default:                               return @[];
    }
}

BOOL A2IsolationCategoryIsFile(A2IsolationCategory category) {
    return category == A2IsolationCategoryServersDat
        || category == A2IsolationCategoryOptionsTxt;
}

NSArray<NSNumber *> *A2IsolationAllCategories(void) {
    static NSArray<NSNumber *> *all;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray<NSNumber *> *m = [NSMutableArray arrayWithCapacity:A2IsolationCategoryCount];
        for (NSInteger i = 0; i < A2IsolationCategoryCount; i++) [m addObject:@(i)];
        all = m.copy;
    });
    return all;
}

#pragma mark - 档位

NSString *A2IsolationPresetDisplayName(A2IsolationPreset preset) {
    switch (preset) {
        case A2IsolationPresetShared:   return @"完全共享";
        case A2IsolationPresetLight:    return @"轻隔离";
        case A2IsolationPresetStandard: return @"标准隔离";
        case A2IsolationPresetFull:     return @"完全隔离（推荐）";
        case A2IsolationPresetCustom:   return @"自定义";
        default:                        return @"完全共享";
    }
}

NSString *A2IsolationPresetSummary(A2IsolationPreset preset) {
    switch (preset) {
        case A2IsolationPresetShared:
            return @"所有版本共用一份数据（最省空间，容易串味）";
        case A2IsolationPresetLight:
            return @"隔离 存档 + 游戏选项 + 日志";
        case A2IsolationPresetStandard:
            return @"再加 配置 / 光影包 / 资源包 / 数据包";
        case A2IsolationPresetFull:
            return @"再加 模组 / 模组目录 / 统计 / 截图 / 备份";
        case A2IsolationPresetCustom:
            return @"逐项勾选下面的开关";
        default:
            return @"";
    }
}

NSSet<NSNumber *> *A2IsolationCategoriesForPreset(A2IsolationPreset preset) {
    switch (preset) {
        case A2IsolationPresetLight:
            return [NSSet setWithArray:@[@(A2IsolationCategorySaves),
                                         @(A2IsolationCategoryOptionsTxt),
                                         @(A2IsolationCategoryLogs)]];
        case A2IsolationPresetStandard:
            return [NSSet setWithArray:@[@(A2IsolationCategorySaves),
                                         @(A2IsolationCategoryOptionsTxt),
                                         @(A2IsolationCategoryLogs),
                                         @(A2IsolationCategoryConfig),
                                         @(A2IsolationCategoryShaderpacks),
                                         @(A2IsolationCategoryResourcepacks),
                                         @(A2IsolationCategoryDatapacks)]];
        case A2IsolationPresetFull:
            return [NSSet setWithArray:A2IsolationAllCategories()];
        default:
            // 完全共享 ⇒ 空；自定义 ⇒ 由逐项开关决定，这里也给空。
            return [NSSet set];
    }
}

A2IsolationPreset A2IsolationPresetFromInteger(NSInteger value) {
    if (value < A2IsolationPresetShared || value > A2IsolationPresetCustom) {
        return A2IsolationPresetShared;
    }
    return (A2IsolationPreset)value;
}

BOOL A2IsolationValidExtraDirectoryName(NSString *name) {
    if (name.length == 0 || name.length > 64) return NO;
    if ([name isEqualToString:@"."] || [name isEqualToString:@".."]) return NO;
    if ([name hasPrefix:@"."]) return NO;
    if ([name containsString:@"/"] || [name containsString:@"\\"]) return NO;
    if ([name rangeOfCharacterFromSet:[NSCharacterSet newlineCharacterSet]].location != NSNotFound) return NO;
    return YES;
}

#pragma mark - A2IsolationPlan

@interface A2IsolationPlan ()
@property (nonatomic, assign) A2IsolationPreset preset;
@property (nonatomic, copy) NSString *presetSource;
@property (nonatomic, copy) NSArray<NSString *> *extraDirectories;
/// 生效开关快照（索引 = A2IsolationCategory）。
@property (nonatomic, strong) NSMutableIndexSet *isolated;
@end

@implementation A2IsolationPlan

+ (instancetype)planWithInstancePreset:(NSInteger)instancePreset
                            overrides:(NSDictionary<NSString *, NSNumber *> *)overrides
                         globalPreset:(A2IsolationPreset)globalPreset
                            globalMap:(NSDictionary<NSString *, NSNumber *> *)globalMap
                               extras:(NSArray<NSString *> *)extras {
    A2IsolationPlan *plan = [A2IsolationPlan new];
    BOOL followGlobal = (instancePreset == A2IsolationPresetFollowGlobal);

    plan.preset = followGlobal ? globalPreset : A2IsolationPresetFromInteger(instancePreset);
    plan.presetSource = followGlobal ? @"全局" : @"实例";
    plan.isolated = [NSMutableIndexSet indexSet];

    // 额外目录：用户明确要求隔离的，一律按实例隔离（不与档位联动）。
    NSMutableArray<NSString *> *validExtras = [NSMutableArray array];
    for (id item in extras) {
        if (![item isKindOfClass:NSString.class]) continue;
        if (!A2IsolationValidExtraDirectoryName(item)) continue;
        if ([validExtras containsObject:item]) continue;
        [validExtras addObject:item];
    }
    plan.extraDirectories = validExtras.copy;

    NSSet<NSNumber *> *presetSet = A2IsolationCategoriesForPreset(plan.preset);
    for (NSInteger i = 0; i < A2IsolationCategoryCount; i++) {
        A2IsolationCategory category = (A2IsolationCategory)i;
        NSString *key = A2IsolationCategoryKey(category);

        // ① 实例逐项覆盖优先（不管是「跟随全局」还是实例选了档位，都能逐项微调）
        NSNumber *override = overrides[key];
        if ([override isKindOfClass:NSNumber.class]) {
            if (override.boolValue) [plan.isolated addIndex:(NSUInteger)i];
            continue;
        }

        // ② 实例选了档位 ⇒ 用它；自定义档位没有逐项值时按「不隔离」
        if (!followGlobal) {
            if (plan.preset != A2IsolationPresetCustom && [presetSet containsObject:@(i)]) {
                [plan.isolated addIndex:(NSUInteger)i];
            }
            continue;
        }

        // ③ 跟随全局 ⇒ 全局自定义时读逐项，否则读全局档位的组合
        if (globalPreset == A2IsolationPresetCustom) {
            NSNumber *g = globalMap[key];
            if ([g isKindOfClass:NSNumber.class] && g.boolValue) [plan.isolated addIndex:(NSUInteger)i];
        } else {
            NSSet<NSNumber *> *globalSet = A2IsolationCategoriesForPreset(globalPreset);
            if ([globalSet containsObject:@(i)]) [plan.isolated addIndex:(NSUInteger)i];
        }
    }
    return plan;
}

- (BOOL)isolatesCategory:(A2IsolationCategory)category {
    if (category < 0 || category >= A2IsolationCategoryCount) return NO;
    return [self.isolated containsIndex:(NSUInteger)category];
}

- (BOOL)hasAnyIsolation {
    return self.isolated.count > 0 || self.extraDirectories.count > 0;
}

- (NSUInteger)isolatedCategoryCount {
    return self.isolated.count;
}

- (NSString *)summaryText {
    if (!self.hasAnyIsolation) return @"完全共享 · 所有版本共用一份数据";
    NSString *base = A2IsolationPresetDisplayName(self.preset);
    if (self.preset == A2IsolationPresetCustom) {
        base = [NSString stringWithFormat:@"自定义（%@）", self.presetSource];
    }
    NSUInteger total = A2IsolationCategoryCount + self.extraDirectories.count;
    NSUInteger count = self.isolatedCategoryCount + self.extraDirectories.count;
    return [NSString stringWithFormat:@"%@ · 隔离 %lu/%lu 项",
            base, (unsigned long)count, (unsigned long)total];
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<A2IsolationPlan preset=%@(%@) isolated=%lu extras=%lu>",
            A2IsolationPresetDisplayName(self.preset), self.presetSource,
            (unsigned long)self.isolatedCategoryCount,
            (unsigned long)self.extraDirectories.count];
}

@end

#pragma mark - A2IsolationMatrix

@implementation A2IsolationMatrix

+ (instancetype)shared {
    static A2IsolationMatrix *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [A2IsolationMatrix new]; });
    return shared;
}

- (A2IsolationPreset)globalPreset {
    // A2Settings 的 getter 已内含「旧三档 → 新档位」的迁移，这里只做收敛。
    return A2IsolationPresetFromInteger(A2Settings.shared.isolationPreset);
}

- (void)setGlobalPreset:(A2IsolationPreset)preset {
    preset = A2IsolationPresetFromInteger(preset);
    A2Settings *settings = A2Settings.shared;
    settings.isolationPreset = preset;
    if (preset != A2IsolationPresetCustom) {
        // 固定档位 ⇒ 逐项开关重置成该档位的组合，避免两套真相打架。
        settings.isolationCategories = [self mapForPreset:preset];
    }
    [A2Log log:@"[A2-ISO] 全局档位 → %@（%@）",
             A2IsolationPresetDisplayName(preset), A2IsolationPresetSummary(preset)];
}

/// 预设 → 逐项开关字典（key→@(BOOL)，只写「开」的项，缺项 = 不隔离）。
- (NSDictionary<NSString *, NSNumber *> *)mapForPreset:(A2IsolationPreset)preset {
    NSMutableDictionary<NSString *, NSNumber *> *map = [NSMutableDictionary dictionary];
    for (NSNumber *n in A2IsolationCategoriesForPreset(preset)) {
        map[A2IsolationCategoryKey((A2IsolationCategory)n.integerValue)] = @YES;
    }
    return map;
}

- (NSDictionary<NSString *, NSNumber *> *)globalCategoryOverrides {
    A2Settings *settings = A2Settings.shared;
    if (settings.isolationPreset == A2IsolationPresetCustom) {
        return settings.isolationCategories;
    }
    // 固定档位：以档位推导为准（逐项开关此时不参与决策）。
    return [self mapForPreset:A2IsolationPresetFromInteger(settings.isolationPreset)];
}

- (BOOL)globalIsolatesCategory:(A2IsolationCategory)category {
    NSString *key = A2IsolationCategoryKey(category);
    if (key.length == 0) return NO;
    return self.globalCategoryOverrides[key].boolValue;
}

- (void)setGlobalIsolates:(BOOL)isolates forCategory:(A2IsolationCategory)category {
    NSString *key = A2IsolationCategoryKey(category);
    if (key.length == 0) return;

    A2Settings *settings = A2Settings.shared;
    NSMutableDictionary<NSString *, NSNumber *> *map =
        [[self globalCategoryOverrides] mutableCopy] ?: [NSMutableDictionary dictionary];
    map[key] = @(isolates);
    // 固定档位下改单项 ⇒ 必须先切「自定义」，否则下次读档位又把改动盖掉（死行）。
    if (settings.isolationPreset != A2IsolationPresetCustom) {
        [A2Log log:@"[A2-ISO] 逐项修改 %@ ⇒ 全局档位切到「自定义」", A2IsolationCategoryDisplayName(category)];
        settings.isolationPreset = A2IsolationPresetCustom;
    }
    settings.isolationCategories = map;
    [A2Log log:@"[A2-ISO] 全局 %@ 隔离 → %@（共 %lu 项）",
             A2IsolationCategoryDisplayName(category), isolates ? @"开" : @"关",
             (unsigned long)map.count];
}

- (A2IsolationPlan *)globalPlan {
    return [A2IsolationPlan planWithInstancePreset:A2IsolationPresetFollowGlobal
                                        overrides:nil
                                     globalPreset:self.globalPreset
                                        globalMap:self.globalCategoryOverrides
                                           extras:nil];
}

+ (A2IsolationPlan *)planForInstancePreset:(NSInteger)instancePreset
                                 overrides:(NSDictionary<NSString *, NSNumber *> *)overrides
                                    extras:(NSArray<NSString *> *)extras {
    A2IsolationMatrix *matrix = [A2IsolationMatrix shared];
    return [A2IsolationPlan planWithInstancePreset:instancePreset
                                         overrides:overrides
                                      globalPreset:matrix.globalPreset
                                         globalMap:matrix.globalCategoryOverrides
                                            extras:extras];
}

@end
