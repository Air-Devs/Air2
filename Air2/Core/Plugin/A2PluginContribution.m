//
//  A2PluginContribution.m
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
//  贡献点深校验 + 纯内存注册表。头文件的「这一层在整条链里的位置」是契约，这里只写
//  **为什么这么判**，不重复抄文档字段表。
//
//  三件事按顺序发生：
//    ① 校验（`A2PluginContributionSet`）：把 manifest 的 ui / contributes 变成不可变模型。
//       失败一定带 `E_*` 码 + 字段路径 + 人话原因 —— 不许出现「manifest 不合法」这种笼统话。
//    ② 去重与排序（注册表）：同插件重复接入是幂等替换；逐字段相同的声明合并；
//       顺序键 `(priority, layer, pluginId, declarationIndex)` 全升序。
//    ③ 卸载（注册表）：`removeContributionsForPlugin:` 一次摘干净，状态回到接入之前。
//

#import "A2PluginContribution.h"

#import <dispatch/dispatch.h>   // 注册表的串行队列（见文件末尾【线程】）
#include <string.h>

#import "A2PluginPageBinding.h"

#pragma mark - 错误

NSString *A2PluginContributionErrorCodeString(A2PluginContributionError code) {
    switch (code) {
        case A2PluginContributionErrorNone: return @"ok";
        case A2PluginContributionErrorFormat: return @"E_FORMAT";
        case A2PluginContributionErrorField: return @"E_FIELD";
        case A2PluginContributionErrorContribUnknown: return @"E_CONTRIB_UNKNOWN";
        case A2PluginContributionErrorSlotUnknown: return @"E_SLOT_UNKNOWN";
        case A2PluginContributionErrorComponentUnknown: return @"E_COMPONENT_UNKNOWN";
        case A2PluginContributionErrorDuplicate: return @"E_CONTRIB_DUPLICATE";
        case A2PluginContributionErrorSlotConflict: return @"E_SLOT_CONFLICT";
        case A2PluginContributionErrorContribPermission: return @"E_CONTRIB_PERM";
        case A2PluginContributionErrorHostVersionMin: return @"E_HOST_VERSION_MIN";
        case A2PluginContributionErrorHostVersionMax: return @"E_HOST_VERSION_MAX";
    }
    return @"E_FIELD";
}

NSError *A2PluginContributionErrorMake(A2PluginContributionError code,
                                       NSString *_Nullable field,
                                       NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    // userInfo 与 P1 的 A2PluginErrorMake 逐键一致：管理页只有一套读法。
    NSMutableDictionary *userInfo = [NSMutableDictionary dictionary];
    [userInfo setObject:(message ?: @"插件贡献点校验失败") forKey:NSLocalizedDescriptionKey];
    [userInfo setObject:A2PluginContributionErrorCodeString(code) forKey:A2PluginErrorCodeKey];
    if (field.length > 0) {
        [userInfo setObject:field forKey:A2PluginErrorFieldKey];
    }
    return [NSError errorWithDomain:A2PluginErrorDomain code:code userInfo:userInfo];
}

NSNotificationName const A2PluginContributionsDidChangeNotification =
    @"A2PluginContributionsDidChangeNotification";

void A2PluginPostContributionsDidChange(NSString *pluginId) {
    void (^post)(void) = ^{
        [NSNotificationCenter.defaultCenter postNotificationName:A2PluginContributionsDidChangeNotification
                                                          object:pluginId];
    };
    if ([NSThread isMainThread]) {
        post();
    } else {
        dispatch_async(dispatch_get_main_queue(), post);
    }
}

static BOOL A2CFail(NSError **error, A2PluginContributionError code, NSString *_Nullable field,
                    NSString *format, ...) NS_FORMAT_FUNCTION(4, 5);

static BOOL A2CFail(NSError **error, A2PluginContributionError code, NSString *_Nullable field,
                    NSString *format, ...) {
    if (error) {
        va_list args;
        va_start(args, format);
        NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
        va_end(args);
        *error = A2PluginContributionErrorMake(code, field, @"%@", message ?: @"贡献点校验失败");
    }
    return NO;
}

#pragma mark - 词表

/// v2 slot 词表（`PLUGIN-COMPAT.md` 2.2）。v3 的 `home.page` / `versions.list.page` 不在其中：
/// 它们是**整页入口**，v2 包声明它们等于声明了一个宿主画不出来的页面。
static NSSet<NSString *> *A2CKnownSlots(void) {
    static NSSet<NSString *> *set = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[
            @"home.toolbar.action", @"home.card.badge", @"versions.list.badge",
            @"version.detail.header", @"settings.section", @"home.section", @"launch.overlay",
            // ★home.card（2026-11-21）★ 插件「贡献一张可添加的卡片」的唯一入口：
            // 只登记成「可添加项」，不写主页配置 —— 加不加由用户在设置里点（决策见
            // docs/PLUGIN-HOME-STATUS.md 末尾）。它与 home.section 的区别：
            // home.section 是插件自己的分区（宿主画），home.card 是一张进用户布局的卡。
            @"home.card",
        ]];
    });
    return set;
}

/// v3 才有的 slot —— 单独一张表，只为了在报错时能说「这是 v3 的，不是拼错了」。
static NSSet<NSString *> *A2CV3OnlySlots(void) {
    static NSSet<NSString *> *set = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[@"home.page", @"versions.list.page"]];
    });
    return set;
}

/// v2 叶子组件词表（`PLUGIN-COMPAT.md` 2.3 第一张表）。容器与 v3 叶子不收：
/// 纯 JSON 插件的 slot 只放叶子，页面才用容器（P3b）。
static NSSet<NSString *> *A2CKnownComponents(void) {
    static NSSet<NSString *> *set = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[
            @"text.label", @"text.caption", @"button.primary", @"button.secondary",
            @"switch.toggle", @"list.row", @"badge.status", @"icon.glyph",
            @"divider", @"spacer",
        ]];
    });
    return set;
}

/// 主题 token → MD3 语义角色（`A2ColorScheme` 的属性名）。
/// 键的写法：`color.` + 角色名按词用 `.` 分隔、全小写（`plugin.schema.json` 的
/// `propertyNames` 只允许小写字母与点，所以 `color.surfaceContainerHigh` 那种驼峰写法是**非法键**，
/// 这里给的是唯一合法形状 `color.surface.container.high`）。
/// `color.accent` 是 `color.primary` 的别名 —— 文档示例用它，不能让它变成「未知 token」。
static NSDictionary<NSString *, NSString *> *A2CThemeTokenTable(void) {
    static NSDictionary<NSString *, NSString *> *table = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = @{
            @"color.accent": @"primary",
            @"color.primary": @"primary",
            @"color.on.primary": @"onPrimary",
            @"color.primary.container": @"primaryContainer",
            @"color.on.primary.container": @"onPrimaryContainer",
            @"color.secondary": @"secondary",
            @"color.on.secondary": @"onSecondary",
            @"color.secondary.container": @"secondaryContainer",
            @"color.on.secondary.container": @"onSecondaryContainer",
            @"color.tertiary": @"tertiary",
            @"color.tertiary.container": @"tertiaryContainer",
            @"color.surface": @"surface",
            @"color.on.surface": @"onSurface",
            @"color.surface.variant": @"surfaceVariant",
            @"color.on.surface.variant": @"onSurfaceVariant",
            @"color.surface.container": @"surfaceContainer",
            @"color.surface.container.lowest": @"surfaceContainerLowest",
            @"color.surface.container.low": @"surfaceContainerLow",
            @"color.surface.container.high": @"surfaceContainerHigh",
            @"color.surface.container.highest": @"surfaceContainerHighest",
            @"color.outline": @"outline",
            @"color.outline.variant": @"outlineVariant",
            @"color.error": @"error",
            @"color.on.error": @"onError",
            @"color.error.container": @"errorContainer",
            @"color.on.error.container": @"onErrorContainer",
            @"color.success": @"success",
            @"color.warning": @"warning",
            @"color.inverse.surface": @"inverseSurface",
            @"color.inverse.on.surface": @"inverseOnSurface",
            @"color.inverse.primary": @"inversePrimary",
        };
    });
    return table;
}

BOOL A2PluginIsKnownSlotName(NSString *_Nullable slot) {
    if (![slot isKindOfClass:NSString.class]) return NO;
    return [A2CKnownSlots() containsObject:slot];
}

BOOL A2PluginIsKnownComponentName(NSString *_Nullable component) {
    if (![component isKindOfClass:NSString.class]) return NO;
    return [A2CKnownComponents() containsObject:component];
}

NSUInteger A2PluginSlotCapacity(NSString *_Nullable slot) {
    if (![slot isKindOfClass:NSString.class]) return 0;
    if ([slot isEqualToString:@"home.toolbar.action"]) return 4;
    if ([slot isEqualToString:@"home.card.badge"]) return 1;
    return 0;   // 0 = 不限
}

BOOL A2PluginIsKnownThemeToken(NSString *_Nullable token) {
    if (![token isKindOfClass:NSString.class]) return NO;
    return [A2CThemeTokenTable() objectForKey:token] != nil;
}

NSString *_Nullable A2PluginThemeTokenRole(NSString *_Nullable token) {
    if (![token isKindOfClass:NSString.class]) return nil;
    return [A2CThemeTokenTable() objectForKey:token];
}

/// 给「写错的 token」找一个最可能的正确写法，用在诊断里。
/// 触发面：作者把 MD3 角色照原样搬过来、只是没按词拆点，例如
/// `color.surfacecontainerhigh`（全小写、合法形状 ⇒ 走到「未知 token」分支）。
/// 做法：把输入的最后一段当作角色名，和词表里的角色逐个比（忽略大小写）。
/// 找不到就返回 nil —— **不猜**，宁可不说也不要给一个错建议。
static NSString *_Nullable A2CSuggestThemeToken(NSString *token) {
    if (![token isKindOfClass:NSString.class]) return nil;
    NSString *lastSegment = [[token componentsSeparatedByString:@"."] lastObject];
    if (lastSegment.length == 0) return nil;
    NSString *flattened = [lastSegment lowercaseString];
    for (NSString *candidate in A2CThemeTokenTable()) {
        NSString *role = A2PluginThemeTokenRole(candidate);
        if (role == nil) continue;
        if ([[role lowercaseString] isEqualToString:flattened]) return candidate;
    }
    return nil;
}

#pragma mark - 层

A2PluginContributionLayer A2PluginContributionLayerForPermissions(NSArray<NSString *> *_Nullable permissions) {
    // 层由**申请的能力**推导（ADR-018 决策 3）：作者写什么都不影响判定。
    // 顺序即优先级：只要申请了 ui.override 就是 L2，哪怕同时有 ui.contribute。
    if ([permissions containsObject:@"ui.override"]) return A2PluginContributionLayerOverride;
    if ([permissions containsObject:@"ui.contribute"]) return A2PluginContributionLayerDecor;
    return A2PluginContributionLayerData;
}

NSString *A2PluginContributionLayerName(A2PluginContributionLayer layer) {
    switch (layer) {
        case A2PluginContributionLayerData: return @"L0";
        case A2PluginContributionLayerDecor: return @"L1";
        case A2PluginContributionLayerOverride: return @"L2";
    }
    return @"L0";
}

#pragma mark - 类型 / 形状判定小工具

static BOOL A2CIsString(id value) {
    return [value isKindOfClass:NSString.class];
}

static BOOL A2CIsDictionary(id value) {
    return [value isKindOfClass:NSDictionary.class];
}

static BOOL A2CIsArray(id value) {
    return [value isKindOfClass:NSArray.class];
}

/// JSON 里的整数（`NSJSONSerialization` 会给 NSNumber；布尔也是 NSNumber，要排除掉，
/// 否则 `"priority": true` 会被当成 1 通过 —— P1 同样的坑，这里保持一致）。
/// 同时排除 `f`/`d`（小数）与 `B`（C99 `_Bool`，arm64 上 `@YES` 可能是它）。
static BOOL A2CIsInteger(id value) {
    if (![value isKindOfClass:NSNumber.class]) return NO;
    const char *type = [(NSNumber *)value objCType];
    if (type == NULL) return NO;
    if (strcmp(type, @encode(BOOL)) == 0) return NO;
    if (strcmp(type, "c") == 0 || strcmp(type, "B") == 0) return NO;
    return strcmp(type, "d") != 0 && strcmp(type, "f") != 0;
}

static BOOL A2CIsScalar(id value) {
    if (!value || value == [NSNull null]) return YES;
    return [value isKindOfClass:NSString.class] || [value isKindOfClass:NSNumber.class];
}

static BOOL A2CIsLowerAlpha(unichar c) { return c >= 'a' && c <= 'z'; }
static BOOL A2CIsDigit(unichar c) { return c >= '0' && c <= '9'; }

/// 条目 id：`^[a-z][a-z0-9_.-]*$`，1～64 字符（`plugin.schema.json` 的 `ui.slots[].id`）。
static BOOL A2CIsEntryIdentifier(NSString *value) {
    if (!A2CIsString(value) || value.length == 0 || value.length > 64) return NO;
    for (NSUInteger i = 0; i < value.length; i++) {
        unichar c = [value characterAtIndex:i];
        if (i == 0) {
            if (!A2CIsLowerAlpha(c)) return NO;
            continue;
        }
        if (!(A2CIsLowerAlpha(c) || A2CIsDigit(c) || c == '.' || c == '_' || c == '-')) return NO;
    }
    return YES;
}

/// 语义 ID（图标 / token 键）：点分小写段，至少两段。
/// @param allowUnderscore 图标 ID 允许 `_`（schema 的 `iconId`），token 键不允许。
static BOOL A2CIsDottedLowerIdentifier(NSString *value, BOOL allowUnderscore, NSUInteger maxLength) {
    if (!A2CIsString(value) || value.length == 0 || value.length > maxLength) return NO;
    NSArray<NSString *> *segments = [value componentsSeparatedByString:@"."];
    if (segments.count < 2) return NO;
    for (NSString *segment in segments) {
        if (segment.length == 0) return NO;
        for (NSUInteger i = 0; i < segment.length; i++) {
            unichar c = [segment characterAtIndex:i];
            if (i == 0) {
                if (!A2CIsLowerAlpha(c)) return NO;
                continue;
            }
            BOOL ok = A2CIsLowerAlpha(c) || A2CIsDigit(c) || (allowUnderscore && c == '_');
            if (!ok) return NO;
        }
    }
    return YES;
}

/// 主题颜色值：`#RRGGBB`（六个 hex）。只收这一种形状 ——
/// 「rgb()」「颜色名」「#RGBA」留给宿主以后的扩展，现在收下就无法保证能被解析。
static BOOL A2CIsHexColor(NSString *value) {
    if (!A2CIsString(value) || value.length != 7) return NO;
    if ([value characterAtIndex:0] != '#') return NO;
    for (NSUInteger i = 1; i < 7; i++) {
        unichar c = [value characterAtIndex:i];
        BOOL isHex = A2CIsDigit(c) || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
        if (!isHex) return NO;
    }
    return YES;
}

/// 绑定路径：`state.*` / `item.*` 的点分路径。纯 JSON 插件的绑定恒为空值，
/// 但**形状**在安装期就要对 —— 否则要等到 P3b 页面渲染才发现写错。
static BOOL A2CIsBindingPath(NSString *value) {
    if (!A2CIsString(value) || value.length == 0 || value.length > 128) return NO;
    if (![value hasPrefix:@"state."] && ![value hasPrefix:@"item."]) return NO;
    return [value componentsSeparatedByString:@"."].count >= 2;
}

#pragma mark - 单条贡献

/// nil 归一成空串，供下面逐字段比较用（`isIdenticalDeclaration:` 用到，必须先声明）。
static NSString *A2CNilableString(NSString *_Nullable value);

@interface A2PluginSlotContribution ()
@property (nonatomic, copy) NSString *pluginId;
@property (nonatomic, copy) NSString *pluginVersion;
@property (nonatomic, copy) NSString *slot;
@property (nonatomic, copy) NSString *component;
@property (nonatomic, copy, nullable) NSString *identifier;
@property (nonatomic, copy, nullable) NSString *icon;
@property (nonatomic, copy, nullable) NSString *labelI18n;
@property (nonatomic, copy, nullable) NSString *labelText;
@property (nonatomic, copy, nullable) NSString *actionId;
@property (nonatomic, assign) NSInteger priority;
@property (nonatomic, assign) NSInteger pluginPriority;
@property (nonatomic, assign) A2PluginContributionLayer layer;
@property (nonatomic, assign) NSUInteger declarationIndex;
@end

@implementation A2PluginSlotContribution

- (BOOL)isIdenticalDeclaration:(A2PluginSlotContribution *)other {
    if (![other isKindOfClass:A2PluginSlotContribution.class]) return NO;
    if (![self.slot isEqualToString:other.slot]) return NO;
    if (![self.component isEqualToString:other.component]) return NO;
    if (self.priority != other.priority) return NO;
    // 可空字段逐项比：nil 与 @"" 都算「没有」，否则 `label: {i18n: ""}` 这种边角会误判成不同。
    if (![A2CNilableString(self.identifier) isEqualToString:A2CNilableString(other.identifier)]) return NO;
    if (![A2CNilableString(self.icon) isEqualToString:A2CNilableString(other.icon)]) return NO;
    if (![A2CNilableString(self.labelI18n) isEqualToString:A2CNilableString(other.labelI18n)]) return NO;
    if (![A2CNilableString(self.labelText) isEqualToString:A2CNilableString(other.labelText)]) return NO;
    if (![A2CNilableString(self.actionId) isEqualToString:A2CNilableString(other.actionId)]) return NO;
    return YES;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@ %@ slot=%@ component=%@ id=%@ priority=%ld layer=%@>",
            NSStringFromClass(self.class), self.pluginId, self.slot, self.component,
            self.identifier ?: @"-", (long)self.priority,
            A2PluginContributionLayerName(self.layer)];
}

@end

/// nil 归一成空串，供上面逐字段比较用。
static NSString *A2CNilableString(NSString *_Nullable value) {
    return value ?: @"";
}

#pragma mark - 版本行装饰

@interface A2PluginVersionDecoration ()
@property (nonatomic, copy) NSString *pluginId;
@property (nonatomic, copy) NSString *pluginVersion;
@property (nonatomic, copy, nullable) NSString *titleTemplate;
@property (nonatomic, copy, nullable) NSString *subtitleTemplate;
@property (nonatomic, copy, nullable) NSString *badgeI18n;
@property (nonatomic, copy, nullable) NSString *badgeText;
@property (nonatomic, copy, nullable) NSString *icon;
@property (nonatomic, assign) NSInteger priority;
@property (nonatomic, assign) A2PluginContributionLayer layer;
@end

@implementation A2PluginVersionDecoration

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@ %@ title=%@ subtitle=%@ badge=%@>",
            NSStringFromClass(self.class), self.pluginId,
            self.titleTemplate ?: @"-", self.subtitleTemplate ?: @"-",
            self.badgeI18n ?: self.badgeText ?: @"-"];
}

@end

#pragma mark - P4 下载源 / 版本过滤

@interface A2PluginDownloadSource ()
@property (nonatomic, copy) NSString *pluginId;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *urlTemplate;
@property (nonatomic, assign) NSInteger priority;
@end
@implementation A2PluginDownloadSource
@end

@interface A2PluginVersionFilter ()
@property (nonatomic, copy) NSString *pluginId;
@property (nonatomic, copy) NSArray<NSString *> *hidePatterns;
@property (nonatomic, copy) NSArray<NSString *> *pinPatterns;
@property (nonatomic, copy) NSArray<NSString *> *grayPatterns;
- (BOOL)matches:(NSString *)name patterns:(NSArray<NSString *> *)patterns;
@end
@implementation A2PluginVersionFilter
- (BOOL)hidesVersionName:(NSString *)name {
    return [self matches:name patterns:self.hidePatterns];
}
- (BOOL)pinsVersionName:(NSString *)name {
    return [self matches:name patterns:self.pinPatterns];
}
- (BOOL)graysVersionName:(NSString *)name {
    return [self matches:name patterns:self.grayPatterns];
}
- (BOOL)matches:(NSString *)name patterns:(NSArray<NSString *> *)patterns {
    if (name.length == 0) return NO;
    for (NSString *pattern in patterns) {
        if (pattern.length > 0 &&
            [name rangeOfString:pattern options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}
@end

#pragma mark - 排序键

/// 全升序：插件级 priority → 层 → pluginId → 条目 priority → 声明下标。
/// 前三级就是 `PLUGIN-SYSTEM.md` 5.2 的加载顺序三元组；后两级只用来确定同一个插件内部的先后
/// （否则「同插件两条同 priority 的贡献」顺序会随字典遍历变化，不是「每次启动一致」）。
/// 用 C 比较函数而不是 block：本文件不持有 block。
static NSInteger A2CCompareContributions(id a, id b, void *context) {
    (void)context;
    A2PluginSlotContribution *left = a;
    A2PluginSlotContribution *right = b;
    if (left.pluginPriority != right.pluginPriority) {
        return left.pluginPriority < right.pluginPriority ? NSOrderedAscending : NSOrderedDescending;
    }
    if (left.layer != right.layer) return left.layer < right.layer ? NSOrderedAscending : NSOrderedDescending;
    NSComparisonResult byPlugin = [left.pluginId compare:right.pluginId];
    if (byPlugin != NSOrderedSame) return byPlugin;
    if (left.priority != right.priority) return left.priority < right.priority ? NSOrderedAscending : NSOrderedDescending;
    if (left.declarationIndex != right.declarationIndex) {
        return left.declarationIndex < right.declarationIndex ? NSOrderedAscending : NSOrderedDescending;
    }
    return NSOrderedSame;
}

static NSInteger A2CCompareDecorations(id a, id b, void *context) {
    (void)context;
    A2PluginVersionDecoration *left = a;
    A2PluginVersionDecoration *right = b;
    if (left.priority != right.priority) return left.priority < right.priority ? NSOrderedAscending : NSOrderedDescending;
    if (left.layer != right.layer) return left.layer < right.layer ? NSOrderedAscending : NSOrderedDescending;
    return [left.pluginId compare:right.pluginId];
}

#pragma mark - v3 静态页面

@interface A2PluginPageDescriptor ()
@property (nonatomic, copy) NSString *pluginId;
@property (nonatomic, copy) NSString *pluginVersion;
@property (nonatomic, copy) NSString *pageId;
@property (nonatomic, copy) NSString *slot;
@property (nonatomic, copy, nullable) NSString *titleI18n;
@property (nonatomic, copy, nullable) NSString *titleText;
@property (nonatomic, copy, nullable) NSString *icon;
@property (nonatomic, copy) NSDictionary<NSString *, id> *root;
@property (nonatomic, assign) NSInteger priority;
@property (nonatomic, assign) NSUInteger declarationIndex;
@end

@implementation A2PluginPageDescriptor
@end

/// P3b/P3c 静态页面允许的容器 / 叶子。与 `PLUGIN-PAGE.md` 3.2 / 3.3 的子集对齐：
/// 纯展示 + 静态 list / grid / image / progress / 宿主设置开关；text.field / select.menu /
/// 动态 render 仍未接（静态页没有可变 state，不提供假控件）。
static NSSet<NSString *> *A2CPageContainers(void) {
    static NSSet *set = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[ @"column", @"row", @"card", @"section", @"scroll",
                                     @"grid", @"list.row" ]];
    });
    return set;
}

static NSSet<NSString *> *A2CPageLeaves(void) {
    static NSSet *set = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[ @"text.label", @"text.caption", @"text.heading",
                                     @"button.primary", @"button.secondary", @"button.text",
                                     @"badge.status", @"icon.glyph", @"divider", @"spacer",
                                     @"image.asset", @"progress.linear", @"switch.toggle" ]];
    });
    return set;
}

/// 每个静态组件允许的字段（安装期严格校验；避免「认识这个键就到处都能写」）。
static NSSet<NSString *> *A2CPageAllowedFields(NSString *component) {
    if ([component isEqualToString:@"column"] || [component isEqualToString:@"row"] ||
        [component isEqualToString:@"card"] || [component isEqualToString:@"scroll"] ||
        [component isEqualToString:@"list.row"]) {
        return [NSSet setWithArray:@[ @"component", @"id", @"children" ]];
    }
    if ([component isEqualToString:@"section"]) {
        return [NSSet setWithArray:@[ @"component", @"id", @"children", @"label" ]];
    }
    if ([component isEqualToString:@"grid"]) {
        return [NSSet setWithArray:@[ @"component", @"id", @"children", @"columns" ]];
    }
    if ([component isEqualToString:@"text.label"] ||
        [component isEqualToString:@"text.caption"] ||
        [component isEqualToString:@"text.heading"]) {
        return [NSSet setWithArray:@[ @"component", @"id", @"label", @"binding", @"maxLines" ]];
    }
    if ([component hasPrefix:@"button."]) {
        return [NSSet setWithArray:@[ @"component", @"id", @"label", @"action" ]];
    }
    if ([component isEqualToString:@"badge.status"]) {
        return [NSSet setWithArray:@[ @"component", @"id", @"label" ]];
    }
    if ([component isEqualToString:@"icon.glyph"]) {
        return [NSSet setWithArray:@[ @"component", @"id", @"icon" ]];
    }
    if ([component isEqualToString:@"divider"]) {
        return [NSSet setWithArray:@[ @"component", @"id" ]];
    }
    if ([component isEqualToString:@"spacer"]) {
        return [NSSet setWithArray:@[ @"component", @"id", @"value" ]];
    }
    if ([component isEqualToString:@"image.asset"]) {
        return [NSSet setWithArray:@[ @"component", @"id", @"asset" ]];
    }
    if ([component isEqualToString:@"progress.linear"]) {
        return [NSSet setWithArray:@[ @"component", @"id", @"value", @"label" ]];
    }
    if ([component isEqualToString:@"switch.toggle"]) {
        return [NSSet setWithArray:@[ @"component", @"id", @"label", @"setting" ]];
    }
    if ([component isEqualToString:@"list"]) {
        return [NSSet setWithArray:@[ @"component", @"id", @"items", @"itemTemplate" ]];
    }
    return nil;
}

#pragma mark - 贡献集

@interface A2PluginContributionSet ()
@property (nonatomic, copy) NSString *pluginId;
@property (nonatomic, copy) NSString *pluginVersion;
@property (nonatomic, assign) NSInteger priority;
@property (nonatomic, assign) A2PluginContributionLayer layer;
@property (nonatomic, copy) NSArray<A2PluginSlotContribution *> *slotContributions;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *themeTokens;
@property (nonatomic, strong, nullable) A2PluginVersionDecoration *versionDecoration;
@property (nonatomic, copy) NSArray<A2PluginDownloadSource *> *downloadSources;
@property (nonatomic, strong, nullable) A2PluginVersionFilter *versionFilter;
@property (nonatomic, copy) NSArray<A2PluginPageDescriptor *> *pages;
@property (nonatomic, copy) NSArray<NSString *> *diagnostics;

// 单项解析器：主校验方法在它们定义之前调用，所以先声明（ARC 下「未知类方法」是错误不是警告）。
+ (BOOL)parseSlotItem:(id)rawItem
                field:(NSString *)field
             pluginId:(NSString *)pluginId
        pluginVersion:(NSString *)pluginVersion
            uiPriority:(NSInteger)uiPriority
                 layer:(A2PluginContributionLayer)layer
       declarationIndex:(NSUInteger)index
              outItem:(A2PluginSlotContribution **)outItem
          diagnostics:(NSMutableArray<NSString *> *)diagnostics
                error:(NSError **)error;
+ (BOOL)parseLocalizedText:(id)value
                     field:(NSString *)field
                   outI18n:(NSString **)outI18n
                   outText:(NSString **)outText
                     error:(NSError **)error;
+ (BOOL)parseAction:(id)value
              field:(NSString *)field
              outId:(NSString **)outId
              error:(NSError **)error;
+ (BOOL)parseVersionDecorate:(NSDictionary *)value
                    pluginId:(NSString *)pluginId
               pluginVersion:(NSString *)pluginVersion
                       layer:(A2PluginContributionLayer)layer
                    priority:(NSInteger)priority
                      outDec:(A2PluginVersionDecoration **)outDecoration
                       error:(NSError **)error;
+ (BOOL)parseDownloadSources:(id)value
                    pluginId:(NSString *)pluginId
                  outSources:(NSArray<A2PluginDownloadSource *> **)outSources
                       error:(NSError **)error;
+ (BOOL)parseVersionFilter:(id)value
                  pluginId:(NSString *)pluginId
                 outFilter:(A2PluginVersionFilter **)outFilter
                     error:(NSError **)error;
+ (BOOL)parsePageItem:(id)rawItem
                field:(NSString *)field
             pluginId:(NSString *)pluginId
        pluginVersion:(NSString *)pluginVersion
      declarationIndex:(NSUInteger)index
              outPage:(A2PluginPageDescriptor **)outPage
                error:(NSError **)error;
+ (BOOL)validatePageNode:(id)rawNode
                   field:(NSString *)field
                   depth:(NSUInteger)depth
               nodeCount:(NSUInteger *)nodeCount
                   error:(NSError **)error;
+ (BOOL)validatePageActionTargets:(id)rawNode
                            field:(NSString *)field
                          pageIds:(NSSet<NSString *> *)pageIds
                     settingsKeys:(NSSet<NSString *> *)settingsKeys
                            error:(NSError **)error;
+ (BOOL)validatePageAssets:(id)rawNode
                     field:(NSString *)field
             declaredFiles:(NSDictionary<NSString *, NSNumber *> *)declaredFiles
                     error:(NSError **)error;
+ (BOOL)validatePageNodeIDs:(id)rawNode
                      field:(NSString *)field
                       seen:(NSMutableSet<NSString *> *)seen
                      error:(NSError **)error;
@end

@implementation A2PluginContributionSet

#pragma mark 入口

+ (nullable instancetype)setWithManifestData:(NSData *)manifestData
                                 hostVersion:(NSString *)hostVersion
                                   milestone:(A2PluginHostMilestone)milestone
                                       error:(NSError **)error {
    if (![manifestData isKindOfClass:NSData.class] || manifestData.length == 0) {
        A2CFail(error, A2PluginContributionErrorFormat, nil,
                @"manifest.json 为空：读不到贡献点声明");
        return nil;
    }
    NSError *jsonError = nil;
    id root = [NSJSONSerialization JSONObjectWithData:manifestData options:0 error:&jsonError];
    if (!A2CIsDictionary(root)) {
        A2CFail(error, A2PluginContributionErrorFormat, nil,
                @"manifest.json 解析失败：根节点必须是对象（%@）",
                jsonError.localizedDescription ?: @"语法错误");
        return nil;
    }
    return [self setWithManifestDictionary:(NSDictionary *)root
                               hostVersion:hostVersion
                                 milestone:milestone
                                     error:error];
}

#pragma mark 主校验

+ (nullable instancetype)setWithManifestDictionary:(NSDictionary<NSString *, id> *)dictionary
                                       hostVersion:(NSString *)hostVersion
                                         milestone:(A2PluginHostMilestone)milestone
                                             error:(NSError **)error {
    if (!A2CIsDictionary(dictionary)) {
        A2CFail(error, A2PluginContributionErrorFormat, nil, @"manifest 根节点必须是对象");
        return nil;
    }
    if (![hostVersion isKindOfClass:NSString.class] || !A2PluginIsValidVersion(hostVersion)) {
        // 宿主版本由宿主自己给，拿不到就没法判 min/maxHostVersion —— 这是装配错误，
        // 不是包的问题；报出来比默默跳过版本门好。
        A2CFail(error, A2PluginContributionErrorField, nil,
                @"hostVersion「%@」不是 x.y.z 形式：贡献点校验需要宿主版本才能判版本区间",
                hostVersion ?: @"(nil)");
        return nil;
    }

    // ① formatVersion：包结构版本。本层只判「本宿主阶段能不能读」，字段本身归 P1。
    id formatVersionValue = [dictionary objectForKey:@"formatVersion"];
    if (!A2CIsInteger(formatVersionValue)) {
        A2CFail(error, A2PluginContributionErrorField, @"formatVersion",
                @"formatVersion 必填且必须是整数 2 或 3");
        return nil;
    }
    NSInteger formatVersion = [(NSNumber *)formatVersionValue integerValue];
    if (formatVersion < 2 || formatVersion > 3) {
        *error = A2PluginErrorMake(A2PluginErrorFormatVersion, @"formatVersion",
                                   @"formatVersion 为 %ld，本宿主只接受 2 或 3", (long)formatVersion);
        return nil;
    }
    if (formatVersion >= 3 && milestone < A2PluginHostMilestoneP3b) {
        // v3 的 pages / overrides 宿主画不出来。「忽略 pages 继续装」会让用户看到缺页的插件。
        *error = A2PluginErrorMake(A2PluginErrorFormatVersion, @"formatVersion",
                                   @"formatVersion 为 %ld（v3 页面/覆盖模型），当前宿主阶段只支持 2："
                                   @"需要更新版本的 Air2", (long)formatVersion);
        return nil;
    }

    // ② type：P2 宿主没有 JSCore ⇒ js 包拒装（ADR-019）。码必须与 P1 逐字相同。
    //    Step 8 的 html 只承载包内静态页面，不需要 JSCore，P2 起允许。
    id typeValue = [dictionary objectForKey:@"type"];
    if (!A2CIsString(typeValue)) {
        A2CFail(error, A2PluginContributionErrorField, @"type",
                @"type 必填且必须是字符串 json / js / html");
        return nil;
    }
    NSString *typeString = (NSString *)typeValue;
    if (![typeString isEqualToString:@"json"] && ![typeString isEqualToString:@"js"] &&
        ![typeString isEqualToString:@"html"]) {
        *error = A2PluginErrorMake(A2PluginErrorTypeUnsupported, @"type",
                                   @"type「%@」不受支持：当前只接受 json / js / html", typeString);
        return nil;
    }
    if ([typeString isEqualToString:@"js"] && milestone < A2PluginHostMilestoneP3a) {
        *error = A2PluginErrorMake(A2PluginErrorTypeUnsupported, @"type",
                                   @"本宿主阶段（P2，纯 JSON 声明）不能安装 type: js 的插件："
                                   @"没有 JSCore 运行时，装上也永远不会执行。"
                                   @"要代码能力请等 P3a，或把插件改写成纯 JSON");
        return nil;
    }

    // ③ id / version：P1 已校验过；这里只取用，缺失即装配错误。
    id idValue = [dictionary objectForKey:@"id"];
    if (!A2CIsString(idValue) || !A2PluginIsValidIdentifier((NSString *)idValue)) {
        A2CFail(error, A2PluginContributionErrorField, @"id",
                @"贡献点校验要求 manifest 已通过 P1 校验：id 缺失或不合法（%@）",
                idValue ?: @"(nil)");
        return nil;
    }
    NSString *pluginId = (NSString *)idValue;

    id versionValue = [dictionary objectForKey:@"version"];
    if (!A2CIsString(versionValue) || !A2PluginIsValidVersion((NSString *)versionValue)) {
        A2CFail(error, A2PluginContributionErrorField, @"version",
                @"贡献点校验要求 manifest 已通过 P1 校验：version 缺失或不合法（%@）",
                versionValue ?: @"(nil)");
        return nil;
    }
    NSString *pluginVersion = (NSString *)versionValue;

    // ④ 版本区间：minHostVersion / maxHostVersion 是对**宿主**的要求（`PLUGIN-API.md` 第二节）。
    //    semver 比较复用 P1 的 A2PluginCompareVersions —— 字符串比大小会把 1.10.0 判得比 1.9.0 小。
    id air2Value = [dictionary objectForKey:@"air2"];
    NSDictionary *hostRequirement = nil;
    if (air2Value != nil) {
        if (!A2CIsDictionary(air2Value)) {
            A2CFail(error, A2PluginContributionErrorField, @"air2", @"air2 必须是对象");
            return nil;
        }
        id hostValue = [(NSDictionary *)air2Value objectForKey:@"host"];
        if (!A2CIsDictionary(hostValue)) {
            A2CFail(error, A2PluginContributionErrorField, @"air2.host",
                    @"air2.host 必填且必须是对象");
            return nil;
        }
        hostRequirement = (NSDictionary *)hostValue;
    }
    NSString *minHostVersion = nil;
    NSString *maxHostVersion = nil;
    if (hostRequirement != nil) {
        id minValue = [hostRequirement objectForKey:@"minHostVersion"];
        if (minValue != nil) {
            if (!A2CIsString(minValue) || !A2PluginIsValidVersion((NSString *)minValue)) {
                A2CFail(error, A2PluginContributionErrorField, @"air2.host.minHostVersion",
                        @"air2.host.minHostVersion 必须是 x.y.z 形式");
                return nil;
            }
            minHostVersion = (NSString *)minValue;
        }
        id maxValue = [hostRequirement objectForKey:@"maxHostVersion"];
        if (maxValue != nil) {
            if (!A2CIsString(maxValue) || !A2PluginIsValidVersion((NSString *)maxValue)) {
                A2CFail(error, A2PluginContributionErrorField, @"air2.host.maxHostVersion",
                        @"air2.host.maxHostVersion 必须是 x.y.z 形式");
                return nil;
            }
            maxHostVersion = (NSString *)maxValue;
        }
    }
    if (minHostVersion && A2PluginCompareVersions(hostVersion, minHostVersion) < 0) {
        A2CFail(error, A2PluginContributionErrorHostVersionMin, @"air2.host.minHostVersion",
                @"此插件要求 Air2 ≥ %@，当前宿主是 %@", minHostVersion, hostVersion);
        return nil;
    }
    if (maxHostVersion && A2PluginCompareVersions(hostVersion, maxHostVersion) > 0) {
        A2CFail(error, A2PluginContributionErrorHostVersionMax, @"air2.host.maxHostVersion",
                @"此插件声明不支持 Air2 > %@（当前宿主 %@）", maxHostVersion, hostVersion);
        return nil;
    }

    // ⑤ permissions：只用来推导层与判「声明了贡献点却没申请权限」。
    NSMutableArray<NSString *> *permissions = [NSMutableArray array];
    id permissionsValue = [dictionary objectForKey:@"permissions"];
    if (permissionsValue != nil) {
        if (!A2CIsArray(permissionsValue)) {
            A2CFail(error, A2PluginContributionErrorField, @"permissions",
                    @"permissions 必须是数组");
            return nil;
        }
        for (id item in (NSArray *)permissionsValue) {
            if (!A2CIsString(item)) {
                A2CFail(error, A2PluginContributionErrorField, @"permissions",
                        @"permissions 的每一项都必须是字符串");
                return nil;
            }
            [permissions addObject:(NSString *)item];
        }
    }
    A2PluginContributionLayer layer = A2PluginContributionLayerForPermissions(permissions);

    // ⑥ ui：slot / theme。**这两块是 P2 的全部界面表达力。**
    NSInteger uiPriority = 0;
    NSMutableArray<A2PluginSlotContribution *> *slots = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSString *> *themeTokens = [NSMutableDictionary dictionary];
    NSMutableArray<A2PluginPageDescriptor *> *pages = [NSMutableArray array];
    NSMutableArray<NSString *> *diagnostics = [NSMutableArray array];

    id uiValue = [dictionary objectForKey:@"ui"];
    if (uiValue != nil) {
        if (!A2CIsDictionary(uiValue)) {
            A2CFail(error, A2PluginContributionErrorField, @"ui", @"ui 必须是对象");
            return nil;
        }
        NSDictionary *ui = (NSDictionary *)uiValue;

        // 贡献点白名单：ui 下只认 priority / slots / theme（v2）。
        // pages / overrides 是 v3 字段，P1 已经拒过 v2 包里的它们；这里再拦一次是为了
        // 「有人把 P1 的 v3 门放宽了」这种情况不会悄悄漏到本层。
        for (id key in ui) {
            if ([key isEqual:@"priority"] || [key isEqual:@"slots"] || [key isEqual:@"theme"]) continue;
            if ([key isEqual:@"pages"]) {
                if (formatVersion < 3) {
                    *error = A2PluginErrorMake(A2PluginErrorFormatVersion, @"ui.pages",
                                               @"ui.pages 是 formatVersion 3 的字段；v2 包不能声明页面（不做静默升级）");
                    return nil;
                }
                if (milestone < A2PluginHostMilestoneP3b) {
                    A2CFail(error, A2PluginContributionErrorContribUnknown, @"ui.pages",
                            @"ui.pages 是 formatVersion 3 的页面贡献点，本宿主阶段（P3a）不支持");
                    return nil;
                }
                continue;
            }
            if ([key isEqual:@"overrides"]) {
                // 覆盖会隐藏宿主关键入口；P3b 最小版只交付内置静态页面，不做覆盖。
                // 明确拒装，避免「装了但覆盖没生效」的静默缺功能。
                A2CFail(error, A2PluginContributionErrorContribUnknown, @"ui.overrides",
                        @"P3b 最小版尚未实现 ui.overrides；请去掉覆盖声明后重新打包");
                return nil;
            }
            A2CFail(error, A2PluginContributionErrorContribUnknown,
                    [NSString stringWithFormat:@"ui.%@", key],
                    @"未知界面贡献点「ui.%@」：ui 下只允许 priority / slots / theme / pages", key);
            return nil;
        }

        id uiPriorityValue = [ui objectForKey:@"priority"];
        if (uiPriorityValue != nil) {
            if (!A2CIsInteger(uiPriorityValue)) {
                A2CFail(error, A2PluginContributionErrorField, @"ui.priority",
                        @"ui.priority 必须是整数");
                return nil;
            }
            uiPriority = [(NSNumber *)uiPriorityValue integerValue];
            if (uiPriority < -1000 || uiPriority > 1000) {
                A2CFail(error, A2PluginContributionErrorField, @"ui.priority",
                        @"ui.priority 必须在 -1000～1000 之间（得到 %ld）", (long)uiPriority);
                return nil;
            }
        }

        // ⑥a slots
        id slotsValue = [ui objectForKey:@"slots"];
        if (slotsValue != nil) {
            if (!A2CIsArray(slotsValue)) {
                A2CFail(error, A2PluginContributionErrorField, @"ui.slots",
                        @"ui.slots 必须是数组");
                return nil;
            }
            NSArray *slotArray = (NSArray *)slotsValue;
            if (slotArray.count > 64) {
                A2CFail(error, A2PluginContributionErrorField, @"ui.slots",
                        @"ui.slots 最多 64 项（得到 %lu）", (unsigned long)slotArray.count);
                return nil;
            }
            NSUInteger index = 0;
            for (id rawItem in slotArray) {
                NSString *field = [NSString stringWithFormat:@"ui.slots[%lu]", (unsigned long)index];
                A2PluginSlotContribution *contribution = nil;
                if (![self parseSlotItem:rawItem
                                   field:field
                                pluginId:pluginId
                          pluginVersion:pluginVersion
                              uiPriority:uiPriority
                                   layer:layer
                        declarationIndex:index
                                 outItem:&contribution
                             diagnostics:diagnostics
                                   error:error]) {
                    return nil;
                }
                if (contribution != nil) {
                    // ── 去重规则（只有一处实现，注册表与校验共用同一判据）──
                    // ① 同 slot 同 id：内容逐字段相同 ⇒ 合并成一条（作者复制粘贴很常见，
                    //    重复渲染两个一样的按钮没有意义，也不要因为手滑就拒装）；
                    // ② 同 slot 同 id 但内容不同 ⇒ 拒装：宿主无法替作者选「哪一份才是他要的」；
                    // ③ 没有 id 的条目：只有**逐字段完全相同**才合并，否则照常并存
                    //    （同一 slot 放两个不同徽标是合法的，容量规则在渲染侧截断）。
                    A2PluginSlotContribution *existing = nil;
                    if (contribution.identifier != nil) {
                        for (A2PluginSlotContribution *previous in slots) {
                            if ([previous.slot isEqualToString:contribution.slot] &&
                                [previous.identifier isEqualToString:contribution.identifier]) {
                                existing = previous;
                                break;
                            }
                        }
                    } else {
                        for (A2PluginSlotContribution *previous in slots) {
                            if ([previous isIdenticalDeclaration:contribution]) {
                                existing = previous;
                                break;
                            }
                        }
                    }
                    if (existing != nil) {
                        if (![existing isIdenticalDeclaration:contribution]) {
                            A2CFail(error, A2PluginContributionErrorDuplicate, field,
                                    @"%@ 与 ui.slots[%lu] 用同一个 id「%@」声明了两份内容不同的贡献："
                                    @"同 slot 同 id 只能有一份，宿主无法替你选",
                                    field, (unsigned long)existing.declarationIndex,
                                    contribution.identifier);
                            return nil;
                        }
                        [diagnostics addObject:[NSString stringWithFormat:
                            @"%@ 与 ui.slots[%lu] 完全重复，已合并为一条",
                            field, (unsigned long)existing.declarationIndex]];
                    } else {
                        [slots addObject:contribution];
                    }
                }
                index++;
            }
        }

        // ⑥a.2 v3 页面（P3b 最小版：static + 内联 root）
        id pagesValue = [ui objectForKey:@"pages"];
        if (pagesValue != nil) {
            if (formatVersion < 3) {
                *error = A2PluginErrorMake(A2PluginErrorFormatVersion, @"ui.pages",
                                           @"ui.pages 是 formatVersion 3 的字段；v2 包不能声明页面（不做静默升级）");
                return nil;
            }
            if (!A2CIsArray(pagesValue)) {
                A2CFail(error, A2PluginContributionErrorField, @"ui.pages",
                        @"ui.pages 必须是数组");
                return nil;
            }
            NSArray *pageArray = (NSArray *)pagesValue;
            if (pageArray.count > 32) {
                A2CFail(error, A2PluginContributionErrorField, @"ui.pages",
                        @"ui.pages 最多 32 项（得到 %lu）", (unsigned long)pageArray.count);
                return nil;
            }
            NSMutableSet<NSString *> *pageIds = [NSMutableSet set];
            NSUInteger pageIndex = 0;
            for (id rawPage in pageArray) {
                NSString *field = [NSString stringWithFormat:@"ui.pages[%lu]",
                                   (unsigned long)pageIndex];
                A2PluginPageDescriptor *page = nil;
                if (![self parsePageItem:rawPage
                                   field:field
                                pluginId:pluginId
                           pluginVersion:pluginVersion
                         declarationIndex:pageIndex
                                 outPage:&page
                                   error:error]) {
                    return nil;
                }
                if ([pageIds containsObject:page.pageId]) {
                    A2CFail(error, A2PluginContributionErrorDuplicate, field,
                            @"%@ 的页面 id「%@」在同一插件内重复", field, page.pageId);
                    return nil;
                }
                [pageIds addObject:page.pageId];
                [pages addObject:page];
                pageIndex++;
            }

            // P3.1/P3.2 跨页动作：host.openPage 的目标必须在本插件页面 id 集合里；
            // host.setSetting 的 key 必须是本插件声明的 settings.section 设置项。
            // 目标不存在就拒装 —— 不留「点了才知道没页面」的死按钮。
            NSMutableSet<NSString *> *settingsKeys = [NSMutableSet set];
            for (A2PluginSlotContribution *item in slots) {
                if (item.identifier.length > 0 &&
                    [item.slot isEqualToString:@"settings.section"] &&
                    [item.component isEqualToString:@"switch.toggle"]) {
                    [settingsKeys addObject:item.identifier];
                }
            }
            NSUInteger validationIndex = 0;
            for (A2PluginPageDescriptor *page in pages) {
                NSString *pageField = [NSString stringWithFormat:@"ui.pages[%lu].root",
                                       (unsigned long)validationIndex];
                if (![self validatePageActionTargets:page.root
                                               field:pageField
                                             pageIds:pageIds
                                        settingsKeys:settingsKeys
                                               error:error]) {
                    return nil;
                }
                validationIndex++;
            }

            // v3.3：image.asset 必须在 manifest.files 里，且声明大小 ≤8 MB。
            NSMutableDictionary<NSString *, NSNumber *> *declaredFiles = [NSMutableDictionary dictionary];
            id filesValue = dictionary[@"files"];
            if (A2CIsArray(filesValue)) {
                for (id item in (NSArray *)filesValue) {
                    if (!A2CIsDictionary(item)) continue;
                    NSDictionary *file = (NSDictionary *)item;
                    NSString *path = A2CIsString(file[@"path"]) ? file[@"path"] : nil;
                    NSNumber *size = [file[@"size"] isKindOfClass:NSNumber.class] ? file[@"size"] : nil;
                    if (path.length > 0 && size != nil) declaredFiles[path] = size;
                }
            }
            validationIndex = 0;
            for (A2PluginPageDescriptor *page in pages) {
                NSString *pageField = [NSString stringWithFormat:@"ui.pages[%lu].root",
                                       (unsigned long)validationIndex];
                if (![self validatePageAssets:page.root
                                        field:pageField
                                declaredFiles:declaredFiles
                                        error:error]) {
                    return nil;
                }
                NSMutableSet<NSString *> *seenNodeIDs = [NSMutableSet set];
                if (![self validatePageNodeIDs:page.root
                                         field:pageField
                                          seen:seenNodeIDs
                                         error:error]) {
                    return nil;
                }
                validationIndex++;
            }
        }

        // ⑥b theme.tokens
        id themeValue = [ui objectForKey:@"theme"];
        if (themeValue != nil) {
            if (!A2CIsDictionary(themeValue)) {
                A2CFail(error, A2PluginContributionErrorField, @"ui.theme",
                        @"ui.theme 必须是对象");
                return nil;
            }
            NSDictionary *theme = (NSDictionary *)themeValue;
            for (id key in theme) {
                if (![key isEqual:@"tokens"]) {
                    A2CFail(error, A2PluginContributionErrorContribUnknown,
                            [NSString stringWithFormat:@"ui.theme.%@", key],
                            @"未知主题贡献点「ui.theme.%@」：只允许 tokens", key);
                    return nil;
                }
            }
            id tokensValue = [theme objectForKey:@"tokens"];
            if (tokensValue != nil) {
                if (!A2CIsDictionary(tokensValue)) {
                    A2CFail(error, A2PluginContributionErrorField, @"ui.theme.tokens",
                            @"ui.theme.tokens 必须是对象");
                    return nil;
                }
                NSDictionary *tokens = (NSDictionary *)tokensValue;
                if (tokens.count == 0) {
                    A2CFail(error, A2PluginContributionErrorField, @"ui.theme.tokens",
                            @"ui.theme.tokens 至少要有一项（空对象等于什么都没声明）");
                    return nil;
                }
                if (tokens.count > 64) {
                    A2CFail(error, A2PluginContributionErrorField, @"ui.theme.tokens",
                            @"ui.theme.tokens 最多 64 项（得到 %lu）", (unsigned long)tokens.count);
                    return nil;
                }
                for (id tokenKey in tokens) {
                    if (!A2CIsString(tokenKey) ||
                        !A2CIsDottedLowerIdentifier((NSString *)tokenKey, NO, 64)) {
                        A2CFail(error, A2PluginContributionErrorField, @"ui.theme.tokens",
                                @"主题 token 名「%@」不合法：必须是小写点分标识（如 color.accent）",
                                tokenKey);
                        return nil;
                    }
                    id tokenValue = [tokens objectForKey:tokenKey];
                    if (!A2CIsString(tokenValue) || [(NSString *)tokenValue length] > 32) {
                        A2CFail(error, A2PluginContributionErrorField,
                                [NSString stringWithFormat:@"ui.theme.tokens.%@", tokenKey],
                                @"主题 token「%@」的值必须是长度 ≤32 的字符串", tokenKey);
                        return nil;
                    }
                    if (!A2PluginIsKnownThemeToken((NSString *)tokenKey)) {
                        // ADR-018 决策 5：未知 token 忽略 + 诊断，**不拒载**。
                        // 顺手给一个「是不是想写 …」 —— 最常见的错是把 MD3 角色原样搬过来
                        // （`color.surfacecontainerhigh`），光说「未知」作者得自己去猜写法。
                        NSString *suggestion = A2CSuggestThemeToken((NSString *)tokenKey);
                        if (suggestion != nil) {
                            [diagnostics addObject:[NSString stringWithFormat:
                                @"未知主题 token「%@」已忽略（是不是想写「%@」？）",
                                tokenKey, suggestion]];
                        } else {
                            [diagnostics addObject:[NSString stringWithFormat:
                                @"未知主题 token「%@」已忽略（宿主词表里没有它）", tokenKey]];
                        }
                        continue;
                    }
                    if (!A2CIsHexColor((NSString *)tokenValue)) {
                        A2CFail(error, A2PluginContributionErrorField,
                                [NSString stringWithFormat:@"ui.theme.tokens.%@", tokenKey],
                                @"主题 token「%@」的值「%@」不是 #RRGGBB 颜色",
                                tokenKey, tokenValue);
                        return nil;
                    }
                    [themeTokens setObject:(NSString *)tokenValue forKey:(NSString *)tokenKey];
                }
            }
        }
    }

    // ⑦ contributes：数据层贡献（versionDecorate / downloadSources / versionFilter）
    A2PluginVersionDecoration *decoration = nil;
    NSArray<A2PluginDownloadSource *> *downloadSources = @[];
    A2PluginVersionFilter *versionFilter = nil;
    id contributesValue = [dictionary objectForKey:@"contributes"];
    if (contributesValue != nil) {
        if (!A2CIsDictionary(contributesValue)) {
            A2CFail(error, A2PluginContributionErrorField, @"contributes",
                    @"contributes 必须是对象");
            return nil;
        }
        NSDictionary *contributes = (NSDictionary *)contributesValue;
        for (id key in contributes) {
            if ([key isEqual:@"versionDecorate"]) continue;
            if ([key isEqual:@"downloadSources"]) {
                if (![self parseDownloadSources:contributes[key]
                                        pluginId:pluginId
                                      outSources:&downloadSources
                                           error:error]) {
                    return nil;
                }
                continue;
            }
            if ([key isEqual:@"versionFilter"]) {
                if (![self parseVersionFilter:contributes[key]
                                     pluginId:pluginId
                                    outFilter:&versionFilter
                                        error:error]) {
                    return nil;
                }
                continue;
            }
            A2CFail(error, A2PluginContributionErrorContribUnknown,
                    [NSString stringWithFormat:@"contributes.%@", key],
                    @"未知数据层贡献点「contributes.%@」：只允许 versionDecorate / "
                    @"downloadSources / versionFilter", key);
            return nil;
        }
        id decorateValue = [contributes objectForKey:@"versionDecorate"];
        if (decorateValue != nil) {
            if (!A2CIsDictionary(decorateValue)) {
                A2CFail(error, A2PluginContributionErrorField, @"contributes.versionDecorate",
                        @"contributes.versionDecorate 必须是对象");
                return nil;
            }
            if (![self parseVersionDecorate:(NSDictionary *)decorateValue
                                   pluginId:pluginId
                              pluginVersion:pluginVersion
                                     layer:layer
                                  priority:uiPriority
                                    outDec:&decoration
                                     error:error]) {
                return nil;
            }
        }
    }

    // ⑧ 声明了贡献点却没申请对应权限 ⇒ 作者的错误（宿主不会渲染没授权的贡献）。
    //    放在最后判：前面的字段错比权限错更基础，先报更具体的那条。
    if (![permissions containsObject:@"ui.contribute"]) {
        if (slots.count > 0) {
            A2CFail(error, A2PluginContributionErrorContribPermission, @"permissions",
                    @"ui.slots 声明了 %lu 条贡献，但没有申请 ui.contribute 权限："
                    @"宿主不会渲染未授权插件的界面贡献",
                    (unsigned long)slots.count);
            return nil;
        }
        if (themeTokens.count > 0) {
            A2CFail(error, A2PluginContributionErrorContribPermission, @"permissions",
                    @"ui.theme 覆盖了 %lu 个主题 token，但没有申请 ui.contribute 权限",
                    (unsigned long)themeTokens.count);
            return nil;
        }
        if (pages.count > 0) {
            A2CFail(error, A2PluginContributionErrorContribPermission, @"permissions",
                    @"ui.pages 声明了 %lu 个页面，但没有申请 ui.contribute 权限",
                    (unsigned long)pages.count);
            return nil;
        }
    }
    if (decoration != nil && ![permissions containsObject:@"version.decorate"]) {
        A2CFail(error, A2PluginContributionErrorContribPermission, @"permissions",
                @"contributes.versionDecorate 声明了版本行装饰，但没有申请 version.decorate 权限");
        return nil;
    }
    if (downloadSources.count > 0 && ![permissions containsObject:@"download.source"]) {
        A2CFail(error, A2PluginContributionErrorContribPermission, @"permissions",
                @"contributes.downloadSources 需要 download.source 权限");
        return nil;
    }
    if (versionFilter != nil && ![permissions containsObject:@"version.filter"]) {
        A2CFail(error, A2PluginContributionErrorContribPermission, @"permissions",
                @"contributes.versionFilter 需要 version.filter 权限");
        return nil;
    }

    A2PluginContributionSet *set = [[A2PluginContributionSet alloc] init];
    set.pluginId = pluginId;
    set.pluginVersion = pluginVersion;
    set.priority = uiPriority;
    set.layer = layer;
    set.slotContributions = [NSArray arrayWithArray:slots];
    set.themeTokens = [NSDictionary dictionaryWithDictionary:themeTokens];
    set.versionDecoration = decoration;
    set.downloadSources = downloadSources;
    set.versionFilter = versionFilter;
    set.pages = [NSArray arrayWithArray:pages];
    set.diagnostics = [NSArray arrayWithArray:diagnostics];
    return set;
}

#pragma mark 单项解析

/// 解析并校验一条 `ui.slots[]`。去重规则在这里落地：
///  · 逐字段相同（同 slot、同 id、同组件、同优先级、同文案/动作）⇒ 合并，只留第一条；
///  · 同 `(slot, id)` 但内容不同 ⇒ `E_CONTRIB_DUPLICATE`（宿主无法替作者选一份）。
/// `settings.section` 额外要求 `id`：宿主拿它做开关值的持久化键，没键就没法存。
+ (BOOL)parseSlotItem:(id)rawItem
                field:(NSString *)field
             pluginId:(NSString *)pluginId
        pluginVersion:(NSString *)pluginVersion
            uiPriority:(NSInteger)uiPriority
                 layer:(A2PluginContributionLayer)layer
       declarationIndex:(NSUInteger)index
              outItem:(A2PluginSlotContribution **)outItem
          diagnostics:(NSMutableArray<NSString *> *)diagnostics
                error:(NSError **)error {
    if (!A2CIsDictionary(rawItem)) {
        A2CFail(error, A2PluginContributionErrorField, field, @"%@ 必须是对象", field);
        return NO;
    }
    NSDictionary *item = (NSDictionary *)rawItem;

    NSSet *allowedKeys = [NSSet setWithArray:@[
        @"slot", @"component", @"id", @"icon", @"label", @"action",
        @"binding", @"visibleWhen", @"enabledWhen", @"priority",
    ]];
    for (id key in item) {
        if (![key isKindOfClass:NSString.class] || ![allowedKeys containsObject:key]) {
            A2CFail(error, A2PluginContributionErrorField, field,
                    @"%@ 出现未知字段「%@」：允许 slot / component / id / icon / label / "
                    @"action / binding / visibleWhen / enabledWhen / priority",
                    field, key);
            return NO;
        }
    }

    id slotValue = [item objectForKey:@"slot"];
    if (!A2CIsString(slotValue)) {
        A2CFail(error, A2PluginContributionErrorField, [field stringByAppendingString:@".slot"],
                @"%@.slot 必填且必须是字符串", field);
        return NO;
    }
    NSString *slot = (NSString *)slotValue;
    if (!A2PluginIsKnownSlotName(slot)) {
        if ([A2CV3OnlySlots() containsObject:slot]) {
            A2CFail(error, A2PluginContributionErrorSlotUnknown,
                    [field stringByAppendingString:@".slot"],
                    @"%@.slot「%@」是 formatVersion 3 的页面 slot，v2 纯 JSON 插件不能用；"
                    @"要用整页请在 P3b 用 v3 包声明", field, slot);
            return NO;
        }
        A2CFail(error, A2PluginContributionErrorSlotUnknown,
                [field stringByAppendingString:@".slot"],
                @"%@.slot「%@」不在宿主词表里：只接受 home.toolbar.action / home.card.badge / "
                @"versions.list.badge / version.detail.header / settings.section / "
                @"home.section / home.card / launch.overlay", field, slot);
        return NO;
    }

    id componentValue = [item objectForKey:@"component"];
    if (!A2CIsString(componentValue)) {
        A2CFail(error, A2PluginContributionErrorField,
                [field stringByAppendingString:@".component"],
                @"%@.component 必填且必须是语义组件名", field);
        return NO;
    }
    NSString *component = (NSString *)componentValue;
    if (!A2PluginIsKnownComponentName(component)) {
        A2CFail(error, A2PluginContributionErrorComponentUnknown,
                [field stringByAppendingString:@".component"],
                @"%@.component「%@」不是 v2 的语义组件：只接受 text.label / text.caption / "
                @"button.primary / button.secondary / switch.toggle / list.row / badge.status / "
                @"icon.glyph / divider / spacer（容器与 v3 组件属页面模型）", field, component);
        return NO;
    }

    NSString *identifier = nil;
    id idValue = [item objectForKey:@"id"];
    if (idValue != nil) {
        if (!A2CIsString(idValue) || !A2CIsEntryIdentifier((NSString *)idValue)) {
            A2CFail(error, A2PluginContributionErrorField, [field stringByAppendingString:@".id"],
                    @"%@.id 必须是小写字母开头、只含 a-z 0-9 . _ - 的 1～64 字符串", field);
            return NO;
        }
        identifier = (NSString *)idValue;
    }
    if ([slot isEqualToString:@"settings.section"] && identifier == nil) {
        A2CFail(error, A2PluginContributionErrorField,
                [field stringByAppendingString:@".id"],
                @"%@ 放进 settings.section 时必须写 id：宿主用它做开关值的持久化键，"
                @"没键就没法记住用户的选择", field);
        return NO;
    }
    if ([slot isEqualToString:@"home.card"] && identifier == nil) {
        // 主页卡片靠 (pluginId, id) 记住「哪张卡已经加过了」：没有 id 就无法去重，
        // 用户点两次会得到两张一模一样的卡，也没法在卸载后对回它。
        A2CFail(error, A2PluginContributionErrorField,
                [field stringByAppendingString:@".id"],
                @"%@ 放进 home.card 时必须写 id：宿主用它记住「这张卡是否已经在用户主页上」",
                field);
        return NO;
    }

    NSString *icon = nil;
    id iconValue = [item objectForKey:@"icon"];
    if (iconValue != nil) {
        if (!A2CIsString(iconValue) || !A2CIsDottedLowerIdentifier((NSString *)iconValue, YES, 64)) {
            A2CFail(error, A2PluginContributionErrorField, [field stringByAppendingString:@".icon"],
                    @"%@.icon 必须是语义图标 ID（如 action.download），不是图片路径", field);
            return NO;
        }
        icon = (NSString *)iconValue;
    }

    NSString *labelI18n = nil;
    NSString *labelText = nil;
    id labelValue = [item objectForKey:@"label"];
    if (labelValue != nil) {
        if (![self parseLocalizedText:labelValue
                                field:[field stringByAppendingString:@".label"]
                              outI18n:&labelI18n
                              outText:&labelText
                                error:error]) {
            return NO;
        }
    }

    NSString *actionId = nil;
    id actionValue = [item objectForKey:@"action"];
    if (actionValue != nil) {
        if (![self parseAction:actionValue
                         field:[field stringByAppendingString:@".action"]
                       outId:&actionId
                         error:error]) {
            return NO;
        }
    }

    id bindingValue = [item objectForKey:@"binding"];
    if (bindingValue != nil) {
        if (!A2CIsString(bindingValue) || !A2CIsBindingPath((NSString *)bindingValue)) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".binding"],
                    @"%@.binding 必须是 state.* 或 item.* 的只读绑定路径", field);
            return NO;
        }
    }
    for (NSString *conditionKey in @[@"visibleWhen", @"enabledWhen"]) {
        id conditionValue = [item objectForKey:conditionKey];
        if (conditionValue == nil) continue;
        // 只做**形状**校验：单条比较（binding + 一个算子）。条件求值属 P3b 页面模型；
        // 纯 JSON 插件的绑定恒为空值，条件永远按「不满足」处理。
        BOOL shaped = NO;
        if (A2CIsDictionary(conditionValue)) {
            NSDictionary *condition = (NSDictionary *)conditionValue;
            shaped = A2CIsString([condition objectForKey:@"binding"]) &&
                     ([condition objectForKey:@"equals"] != nil ||
                      [condition objectForKey:@"notEquals"] != nil ||
                      [condition objectForKey:@"in"] != nil ||
                      [condition objectForKey:@"exists"] != nil);
        }
        if (!shaped) {
            A2CFail(error, A2PluginContributionErrorField,
                    [NSString stringWithFormat:@"%@.%@", field, conditionKey],
                    @"%@.%@ 必须是带 binding 的单条比较对象（binding + equals/notEquals/in/exists 之一）",
                    field, conditionKey);
            return NO;
        }
    }

    NSInteger priority = 0;   // schema 的默认值；不跟随 ui.priority（那是插件级排序键）
    id priorityValue = [item objectForKey:@"priority"];
    if (priorityValue != nil) {
        if (!A2CIsInteger(priorityValue)) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".priority"],
                    @"%@.priority 必须是整数", field);
            return NO;
        }
        priority = [(NSNumber *)priorityValue integerValue];
        if (priority < -1000 || priority > 1000) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".priority"],
                    @"%@.priority 必须在 -1000～1000 之间（得到 %ld）", field, (long)priority);
            return NO;
        }
    }

    A2PluginSlotContribution *contribution = [[A2PluginSlotContribution alloc] init];
    contribution.pluginId = pluginId;
    contribution.pluginVersion = pluginVersion;
    contribution.slot = slot;
    contribution.component = component;
    contribution.identifier = identifier;
    contribution.icon = icon;
    contribution.labelI18n = labelI18n;
    contribution.labelText = labelText;
    contribution.actionId = actionId;
    contribution.priority = priority;
    contribution.pluginPriority = uiPriority;
    contribution.layer = layer;
    contribution.declarationIndex = index;

    *outItem = contribution;
    return YES;
}

+ (BOOL)parsePageItem:(id)rawItem
                field:(NSString *)field
             pluginId:(NSString *)pluginId
        pluginVersion:(NSString *)pluginVersion
      declarationIndex:(NSUInteger)index
              outPage:(A2PluginPageDescriptor **)outPage
                error:(NSError **)error {
    if (!A2CIsDictionary(rawItem)) {
        A2CFail(error, A2PluginContributionErrorField, field, @"%@ 必须是对象", field);
        return NO;
    }
    NSDictionary *item = (NSDictionary *)rawItem;
    NSSet *allowedKeys = [NSSet setWithArray:@[
        @"id", @"slot", @"title", @"icon", @"mode", @"root", @"priority",
    ]];
    for (id key in item) {
        if (![key isKindOfClass:NSString.class] || ![allowedKeys containsObject:key]) {
            A2CFail(error, A2PluginContributionErrorField, field,
                    @"%@ 出现未知字段「%@」：P3b 最小版只允许 id / slot / title / icon / "
                    @"mode / root / priority（source / state / binding 等未接）", field, key);
            return NO;
        }
    }

    id idValue = item[@"id"];
    if (!A2CIsString(idValue) || !A2CIsEntryIdentifier((NSString *)idValue)) {
        A2CFail(error, A2PluginContributionErrorField, [field stringByAppendingString:@".id"],
                @"%@.id 必须是页面 id（小写字母开头，1～64 字符）", field);
        return NO;
    }
    NSString *pageId = (NSString *)idValue;

    id slotValue = item[@"slot"];
    if (!A2CIsString(slotValue) ||
        !([slotValue isEqual:@"home.page"] || [slotValue isEqual:@"versions.list.page"])) {
        A2CFail(error, A2PluginContributionErrorField, [field stringByAppendingString:@".slot"],
                @"%@.slot 只接受 home.page / versions.list.page", field);
        return NO;
    }
    NSString *slot = (NSString *)slotValue;

    NSError *titleError = nil;
    NSString *titleI18n = nil;
    NSString *titleText = nil;
    if (![self parseLocalizedText:item[@"title"]
                            field:[field stringByAppendingString:@".title"]
                          outI18n:&titleI18n
                          outText:&titleText
                            error:&titleError]) {
        if (error) *error = titleError;
        return NO;
    }
    if (titleI18n.length == 0 && titleText.length == 0) {
        A2CFail(error, A2PluginContributionErrorField,
                [field stringByAppendingString:@".title"],
                @"%@.title 必须提供 text 或 i18n", field);
        return NO;
    }

    id iconValue = item[@"icon"];
    if (iconValue != nil &&
        (!A2CIsString(iconValue) ||
         !A2CIsDottedLowerIdentifier((NSString *)iconValue, YES, 64))) {
        A2CFail(error, A2PluginContributionErrorField, [field stringByAppendingString:@".icon"],
                @"%@.icon 必须是语义图标 ID", field);
        return NO;
    }

    id modeValue = item[@"mode"];
    if (!A2CIsString(modeValue) || ![(NSString *)modeValue isEqualToString:@"static"]) {
        A2CFail(error, A2PluginContributionErrorField, [field stringByAppendingString:@".mode"],
                @"P3b 最小版只支持 mode=\"static\"；动态 render 页面尚未接线");
        return NO;
    }

    id rootValue = item[@"root"];
    if (!A2CIsDictionary(rootValue)) {
        A2CFail(error, A2PluginContributionErrorField, [field stringByAppendingString:@".root"],
                @"static 页面必须提供内联 root 组件树");
        return NO;
    }
    NSUInteger nodeCount = 0;
    NSError *nodeError = nil;
    if (![self validatePageNode:rootValue
                          field:[field stringByAppendingString:@".root"]
                          depth:1
                      nodeCount:&nodeCount
                          error:&nodeError]) {
        if (error) *error = nodeError;
        return NO;
    }

    NSInteger priority = 0;
    id priorityValue = item[@"priority"];
    if (priorityValue != nil) {
        if (!A2CIsInteger(priorityValue)) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".priority"],
                    @"%@.priority 必须是整数", field);
            return NO;
        }
        priority = [(NSNumber *)priorityValue integerValue];
        if (priority < -1000 || priority > 1000) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".priority"],
                    @"%@.priority 必须在 -1000～1000 之间", field);
            return NO;
        }
    }

    A2PluginPageDescriptor *page = [A2PluginPageDescriptor new];
    page.pluginId = pluginId;
    page.pluginVersion = pluginVersion;
    page.pageId = pageId;
    page.slot = slot;
    page.titleI18n = titleI18n;
    page.titleText = titleText;
    page.icon = A2CIsString(iconValue) ? (NSString *)iconValue : nil;
    page.root = (NSDictionary *)rootValue;
    page.priority = priority;
    page.declarationIndex = index;
    *outPage = page;
    return YES;
}

+ (BOOL)validatePageNode:(id)rawNode
                   field:(NSString *)field
                   depth:(NSUInteger)depth
               nodeCount:(NSUInteger *)nodeCount
                   error:(NSError **)error {
    if (!A2CIsDictionary(rawNode)) {
        A2CFail(error, A2PluginContributionErrorField, field, @"%@ 必须是组件对象", field);
        return NO;
    }
    if (depth > 12) {
        A2CFail(error, A2PluginContributionErrorField, field, @"页面组件树深度不能超过 12");
        return NO;
    }
    *nodeCount += 1;
    if (*nodeCount > 500) {
        A2CFail(error, A2PluginContributionErrorField, field, @"单页组件节点不能超过 500");
        return NO;
    }

    NSDictionary *node = (NSDictionary *)rawNode;
    NSSet *allowedKeys = [NSSet setWithArray:@[
        @"component", @"id", @"label", @"icon", @"action", @"children", @"value", @"maxLines",
        @"binding", @"asset", @"items", @"itemTemplate", @"columns", @"setting",
    ]];
    for (id key in node) {
        if (![key isKindOfClass:NSString.class] || ![allowedKeys containsObject:key]) {
            A2CFail(error, A2PluginContributionErrorField, field,
                    @"%@ 出现未知字段「%@」：静态页只允许已声明的组件字段（image.asset / list 也走同一白名单）",
                    field, key);
            return NO;
        }
    }

    id componentValue = node[@"component"];
    if (!A2CIsString(componentValue)) {
        A2CFail(error, A2PluginContributionErrorField,
                [field stringByAppendingString:@".component"], @"%@.component 必填", field);
        return NO;
    }
    NSString *component = (NSString *)componentValue;
    if ([component isEqualToString:@"text.field"] ||
        [component isEqualToString:@"select.menu"]) {
        A2CFail(error, A2PluginContributionErrorComponentUnknown,
                [field stringByAppendingString:@".component"],
                @"%@ 需要可变 state / onAction；静态页没有 JS state，本宿主不接假控件", component);
        return NO;
    }
    BOOL container = [A2CPageContainers() containsObject:component];
    BOOL leaf = [A2CPageLeaves() containsObject:component];
    BOOL listComponent = [component isEqualToString:@"list"];
    if (!container && !leaf && !listComponent) {
        A2CFail(error, A2PluginContributionErrorComponentUnknown,
                [field stringByAppendingString:@".component"],
                @"%@.component「%@」不在 P3b 静态页词表内", field, component);
        return NO;
    }
    NSSet<NSString *> *componentFields = A2CPageAllowedFields(component);
    for (id key in node) {
        if (componentFields == nil || ![componentFields containsObject:key]) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingFormat:@".%@", key],
                    @"%@ 的字段「%@」不属于该组件（静态页严格按组件字段表校验）",
                    component, key);
            return NO;
        }
    }

    id identifierValue = node[@"id"];
    if (identifierValue != nil &&
        (!A2CIsString(identifierValue) ||
         !A2CIsEntryIdentifier((NSString *)identifierValue))) {
        A2CFail(error, A2PluginContributionErrorField,
                [field stringByAppendingString:@".id"],
                @"%@.id 必须是页面内唯一的小写标识", field);
        return NO;
    }

    // v3.3：静态 list —— items 是安装期写死的数组，itemTemplate 是同一套组件树。
    if (listComponent) {
        if (node[@"children"] != nil || node[@"label"] != nil || node[@"action"] != nil ||
            node[@"binding"] != nil) {
            A2CFail(error, A2PluginContributionErrorField, field,
                    @"list 只允许 id / items / itemTemplate（不接受 children / label / action / binding）");
            return NO;
        }
        id itemsValue = node[@"items"];
        if (!A2CIsArray(itemsValue) || [(NSArray *)itemsValue count] == 0 ||
            [(NSArray *)itemsValue count] > 64) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".items"],
                    @"list.items 必须是 1～64 项的静态数组");
            return NO;
        }
        NSArray *items = (NSArray *)itemsValue;
        for (NSUInteger itemIndex = 0; itemIndex < items.count; itemIndex++) {
            id rawItem = items[itemIndex];
            if (!A2CIsDictionary(rawItem) || [(NSDictionary *)rawItem count] == 0 ||
                [(NSDictionary *)rawItem count] > 16) {
                A2CFail(error, A2PluginContributionErrorField,
                        [NSString stringWithFormat:@"%@.items[%lu]", field,
                         (unsigned long)itemIndex],
                        @"list.items 的每一项必须是非空对象，最多 16 个键");
                return NO;
            }
            for (id key in (NSDictionary *)rawItem) {
                if (!A2CIsString(key) || !A2CIsScalar(((NSDictionary *)rawItem)[key])) {
                    A2CFail(error, A2PluginContributionErrorField,
                            [NSString stringWithFormat:@"%@.items[%lu].%@", field,
                             (unsigned long)itemIndex, key],
                            @"list.items 的字段名必须是字符串、值只能是标量");
                    return NO;
                }
            }
        }
        NSData *itemsData = [NSJSONSerialization dataWithJSONObject:items options:0 error:nil];
        if (itemsData.length > 16 * 1024) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".items"],
                    @"list.items 序列化后不能超过 16 KB");
            return NO;
        }
        id templateValue = node[@"itemTemplate"];
        if (!A2CIsDictionary(templateValue)) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".itemTemplate"],
                    @"list.itemTemplate 必须是组件对象");
            return NO;
        }
        NSUInteger templateNodes = 0;
        if (![self validatePageNode:templateValue
                              field:[field stringByAppendingString:@".itemTemplate"]
                              depth:7
                          nodeCount:&templateNodes
                              error:error]) {
            return NO;
        }
        if (templateNodes > 50) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".itemTemplate"],
                    @"list.itemTemplate 最多 50 个节点");
            return NO;
        }
        return YES;
    }

    // v3.4：静态 progress 只接受安装期固定 value（0–1），不接受 JS 绑定。
    if ([component isEqualToString:@"progress.linear"]) {
        id value = node[@"value"];
        if (![value isKindOfClass:NSNumber.class] ||
            [value doubleValue] < 0.0 || [value doubleValue] > 1.0) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".value"],
                    @"progress.linear 的 value 必须是 0～1 的数字");
            return NO;
        }
        if (node[@"label"] != nil) {
            NSError *labelError = nil;
            NSString *i18n = nil;
            NSString *text = nil;
            if (![self parseLocalizedText:node[@"label"]
                                    field:[field stringByAppendingString:@".label"]
                                  outI18n:&i18n outText:&text error:&labelError]) {
                if (error) *error = labelError;
                return NO;
            }
        }
        return YES;
    }

    // v3.4：静态 switch 用 setting 直接读写宿主 settings.section 布尔值；
    // 不伪造 state.binding/action（那是动态页面契约，本宿主未接）。
    if ([component isEqualToString:@"switch.toggle"]) {
        id settingValue = node[@"setting"];
        if (!A2CIsString(settingValue) || !A2CIsEntryIdentifier((NSString *)settingValue)) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".setting"],
                    @"静态 switch.toggle 必须提供合法的 setting 键");
            return NO;
        }
        NSError *labelError = nil;
        NSString *i18n = nil;
        NSString *text = nil;
        if (![self parseLocalizedText:node[@"label"]
                                field:[field stringByAppendingString:@".label"]
                              outI18n:&i18n outText:&text error:&labelError]) {
            if (error) *error = labelError;
            return NO;
        }
        if (i18n.length == 0 && text.length == 0) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".label"],
                    @"静态 switch.toggle 必须有 label");
            return NO;
        }
        return YES;
    }

    // v3.3：包内静态图片。路径形状在这里校验；manifest.files 的存在性/大小在
    // setWithManifestDictionary 的后置扫描里核对（两份清单必须同时成立）。
    if ([component isEqualToString:@"image.asset"]) {
        for (id key in node) {
            if (![key isEqual:@"component"] && ![key isEqual:@"id"] && ![key isEqual:@"asset"]) {
                A2CFail(error, A2PluginContributionErrorField,
                        [field stringByAppendingFormat:@".%@", key],
                        @"image.asset 只允许 component / id / asset");
                return NO;
            }
        }
        id assetValue = node[@"asset"];
        NSString *asset = A2CIsString(assetValue) ? (NSString *)assetValue : nil;
        NSString *extension = asset.pathExtension.lowercaseString;
        BOOL safe = asset.length > 0 && asset.length <= 255 &&
                    [asset hasPrefix:@"assets/"] && ![asset containsString:@"\\"] &&
                    ![asset containsString:@".."] &&
                    ([extension isEqualToString:@"png"] ||
                     [extension isEqualToString:@"jpg"] ||
                     [extension isEqualToString:@"jpeg"]);
        if (!safe) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".asset"],
                    @"image.asset 只接受 assets/ 下的 png / jpg / jpeg 相对路径（禁止远程 / 绝对路径 / ..）");
            return NO;
        }
        return YES;
    }

    if (container) {
        id childrenValue = node[@"children"];
        if (!A2CIsArray(childrenValue)) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".children"],
                    @"%@ 是容器，必须提供 children 数组", component);
            return NO;
        }
        NSArray *children = (NSArray *)childrenValue;
        if ([component isEqualToString:@"grid"]) {
            id columnsValue = node[@"columns"] ?: @1;
            if (!A2CIsInteger(columnsValue) ||
                [columnsValue integerValue] < 1 || [columnsValue integerValue] > 4) {
                A2CFail(error, A2PluginContributionErrorField,
                        [field stringByAppendingString:@".columns"],
                        @"grid.columns 只允许 1～4");
                return NO;
            }
        }
        NSUInteger limit = [component isEqualToString:@"row"] ? 16 :
                           ([component isEqualToString:@"list.row"] ? 8 :
                            ([component isEqualToString:@"grid"] ? 24 : 64));
        if (children.count > limit) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".children"],
                    @"%@ 的子节点最多 %lu 个", component, (unsigned long)limit);
            return NO;
        }
        if ([component isEqualToString:@"scroll"] && children.count > 1) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".children"],
                    @"scroll 只能有一个子节点");
            return NO;
        }
        if ([component isEqualToString:@"section"] && node[@"label"] == nil) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".label"], @"section 必须有 label");
            return NO;
        }
        if (node[@"label"] != nil) {
            NSString *i18n = nil;
            NSString *text = nil;
            NSError *labelError = nil;
            if (![self parseLocalizedText:node[@"label"]
                                    field:[field stringByAppendingString:@".label"]
                                  outI18n:&i18n
                                  outText:&text
                                    error:&labelError]) {
                if (error) *error = labelError;
                return NO;
            }
        }
        for (NSUInteger i = 0; i < children.count; i++) {
            NSString *childField = [NSString stringWithFormat:@"%@.children[%lu]",
                                    field, (unsigned long)i];
            if (![self validatePageNode:children[i]
                                  field:childField
                                  depth:depth + 1
                              nodeCount:nodeCount
                                  error:error]) {
                return NO;
            }
        }
        return YES;
    }

    if (node[@"children"] != nil) {
        A2CFail(error, A2PluginContributionErrorField,
                [field stringByAppendingString:@".children"],
                @"%@ 是叶子组件，不能有 children", component);
        return NO;
    }

    BOOL isTextComponent = [component hasPrefix:@"text."];
    id bindingValue = node[@"binding"];
    BOOL hasBinding = (bindingValue != nil);
    if (hasBinding) {
        // v3.2：只读绑定只挂在 text.* 上；按钮 / 徽标 / 图标走 label 字面量。
        if (!isTextComponent) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".binding"],
                    @"%@ 不支持 binding：v3.2 只允许 text.* 显示只读绑定", component);
            return NO;
        }
        if (!A2CIsString(bindingValue) ||
            ![A2PluginPageBinding isValidBinding:(NSString *)bindingValue]) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".binding"],
                    @"%@.binding 不合法：只支持 air2.settings.get(key) / "
                    @"air2.plugin.version / air2.currentVersion.name", field);
            return NO;
        }
        if (node[@"label"] != nil) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".label"],
                    @"%@ 的 label 与 binding 二选一，不能同时出现", component);
            return NO;
        }
    }

    BOOL needsLabel = (isTextComponent && !hasBinding) ||
                      [component hasPrefix:@"button."] ||
                      [component isEqualToString:@"badge.status"];
    NSString *labelI18n = nil;
    NSString *labelText = nil;
    if (needsLabel) {
        NSError *labelError = nil;
        if (![self parseLocalizedText:node[@"label"]
                                field:[field stringByAppendingString:@".label"]
                              outI18n:&labelI18n
                              outText:&labelText
                                error:&labelError]) {
            if (error) *error = labelError;
            return NO;
        }
        if (labelI18n.length == 0 && labelText.length == 0) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".label"],
                    @"%@ 必须有 label", component);
            return NO;
        }
        if (labelText.length > 256) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".label"],
                    @"%@ 的 label 不能超过 256 字符", component);
            return NO;
        }
    } else if (node[@"label"] != nil) {
        A2CFail(error, A2PluginContributionErrorField,
                [field stringByAppendingString:@".label"], @"%@ 不接受 label", component);
        return NO;
    }

    if ([component isEqualToString:@"icon.glyph"]) {
        id iconValue = node[@"icon"];
        if (!A2CIsString(iconValue) ||
            !A2CIsDottedLowerIdentifier((NSString *)iconValue, YES, 64)) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".icon"],
                    @"icon.glyph 必须有合法语义图标 ID");
            return NO;
        }
    }
    if ([component isEqualToString:@"spacer"]) {
        id value = node[@"value"];
        if (!A2CIsInteger(value) ||
            !([value isEqual:@8] || [value isEqual:@16] || [value isEqual:@24])) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".value"],
                    @"spacer 的 value 只允许 8 / 16 / 24");
            return NO;
        }
    }
    if ([component isEqualToString:@"badge.status"] && labelText.length > 12) {
        A2CFail(error, A2PluginContributionErrorField,
                [field stringByAppendingString:@".label"],
                @"badge.status 的文案不能超过 12 字符");
        return NO;
    }
    if (node[@"maxLines"] != nil) {
        id value = node[@"maxLines"];
        if (!A2CIsInteger(value) || [value integerValue] < 1 || [value integerValue] > 8) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".maxLines"],
                    @"maxLines 只允许 1～8");
            return NO;
        }
    }
    if (node[@"action"] != nil) {
        if (![component hasPrefix:@"button."]) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".action"],
                    @"只有 button.* 可以带 action");
            return NO;
        }
        NSString *actionId = nil;
        NSError *actionError = nil;
        if (![self parseAction:node[@"action"]
                         field:[field stringByAppendingString:@".action"]
                         outId:&actionId
                         error:&actionError]) {
            if (error) *error = actionError;
            return NO;
        }
        static NSSet<NSString *> *allowedActions = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            allowedActions = [NSSet setWithArray:@[
                @"host.close", @"host.openPage", @"host.toast", @"host.setSetting",
            ]];
        });
        if (![allowedActions containsObject:actionId]) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".action.id"],
                    @"静态页动作只允许 host.close / host.openPage / host.toast / host.setSetting");
            return NO;
        }
    }
    return YES;
}

+ (BOOL)validatePageActionTargets:(id)rawNode
                            field:(NSString *)field
                          pageIds:(NSSet<NSString *> *)pageIds
                     settingsKeys:(NSSet<NSString *> *)settingsKeys
                            error:(NSError **)error {
    if (!A2CIsDictionary(rawNode)) return YES;   // 形状错误已在 validatePageNode 拦过
    NSDictionary *node = (NSDictionary *)rawNode;
    if ([node[@"component"] isEqualToString:@"switch.toggle"]) {
        NSString *setting = A2CIsString(node[@"setting"]) ? node[@"setting"] : @"";
        if (![settingsKeys containsObject:setting]) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".setting"],
                    @"静态 switch.toggle 的 setting「%@」不是本插件 settings.section 的 switch.toggle 设置项", setting);
            return NO;
        }
    }
    id actionValue = node[@"action"];
    if (actionValue != nil) {
        NSString *actionId = nil;
        if (![self parseAction:actionValue
                         field:[field stringByAppendingString:@".action"]
                         outId:&actionId
                         error:error]) {
            return NO;
        }
        NSDictionary *payload = nil;
        if (A2CIsDictionary(actionValue)) {
            id payloadValue = ((NSDictionary *)actionValue)[@"payload"];
            if (A2CIsDictionary(payloadValue)) payload = (NSDictionary *)payloadValue;
        }

        if ([actionId isEqualToString:@"host.openPage"]) {
            NSString *pageId = payload[@"pageId"];
            if (payload.count != 1 || !A2CIsString(pageId) ||
                !A2CIsEntryIdentifier(pageId)) {
                A2CFail(error, A2PluginContributionErrorField,
                        [field stringByAppendingString:@".action.payload.pageId"],
                        @"host.openPage 必须且只能带 payload.pageId（合法页面 id）");
                return NO;
            }
            if (![pageIds containsObject:pageId]) {
                A2CFail(error, A2PluginContributionErrorField,
                        [field stringByAppendingString:@".action.payload.pageId"],
                        @"host.openPage 的目标页面「%@」不在本插件 ui.pages 里", pageId);
                return NO;
            }
        } else if ([actionId isEqualToString:@"host.toast"]) {
            id message = payload[@"message"];
            NSData *messageData = [message isKindOfClass:NSString.class]
                ? [(NSString *)message dataUsingEncoding:NSUTF8StringEncoding] : nil;
            if (payload.count != 1 || !A2CIsString(message) || messageData.length == 0 ||
                messageData.length > 512 || [message containsString:@"\0"] ||
                [(NSString *)message rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound) {
                A2CFail(error, A2PluginContributionErrorField,
                        [field stringByAppendingString:@".action.payload.message"],
                        @"host.toast 必须且只能带 payload.message（1～512 字节、不含换行 / NUL）");
                return NO;
            }
        } else if ([actionId isEqualToString:@"host.setSetting"]) {
            id key = payload[@"key"];
            id value = payload[@"value"];
            if (payload.count != 2 || !A2CIsString(key) || !A2CIsEntryIdentifier(key)) {
                A2CFail(error, A2PluginContributionErrorField,
                        [field stringByAppendingString:@".action.payload.key"],
                        @"host.setSetting 必须且只能带 payload.key / payload.value");
                return NO;
            }
            if (![settingsKeys containsObject:key]) {
                A2CFail(error, A2PluginContributionErrorField,
                        [field stringByAppendingString:@".action.payload.key"],
                        @"host.setSetting 的 key「%@」不是本插件 settings.section 的设置项", key);
                return NO;
            }
            if (![value isKindOfClass:NSNumber.class] ||
                !([value isEqual:@YES] || [value isEqual:@NO] ||
                  [value isEqual:@1] || [value isEqual:@0])) {
                A2CFail(error, A2PluginContributionErrorField,
                        [field stringByAppendingString:@".action.payload.value"],
                        @"host.setSetting 的 value 必须是布尔值");
                return NO;
            }
        }
    }

    id children = node[@"children"];
    if (A2CIsArray(children)) {
        NSArray *array = (NSArray *)children;
        for (NSUInteger index = 0; index < array.count; index++) {
            NSString *childField = [NSString stringWithFormat:@"%@.children[%lu]",
                                    field, (unsigned long)index];
            if (![self validatePageActionTargets:array[index]
                                           field:childField
                                         pageIds:pageIds
                                    settingsKeys:settingsKeys
                                           error:error]) {
                return NO;
            }
        }
    }

    id template = node[@"itemTemplate"];
    if (A2CIsDictionary(template)) {
        if (![self validatePageActionTargets:template
                                       field:[field stringByAppendingString:@".itemTemplate"]
                                     pageIds:pageIds
                                settingsKeys:settingsKeys
                                       error:error]) {
            return NO;
        }
    }
    return YES;
}

+ (BOOL)validatePageAssets:(id)rawNode
                     field:(NSString *)field
             declaredFiles:(NSDictionary<NSString *, NSNumber *> *)declaredFiles
                     error:(NSError **)error {
    if (!A2CIsDictionary(rawNode)) return YES;
    NSDictionary *node = (NSDictionary *)rawNode;
    if ([node[@"component"] isEqual:@"image.asset"]) {
        NSString *asset = A2CIsString(node[@"asset"]) ? node[@"asset"] : @"";
        NSNumber *size = declaredFiles[asset];
        if (asset.length == 0 || size == nil) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".asset"],
                    @"image.asset 的文件「%@」不在 manifest.files 清单内", asset);
            return NO;
        }
        if (size.unsignedLongLongValue == 0 || size.unsignedLongLongValue > 8ULL * 1024ULL * 1024ULL) {
            A2CFail(error, A2PluginContributionErrorField,
                    [field stringByAppendingString:@".asset"],
                    @"image.asset 声明大小必须在 1 B～8 MB 之间");
            return NO;
        }
    }
    id children = node[@"children"];
    if (A2CIsArray(children)) {
        NSArray *array = (NSArray *)children;
        for (NSUInteger index = 0; index < array.count; index++) {
            if (![self validatePageAssets:array[index]
                                   field:[NSString stringWithFormat:@"%@.children[%lu]",
                                          field, (unsigned long)index]
                           declaredFiles:declaredFiles
                                   error:error]) {
                return NO;
            }
        }
    }
    id template = node[@"itemTemplate"];
    if (A2CIsDictionary(template)) {
        if (![self validatePageAssets:template
                                field:[field stringByAppendingString:@".itemTemplate"]
                        declaredFiles:declaredFiles
                                error:error]) {
            return NO;
        }
    }
    return YES;
}

+ (BOOL)validatePageNodeIDs:(id)rawNode
                      field:(NSString *)field
                       seen:(NSMutableSet<NSString *> *)seen
                      error:(NSError **)error {
    if (!A2CIsDictionary(rawNode)) return YES;
    NSDictionary *node = (NSDictionary *)rawNode;
    NSString *identifier = A2CIsString(node[@"id"]) ? node[@"id"] : nil;
    if (identifier.length > 0) {
        if ([seen containsObject:identifier]) {
            A2CFail(error, A2PluginContributionErrorDuplicate,
                    [field stringByAppendingString:@".id"],
                    @"页面节点 id「%@」在同一个页面内重复", identifier);
            return NO;
        }
        [seen addObject:identifier];
    }
    id children = node[@"children"];
    if (A2CIsArray(children)) {
        NSArray *array = (NSArray *)children;
        for (NSUInteger index = 0; index < array.count; index++) {
            if (![self validatePageNodeIDs:array[index]
                                     field:[NSString stringWithFormat:@"%@.children[%lu]",
                                            field, (unsigned long)index]
                                      seen:seen
                                     error:error]) {
                return NO;
            }
        }
    }
    id template = node[@"itemTemplate"];
    if (A2CIsDictionary(template)) {
        if (![self validatePageNodeIDs:template
                                 field:[field stringByAppendingString:@".itemTemplate"]
                                  seen:seen
                                 error:error]) {
            return NO;
        }
    }
    return YES;
}

/// `label`：`{i18n: key}` 或 `{text: 字面量}`，二选一（`plugin.schema.json` 的 `localizedText`）。
+ (BOOL)parseLocalizedText:(id)value
                     field:(NSString *)field
                   outI18n:(NSString **)outI18n
                   outText:(NSString **)outText
                     error:(NSError **)error {
    if (!A2CIsDictionary(value)) {
        A2CFail(error, A2PluginContributionErrorField, field,
                @"%@ 必须是对象：{i18n: \"key\"} 或 {text: \"字面量\"}", field);
        return NO;
    }
    NSDictionary *text = (NSDictionary *)value;
    BOOL hasI18n = [text objectForKey:@"i18n"] != nil;
    BOOL hasText = [text objectForKey:@"text"] != nil;
    if (hasI18n == hasText) {
        A2CFail(error, A2PluginContributionErrorField, field,
                @"%@ 的 i18n 与 text 必须二选一（现在%@）",
                field, (hasI18n && hasText) ? @"两个都写了" : @"一个都没写");
        return NO;
    }
    for (id key in text) {
        if (![key isEqual:@"i18n"] && ![key isEqual:@"text"]) {
            A2CFail(error, A2PluginContributionErrorField, field,
                    @"%@ 出现未知字段「%@」：只允许 i18n / text", field, key);
            return NO;
        }
    }
    if (hasI18n) {
        id i18nValue = [text objectForKey:@"i18n"];
        if (!A2CIsString(i18nValue) || [(NSString *)i18nValue length] == 0 ||
            [(NSString *)i18nValue length] > 128) {
            A2CFail(error, A2PluginContributionErrorField, [field stringByAppendingString:@".i18n"],
                    @"%@.i18n 必须是 1～128 字符的本地化键", field);
            return NO;
        }
        *outI18n = (NSString *)i18nValue;
        return YES;
    }
    id textValue = [text objectForKey:@"text"];
    if (!A2CIsString(textValue) || [(NSString *)textValue length] == 0 ||
        [(NSString *)textValue length] > 256) {
        A2CFail(error, A2PluginContributionErrorField, [field stringByAppendingString:@".text"],
                @"%@.text 必须是 1～256 字符的字面量", field);
        return NO;
    }
    *outText = (NSString *)textValue;
    return YES;
}

/// 动作 id：普通动作仍用条目 id 规则；宿主内置动作按文档是 camelCase
/// （`host.openPage` / `host.setSetting`），单独放行这四个白名单值。
static BOOL A2CIsActionIdentifier(NSString *value) {
    if ([value isEqualToString:@"host.close"] ||
        [value isEqualToString:@"host.openPage"] ||
        [value isEqualToString:@"host.toast"] ||
        [value isEqualToString:@"host.setSetting"]) {
        return YES;
    }
    return A2CIsEntryIdentifier(value);
}

/// `action`：字符串（等价 `{id}`）或 `{id, payload}`，payload 只允许标量。
+ (BOOL)parseAction:(id)value
              field:(NSString *)field
              outId:(NSString **)outId
              error:(NSError **)error {
    if (A2CIsString(value)) {
        if (!A2CIsActionIdentifier((NSString *)value)) {
            A2CFail(error, A2PluginContributionErrorField, field,
                    @"%@ 的动作 id「%@」不合法（小写字母开头，只含 a-z 0-9 . _ -；"
                    @"宿主内置动作为 host.close / host.openPage / host.toast / host.setSetting）",
                    field, value);
            return NO;
        }
        *outId = (NSString *)value;
        return YES;
    }
    if (!A2CIsDictionary(value)) {
        A2CFail(error, A2PluginContributionErrorField, field,
                @"%@ 必须是动作 id 字符串或 {id, payload} 对象", field);
        return NO;
    }
    NSDictionary *action = (NSDictionary *)value;
    for (id key in action) {
        if (![key isEqual:@"id"] && ![key isEqual:@"payload"]) {
            A2CFail(error, A2PluginContributionErrorField, field,
                    @"%@ 出现未知字段「%@」：只允许 id / payload", field, key);
            return NO;
        }
    }
    id actionId = [action objectForKey:@"id"];
    if (!A2CIsString(actionId) || !A2CIsActionIdentifier((NSString *)actionId)) {
        A2CFail(error, A2PluginContributionErrorField, [field stringByAppendingString:@".id"],
                @"%@.id 必填且必须是合法动作 id", field);
        return NO;
    }
    id payload = [action objectForKey:@"payload"];
    if (payload != nil) {
        if (!A2CIsDictionary(payload)) {
            A2CFail(error, A2PluginContributionErrorField, [field stringByAppendingString:@".payload"],
                    @"%@.payload 必须是对象", field);
            return NO;
        }
        NSDictionary *payloadDict = (NSDictionary *)payload;
        if (payloadDict.count > 16) {
            A2CFail(error, A2PluginContributionErrorField, [field stringByAppendingString:@".payload"],
                    @"%@.payload 最多 16 个键", field);
            return NO;
        }
        for (id payloadKey in payloadDict) {
            if (!A2CIsScalar([payloadDict objectForKey:payloadKey])) {
                A2CFail(error, A2PluginContributionErrorField,
                        [NSString stringWithFormat:@"%@.payload.%@", field, payloadKey],
                        @"%@.payload 的「%@」只能是字符串 / 数字 / 布尔 / null", field, payloadKey);
                return NO;
            }
        }
    }
    *outId = (NSString *)actionId;
    return YES;
}

/// `contributes.versionDecorate`：`PLUGIN-AUTHORING.md` 3.5 的四个字段，至少给一项。
+ (BOOL)parseVersionDecorate:(NSDictionary *)value
                    pluginId:(NSString *)pluginId
               pluginVersion:(NSString *)pluginVersion
                       layer:(A2PluginContributionLayer)layer
                    priority:(NSInteger)priority
                      outDec:(A2PluginVersionDecoration **)outDecoration
                       error:(NSError **)error {
    NSSet *allowed = [NSSet setWithArray:@[
        @"titleTemplate", @"subtitleTemplate", @"badge", @"icon",
    ]];
    for (id key in value) {
        if (![key isKindOfClass:NSString.class] || ![allowed containsObject:key]) {
            A2CFail(error, A2PluginContributionErrorField, @"contributes.versionDecorate",
                    @"contributes.versionDecorate 出现未知字段「%@」：只允许 "
                    @"titleTemplate / subtitleTemplate / badge / icon", key);
            return NO;
        }
    }
    if (value.count == 0) {
        A2CFail(error, A2PluginContributionErrorField, @"contributes.versionDecorate",
                @"contributes.versionDecorate 至少要给一项（titleTemplate / subtitleTemplate / "
                @"badge / icon），空对象等于什么都没装饰");
        return NO;
    }

    A2PluginVersionDecoration *decoration = [[A2PluginVersionDecoration alloc] init];
    decoration.pluginId = pluginId;
    decoration.pluginVersion = pluginVersion;
    decoration.layer = layer;
    decoration.priority = priority;

    for (NSString *templateKey in @[@"titleTemplate", @"subtitleTemplate"]) {
        id templateValue = [value objectForKey:templateKey];
        if (templateValue == nil) continue;
        if (!A2CIsString(templateValue) || [(NSString *)templateValue length] > 64) {
            A2CFail(error, A2PluginContributionErrorField,
                    [NSString stringWithFormat:@"contributes.versionDecorate.%@", templateKey],
                    @"contributes.versionDecorate.%@ 必须是长度 ≤64 的字符串", templateKey);
            return NO;
        }
        if ([templateKey isEqualToString:@"titleTemplate"]) {
            decoration.titleTemplate = (NSString *)templateValue;
        } else {
            decoration.subtitleTemplate = (NSString *)templateValue;
        }
    }

    id badgeValue = [value objectForKey:@"badge"];
    if (badgeValue != nil) {
        NSString *i18n = nil;
        NSString *text = nil;
        if (![self parseLocalizedText:badgeValue
                                field:@"contributes.versionDecorate.badge"
                              outI18n:&i18n
                              outText:&text
                                error:error]) {
            return NO;
        }
        decoration.badgeI18n = i18n;
        decoration.badgeText = text;
    }

    id iconValue = [value objectForKey:@"icon"];
    if (iconValue != nil) {
        if (!A2CIsString(iconValue) ||
            !A2CIsDottedLowerIdentifier((NSString *)iconValue, YES, 64)) {
            A2CFail(error, A2PluginContributionErrorField,
                    @"contributes.versionDecorate.icon",
                    @"contributes.versionDecorate.icon 必须是语义图标 ID（如 action.badge）");
            return NO;
        }
        decoration.icon = (NSString *)iconValue;
    }

    *outDecoration = decoration;
    return YES;
}

#pragma mark - P4 数据层贡献解析

+ (BOOL)parseDownloadSources:(id)value
                    pluginId:(NSString *)pluginId
                  outSources:(NSArray<A2PluginDownloadSource *> **)outSources
                       error:(NSError **)error {
    if (![value isKindOfClass:NSArray.class]) {
        A2CFail(error, A2PluginContributionErrorField, @"contributes.downloadSources",
                @"contributes.downloadSources 必须是数组");
        return NO;
    }
    NSArray *items = (NSArray *)value;
    if (items.count > 8) {
        A2CFail(error, A2PluginContributionErrorField, @"contributes.downloadSources",
                @"contributes.downloadSources 最多 8 条");
        return NO;
    }
    NSMutableArray<A2PluginDownloadSource *> *result = [NSMutableArray array];
    for (id raw in items) {
        if (!A2CIsDictionary(raw)) {
            A2CFail(error, A2PluginContributionErrorField, @"contributes.downloadSources",
                    @"downloadSources 条目必须是对象");
            return NO;
        }
        NSDictionary *item = (NSDictionary *)raw;
        for (id key in item) {
            if (![key isKindOfClass:NSString.class] ||
                ![@[@"name", @"urlTemplate", @"priority"] containsObject:key]) {
                A2CFail(error, A2PluginContributionErrorField, @"contributes.downloadSources",
                        @"downloadSources 条目出现未知字段「%@」", key);
                return NO;
            }
        }
        id nameValue = item[@"name"];
        id urlValue = item[@"urlTemplate"];
        if (!A2CIsString(nameValue) || [(NSString *)nameValue length] == 0 ||
            [(NSString *)nameValue length] > 64) {
            A2CFail(error, A2PluginContributionErrorField, @"contributes.downloadSources.name",
                    @"name 必须是 1～64 字符");
            return NO;
        }
        if (!A2CIsString(urlValue) || [(NSString *)urlValue length] < 8 ||
            [(NSString *)urlValue length] > 512 ||
            ![((NSString *)urlValue) hasPrefix:@"https://"]) {
            A2CFail(error, A2PluginContributionErrorField,
                    @"contributes.downloadSources.urlTemplate",
                    @"urlTemplate 必须是 https:// 开头、8～512 字符");
            return NO;
        }
        NSInteger priority = 50;
        id priorityValue = item[@"priority"];
        if (priorityValue != nil) {
            if (![priorityValue isKindOfClass:NSNumber.class]) {
                A2CFail(error, A2PluginContributionErrorField,
                        @"contributes.downloadSources.priority",
                        @"priority 必须是 0～100 的整数");
                return NO;
            }
            priority = [priorityValue integerValue];
            if (priority < 0 || priority > 100) {
                A2CFail(error, A2PluginContributionErrorField,
                        @"contributes.downloadSources.priority",
                        @"priority 必须是 0～100 的整数");
                return NO;
            }
        }
        A2PluginDownloadSource *source = [[A2PluginDownloadSource alloc] init];
        source.pluginId = pluginId;
        source.name = (NSString *)nameValue;
        source.urlTemplate = (NSString *)urlValue;
        source.priority = priority;
        [result addObject:source];
    }
    if (outSources) *outSources = result;
    return YES;
}

+ (BOOL)parseVersionFilter:(id)value
                  pluginId:(NSString *)pluginId
                 outFilter:(A2PluginVersionFilter **)outFilter
                     error:(NSError **)error {
    if (!A2CIsDictionary(value)) {
        A2CFail(error, A2PluginContributionErrorField, @"contributes.versionFilter",
                @"contributes.versionFilter 必须是对象");
        return NO;
    }
    NSDictionary *dict = (NSDictionary *)value;
    for (id key in dict) {
        if (![key isKindOfClass:NSString.class] ||
            ![@[@"hidePatterns", @"pinPatterns", @"grayPatterns"] containsObject:key]) {
            A2CFail(error, A2PluginContributionErrorField, @"contributes.versionFilter",
                    @"versionFilter 出现未知字段「%@」", key);
            return NO;
        }
    }
    NSArray<NSString *> *(^patterns)(NSString *) = ^NSArray<NSString *> *(NSString *key) {
        id raw = dict[key];
        if (raw == nil) return @[];
        if (![raw isKindOfClass:NSArray.class] || [(NSArray *)raw count] > 32) return nil;
        NSMutableArray<NSString *> *out = [NSMutableArray array];
        for (id pattern in (NSArray *)raw) {
            if (!A2CIsString(pattern) || [(NSString *)pattern length] == 0 ||
                [(NSString *)pattern length] > 64 ||
                [((NSString *)pattern) rangeOfCharacterFromSet:
                 NSCharacterSet.controlCharacterSet].location != NSNotFound) {
                return nil;
            }
            [out addObject:(NSString *)pattern];
        }
        return out;
    };
    NSArray<NSString *> *hide = patterns(@"hidePatterns");
    NSArray<NSString *> *pin = patterns(@"pinPatterns");
    NSArray<NSString *> *gray = patterns(@"grayPatterns");
    if (hide == nil || pin == nil || gray == nil) {
        A2CFail(error, A2PluginContributionErrorField, @"contributes.versionFilter",
                @"hidePatterns / pinPatterns / grayPatterns 必须是 ≤32 条、每条 1～64 字符的字符串数组");
        return NO;
    }
    if (hide.count == 0 && pin.count == 0 && gray.count == 0) {
        A2CFail(error, A2PluginContributionErrorField, @"contributes.versionFilter",
                @"versionFilter 至少要给 hidePatterns / pinPatterns / grayPatterns");
        return NO;
    }
    A2PluginVersionFilter *filter = [[A2PluginVersionFilter alloc] init];
    filter.pluginId = pluginId;
    filter.hidePatterns = hide;
    filter.pinPatterns = pin;
    filter.grayPatterns = gray;
    if (outFilter) *outFilter = filter;
    return YES;
}

#pragma mark 查询

- (NSArray<A2PluginSlotContribution *> *)contributionsForSlot:(NSString *)slot {
    if (![slot isKindOfClass:NSString.class]) return @[];
    NSMutableArray<A2PluginSlotContribution *> *result = [NSMutableArray array];
    for (A2PluginSlotContribution *item in self.slotContributions) {
        if ([item.slot isEqualToString:slot]) [result addObject:item];
    }
    return result;
}

- (NSArray<A2PluginSlotContribution *> *)settingsItems {
    return [self contributionsForSlot:@"settings.section"];
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@ %@ v%@ layer=%@ priority=%ld slots=%lu tokens=%lu>",
            NSStringFromClass(self.class), self.pluginId, self.pluginVersion,
            A2PluginContributionLayerName(self.layer), (long)self.priority,
            (unsigned long)self.slotContributions.count,
            (unsigned long)self.themeTokens.count];
}

@end

#pragma mark - 注册表

//  【线程】谁在碰注册表：`A2PluginInstaller` 的安装明确要求非主线程（要等 10 次确认），
//  而七处宿主插入点全在主线程读。这里用**一条串行队列**当唯一闸门：
//    · 写（apply / remove）在队列上串行执行；
//    · 读在队列上**只 copy 一份字典快照**，排序与拼装回到调用线程做
//      —— 快照里的 value 是不可变的 `A2PluginContributionSet`，读到的内容不会变一半。
//
//  为什么不「在装配处统一串行化」：宿主插入点有七处，将来任何一处换成后台线程调用、
//  只要忘了排队就会静默丢同步（症状是「偶发少一条徽标」而不是崩溃，最难查）。
//  把约束放进注册表本身，任何调用方都不需要知道这件事。
//
//  队列内只做内存操作：不回调、不写日志、不碰 UI —— 持锁期间被外部重入的可能性为零。
static const void *kA2ContributionQueueKey = &kA2ContributionQueueKey;

@interface A2PluginContributionRegistry ()
@property (nonatomic, strong) NSMutableDictionary<NSString *, A2PluginContributionSet *> *sets;
@end

@implementation A2PluginContributionRegistry {
    /// 注册表内部串行队列（见本节顶部【线程】）。
    dispatch_queue_t _queue;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _sets = [NSMutableDictionary dictionary];
        _queue = dispatch_queue_create("top.air-devs.air2.plugin.contributions",
                                       DISPATCH_QUEUE_SERIAL);
        // 队列身份挂在 specific 上：公开方法之间会互相调用（`stateSnapshot` 里会调
        // `slotEntriesForSlot:`），没有这条判据就会 dispatch_sync 到自己那条队列 ⇒ 自锁死。
        dispatch_queue_set_specific(_queue, kA2ContributionQueueKey, (__bridge void *)self, NULL);
    }
    return self;
}

#pragma mark 队列

/// 在注册表队列上执行；**已经在队列上**时直接执行（重入安全，见 init）。
- (void)a2_syncOnQueue:(dispatch_block_t)block {
    if (dispatch_get_specific(kA2ContributionQueueKey) == (__bridge void *)self) {
        block();
        return;
    }
    dispatch_sync(_queue, block);
}

/// 读路径的唯一入口：队列上 copy 一份字典，之后在调用线程上算。
- (NSDictionary<NSString *, A2PluginContributionSet *> *)a2_setsSnapshot {
    __block NSDictionary<NSString *, A2PluginContributionSet *> *snapshot = nil;
    [self a2_syncOnQueue:^{
        snapshot = [self.sets copy];
    }];
    return snapshot ?: @{};
}

/// 在册插件按 pluginId 字典序 —— 排序键的最后一级，也是「每次启动顺序一致」的兜底。
/// 入参是快照：读路径一律在队列外计算，队列只负责给出一致的一份状态。
- (NSArray<A2PluginContributionSet *> *)a2_sortedSetsIn:
        (NSDictionary<NSString *, A2PluginContributionSet *> *)sets {
    NSMutableArray<A2PluginContributionSet *> *result = [NSMutableArray array];
    NSArray<NSString *> *ids = [[sets allKeys] sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *pluginId in ids) {
        A2PluginContributionSet *set = [sets objectForKey:pluginId];
        if (set) [result addObject:set];
    }
    return result;
}

#pragma mark 接入 / 摘除

- (BOOL)applyContributionSet:(A2PluginContributionSet *)set error:(NSError **)error {
    if (![set isKindOfClass:A2PluginContributionSet.class]) {
        A2CFail(error, A2PluginContributionErrorField, nil,
                @"applyContributionSet: 收到 nil 或非贡献集对象");
        return NO;
    }

    __block BOOL applied = YES;
    __block NSError *conflict = nil;
    [self a2_syncOnQueue:^{
        // 独占占位检查：设置项以 id 为宿主持久化键 ⇒ 两个插件用同一个键就是真冲突
        // （不是「谁优先」能解决的问题：写进去以后分不清是谁的值）。
        // P2 词表里另一个独占面（`versions.list.page` 整页替换）属 v3，暂不存在。
        NSArray<A2PluginSlotContribution *> *incoming = [set settingsItems];
        if (incoming.count > 0) {
            for (NSString *otherId in self.sets) {
                if ([otherId isEqualToString:set.pluginId]) continue;
                A2PluginContributionSet *other = [self.sets objectForKey:otherId];
                NSArray<A2PluginSlotContribution *> *existing = [other settingsItems];
                for (A2PluginSlotContribution *newItem in incoming) {
                    for (A2PluginSlotContribution *oldItem in existing) {
                        if (![newItem.identifier isEqualToString:oldItem.identifier]) continue;
                        // 先检查后写入：冲突时一个字节都不改。
                        // 注意用块内局部变量接 A2CFail 的输出：`__block` 变量的地址不能直接
                        // 传给 `NSError **`（ARC 下会报 non-local object / autoreleasing 不匹配）。
                        NSError *innerError = nil;
                        A2CFail(&innerError, A2PluginContributionErrorSlotConflict,
                                [NSString stringWithFormat:@"ui.slots.%@", newItem.identifier],
                                @"设置项键「%@」已被插件 %@ 占用：settings.section 的 id 是宿主侧唯一键，"
                                @"两个插件用同一个键会让用户的选择互相覆盖",
                                newItem.identifier, otherId);
                        conflict = innerError;
                        applied = NO;
                        return;
                    }
                }
            }
        }

        // 幂等替换：同一插件重复接入（启用/禁用来回切、版本回退）不叠加，只覆盖。
        [self.sets setObject:set forKey:set.pluginId];
    }];

    if (!applied) {
        if (error) *error = conflict;
        return NO;
    }
    return YES;
}

- (BOOL)removeContributionsForPlugin:(NSString *)pluginId {
    if (![pluginId isKindOfClass:NSString.class] || pluginId.length == 0) return NO;

    __block BOOL removed = NO;
    [self a2_syncOnQueue:^{
        if ([self.sets objectForKey:pluginId] == nil) return;   // 幂等：没接入就不动
        [self.sets removeObjectForKey:pluginId];
        removed = YES;
    }];
    return removed;
}

- (BOOL)isPluginAttached:(NSString *)pluginId {
    if (![pluginId isKindOfClass:NSString.class]) return NO;

    __block BOOL attached = NO;
    [self a2_syncOnQueue:^{
        attached = ([self.sets objectForKey:pluginId] != nil);
    }];
    return attached;
}

- (NSUInteger)contributionCountForPlugin:(NSString *)pluginId {
    if (![pluginId isKindOfClass:NSString.class]) return 0;

    __block NSUInteger count = 0;
    [self a2_syncOnQueue:^{
        A2PluginContributionSet *set = [self.sets objectForKey:pluginId];
        if (!set) return;
        // 设置项本来就是 slot 条目（ADR-023），不重复计数。
        count = set.slotContributions.count + set.themeTokens.count
            + (set.versionDecoration ? 1 : 0) + set.pages.count;
    }];
    return count;
}

- (NSArray<NSString *> *)attachedPluginIds {
    return [[[self a2_setsSnapshot] allKeys] sortedArrayUsingSelector:@selector(compare:)];
}

#pragma mark 查询

- (NSArray<A2PluginSlotContribution *> *)slotEntriesForSlot:(NSString *)slot {
    if (![slot isKindOfClass:NSString.class] || slot.length == 0) return @[];

    NSMutableArray<A2PluginSlotContribution *> *result = [NSMutableArray array];
    for (A2PluginContributionSet *set in [self a2_sortedSetsIn:[self a2_setsSnapshot]]) {
        [result addObjectsFromArray:[set contributionsForSlot:slot]];
    }
    return [result sortedArrayUsingFunction:A2CCompareContributions context:NULL];
}

- (NSArray<A2PluginSlotContribution *> *)effectiveEntriesForSlot:(NSString *)slot {
    NSArray<A2PluginSlotContribution *> *all = [self slotEntriesForSlot:slot];
    NSUInteger capacity = A2PluginSlotCapacity(slot);
    if (capacity == 0 || all.count <= capacity) return all;
    // 超容不是错误：按排序键取前 N 个，被挤掉的只记一条诊断（宿主侧事实，不是插件错误）。
    return [all subarrayWithRange:NSMakeRange(0, capacity)];
}

- (NSArray<A2PluginSlotContribution *> *)settingsItems {
    NSMutableArray<A2PluginSlotContribution *> *result = [NSMutableArray array];
    for (A2PluginContributionSet *set in [self a2_sortedSetsIn:[self a2_setsSnapshot]]) {
        [result addObjectsFromArray:[set settingsItems]];
    }
    // 插件内保持声明顺序（priority 相同时 declarationIndex 决定），跨插件按排序键。
    return [result sortedArrayUsingFunction:A2CCompareContributions context:NULL];
}

- (NSArray<A2PluginPageDescriptor *> *)pagesForPlugin:(NSString *)pluginId {
    if (![pluginId isKindOfClass:NSString.class] || pluginId.length == 0) return @[];
    __block NSArray<A2PluginPageDescriptor *> *pages = nil;
    [self a2_syncOnQueue:^{
        A2PluginContributionSet *set = [self.sets objectForKey:pluginId];
        pages = [set.pages copy];
    }];
    return pages ?: @[];
}

- (NSArray<A2PluginPageDescriptor *> *)pagesForSlot:(NSString *)slot {
    if (![slot isKindOfClass:NSString.class] || slot.length == 0) return @[];
    NSMutableArray<A2PluginPageDescriptor *> *result = [NSMutableArray array];
    for (A2PluginContributionSet *set in [self a2_sortedSetsIn:[self a2_setsSnapshot]]) {
        for (A2PluginPageDescriptor *page in set.pages) {
            if ([page.slot isEqualToString:slot]) [result addObject:page];
        }
    }
    [result sortUsingComparator:^NSComparisonResult(A2PluginPageDescriptor *left,
                                                     A2PluginPageDescriptor *right) {
        if (left.priority != right.priority) {
            return left.priority < right.priority ? NSOrderedAscending : NSOrderedDescending;
        }
        NSComparisonResult byPlugin = [left.pluginId compare:right.pluginId];
        if (byPlugin != NSOrderedSame) return byPlugin;
        if (left.declarationIndex != right.declarationIndex) {
            return left.declarationIndex < right.declarationIndex
                ? NSOrderedAscending : NSOrderedDescending;
        }
        return NSOrderedSame;
    }];
    return result;
}

- (nullable NSString *)themeTokenValue:(NSString *)token ownerPluginId:(NSString **)owner {
    if (![token isKindOfClass:NSString.class]) return nil;
    // 排序键最靠前的插件胜出：同一 token 被多个插件覆盖时，结果必须可复现。
    for (A2PluginContributionSet *set in [self a2_sortedSetsIn:[self a2_setsSnapshot]]) {
        NSString *value = [set.themeTokens objectForKey:token];
        if (value == nil) continue;
        if (owner) *owner = set.pluginId;
        return value;
    }
    if (owner) *owner = nil;
    return nil;
}

- (NSDictionary<NSString *, NSString *> *)themeTokensForPlugin:(NSString *)pluginId {
    if (![pluginId isKindOfClass:NSString.class] || pluginId.length == 0) return @{};

    __block NSDictionary<NSString *, NSString *> *tokens = nil;
    [self a2_syncOnQueue:^{
        A2PluginContributionSet *set = [self.sets objectForKey:pluginId];
        tokens = [set.themeTokens copy];      // 贡献集不可变，copy 只是给调用方一份稳定的快照
    }];
    return tokens ?: @{};
}

- (NSDictionary<NSString *, NSString *> *)resolvedThemeTokens {
    NSArray<A2PluginContributionSet *> *sets = [self a2_sortedSetsIn:[self a2_setsSnapshot]];
    NSMutableDictionary<NSString *, NSString *> *resolved = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *tokens = [NSMutableSet set];
    for (A2PluginContributionSet *set in sets) {
        [tokens addObjectsFromArray:[set.themeTokens allKeys]];
    }
    for (NSString *token in tokens) {
        for (A2PluginContributionSet *set in sets) {      // 与 themeTokenValue: 同一口径，不另写一遍
            NSString *value = [set.themeTokens objectForKey:token];
            if (value == nil) continue;
            [resolved setObject:value forKey:token];
            break;
        }
    }
    return [NSDictionary dictionaryWithDictionary:resolved];
}

- (NSArray<A2PluginVersionDecoration *> *)versionDecorations {
    NSMutableArray<A2PluginVersionDecoration *> *result = [NSMutableArray array];
    for (A2PluginContributionSet *set in [self a2_sortedSetsIn:[self a2_setsSnapshot]]) {
        if (set.versionDecoration != nil) [result addObject:set.versionDecoration];
    }
    return [result sortedArrayUsingFunction:A2CCompareDecorations context:NULL];
}

- (NSArray<A2PluginVersionFilter *> *)versionFilters {
    NSMutableArray<A2PluginVersionFilter *> *result = [NSMutableArray array];
    for (A2PluginContributionSet *set in [self a2_sortedSetsIn:[self a2_setsSnapshot]]) {
        if (set.versionFilter != nil) [result addObject:set.versionFilter];
    }
    return result;
}

- (NSArray<NSString *> *)diagnostics {
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    for (A2PluginContributionSet *set in [self a2_sortedSetsIn:[self a2_setsSnapshot]]) {
        for (NSString *line in set.diagnostics) {
            [result addObject:[NSString stringWithFormat:@"%@: %@", set.pluginId, line]];
        }
    }
    return result;
}

- (NSDictionary<NSString *, id> *)stateSnapshot {
    // 快照是「移除后回到接入前」的判据：比的是内容，不是个数。
    NSMutableDictionary *snapshot = [NSMutableDictionary dictionary];
    NSDictionary<NSString *, A2PluginContributionSet *> *sets = [self a2_setsSnapshot];
    [snapshot setObject:[[sets allKeys] sortedArrayUsingSelector:@selector(compare:)]
                 forKey:@"plugins"];

    NSMutableDictionary<NSString *, NSArray<NSString *> *> *slots =
        [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *slotNames = [NSMutableSet set];
    for (A2PluginContributionSet *set in [self a2_sortedSetsIn:sets]) {
        for (A2PluginSlotContribution *item in set.slotContributions) {
            [slotNames addObject:item.slot];
        }
    }
    for (NSString *slot in slotNames) {
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        for (A2PluginSlotContribution *item in [self slotEntriesForSlot:slot]) {
            [lines addObject:[NSString stringWithFormat:@"%@/%@#%lu/%@/%ld",
                              item.pluginId, item.slot, (unsigned long)item.declarationIndex,
                              item.component, (long)item.priority]];
        }
        [slots setObject:lines forKey:slot];
    }
    [snapshot setObject:slots forKey:@"slots"];

    NSMutableDictionary<NSString *, NSString *> *theme = [NSMutableDictionary dictionary];
    for (NSString *token in [[self resolvedThemeTokens] allKeys]) {
        NSString *owner = nil;
        NSString *value = [self themeTokenValue:token ownerPluginId:&owner];
        [theme setObject:[NSString stringWithFormat:@"%@=%@", owner ?: @"?", value ?: @""]
                  forKey:token];
    }
    [snapshot setObject:theme forKey:@"theme"];

    NSMutableArray<NSString *> *decorations = [NSMutableArray array];
    for (A2PluginVersionDecoration *decoration in [self versionDecorations]) {
        [decorations addObject:[NSString stringWithFormat:@"%@@%@",
                                decoration.pluginId, decoration.pluginVersion]];
    }
    [snapshot setObject:decorations forKey:@"versionDecorations"];

    NSMutableArray<NSString *> *settingsKeys = [NSMutableArray array];
    for (A2PluginSlotContribution *item in [self settingsItems]) {
        [settingsKeys addObject:[NSString stringWithFormat:@"%@/%@", item.pluginId, item.identifier]];
    }
    [snapshot setObject:settingsKeys forKey:@"settingsKeys"];

    NSMutableArray<NSString *> *pageKeys = [NSMutableArray array];
    for (A2PluginContributionSet *set in [self a2_sortedSetsIn:sets]) {
        for (A2PluginPageDescriptor *page in set.pages) {
            [pageKeys addObject:[NSString stringWithFormat:@"%@/%@/%@",
                                 page.pluginId, page.slot, page.pageId]];
        }
    }
    [snapshot setObject:pageKeys forKey:@"pages"];

    return [NSDictionary dictionaryWithDictionary:snapshot];
}

- (NSString *)description {
    NSDictionary<NSString *, A2PluginContributionSet *> *sets = [self a2_setsSnapshot];
    return [NSString stringWithFormat:@"<%@ plugins=%lu slots=%lu tokens=%lu>",
            NSStringFromClass(self.class), (unsigned long)sets.count,
            (unsigned long)[self slotEntriesForSlot:@"home.toolbar.action"].count,
            (unsigned long)[[self resolvedThemeTokens] count]];
}

@end
