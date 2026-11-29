//
//  A2PluginNativePageViewController.m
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

#import "A2PluginNativePageViewController.h"

#import "A2Icon.h"
#import "A2Log.h"
#import "A2Metrics.h"
#import "A2PluginContributionHost.h"
#import "A2PluginInstaller.h"
#import "A2PluginLaunchFileResolver.h"
#import "A2PluginManifest.h"
#import "A2PluginPageBinding.h"
#import "A2PluginRegistry.h"
#import "A2PluginSettingsStore.h"
#import "A2ThemeManager.h"
#import "A2Toast.h"
#import "A2Typography.h"
#import "A2VersionManager.h"

@interface A2PluginNativePageViewController ()
@property (nonatomic, copy) NSArray<A2PluginPageDescriptor *> *pages;
@property (nonatomic, strong) A2PluginPageDescriptor *page;
@property (nonatomic, copy, nullable) NSString *pluginName;

- (UIView *)viewForNode:(NSDictionary<NSString *, id> *)node;
- (UIView *)viewForNode:(NSDictionary<NSString *, id> *)node
            itemContext:(nullable NSDictionary<NSString *, id> *)itemContext;
- (UIView *)imageViewForAsset:(NSString *)asset;
- (nullable id)itemValueForBinding:(NSString *)binding
                       itemContext:(nullable NSDictionary<NSString *, id> *)itemContext;
- (NSString *)textForLabel:(NSDictionary<NSString *, id> *)label;
- (NSString *)textForTextNode:(NSDictionary<NSString *, id> *)node
                  itemContext:(nullable NSDictionary<NSString *, id> *)itemContext;
- (void)handleActionValue:(id)actionValue;
- (void)openPageId:(NSString *)pageId;
- (BOOL)performSetSetting:(NSDictionary<NSString *, id> *)payload;
- (void)showToast:(NSString *)message;
- (void)closePage;
@end

@implementation A2PluginNativePageViewController

- (instancetype)initWithPages:(NSArray<A2PluginPageDescriptor *> *)pages
                  currentPage:(A2PluginPageDescriptor *)page
                   pluginName:(nullable NSString *)pluginName {
    self = [super init];
    if (self) {
        _pages = [pages copy] ?: @[];
        _page = page;
        _pluginName = [pluginName copy];
    }
    return self;
}

- (instancetype)initWithPage:(A2PluginPageDescriptor *)page
                  pluginName:(nullable NSString *)pluginName {
    return [self initWithPages:(page != nil ? @[ page ] : @[]) currentPage:page pluginName:pluginName];
}

- (instancetype)init {
    return nil;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self applyPageChrome];
    [self renderRoot];
}

- (void)applyPageChrome {
    NSString *title = self.page.titleText.length ? self.page.titleText
                                                  : self.page.titleI18n;
    self.pageTitle = title.length ? title : self.page.pageId;
}

- (void)renderRoot {
    UIView *rootView = [self viewForNode:self.page.root];
    if (rootView != nil) [self.contentStack addArrangedSubview:rootView];
    NSString *provider = self.pluginName.length ? self.pluginName : self.page.pluginId;
    if (provider.length > 0) {
        UILabel *footer = [[UILabel alloc] initWithFrame:CGRectZero];
        footer.text = [NSString stringWithFormat:@"由「%@」提供的内置页面", provider];
        footer.font = [A2Typography caption];
        footer.textColor = A2ThemeManager.shared.scheme.cOnSurfaceVariant;
        footer.textAlignment = NSTextAlignmentCenter;
        footer.numberOfLines = 2;
        [self.contentStack addArrangedSubview:footer];
    }
}

- (UIView *)viewForNode:(NSDictionary<NSString *, id> *)node {
    return [self viewForNode:node itemContext:nil];
}

- (UIView *)viewForNode:(NSDictionary<NSString *, id> *)node
            itemContext:(NSDictionary<NSString *, id> *)itemContext {
    if (![node isKindOfClass:NSDictionary.class]) return nil;
    NSString *component = node[@"component"];
    if (![component isKindOfClass:NSString.class]) return nil;
    A2ColorScheme *theme = A2ThemeManager.shared.scheme;

    if ([component isEqualToString:@"list"]) {
        UIStackView *stack = [[UIStackView alloc] initWithFrame:CGRectZero];
        stack.axis = UILayoutConstraintAxisVertical;
        stack.spacing = A2SpaceS;
        NSArray *items = node[@"items"] ?: @[];
        NSDictionary *template = node[@"itemTemplate"];
        if ([items isKindOfClass:NSArray.class] && [template isKindOfClass:NSDictionary.class]) {
            for (NSDictionary *item in items) {
                UIView *row = [self viewForNode:template
                                    itemContext:[item isKindOfClass:NSDictionary.class] ? item : nil];
                if (row != nil) [stack addArrangedSubview:row];
            }
        }
        return stack;
    }

    if ([component isEqualToString:@"image.asset"]) {
        NSString *asset = node[@"asset"];
        return [self imageViewForAsset:[asset isKindOfClass:NSString.class] ? asset : @""];
    }

    if ([component isEqualToString:@"list.row"]) {
        UIStackView *stack = [[UIStackView alloc] initWithFrame:CGRectZero];
        stack.axis = UILayoutConstraintAxisHorizontal;
        stack.spacing = A2SpaceS;
        stack.alignment = UIStackViewAlignmentCenter;
        stack.distribution = UIStackViewDistributionFill;
        for (NSDictionary *child in node[@"children"] ?: @[]) {
            UIView *childView = [self viewForNode:child itemContext:itemContext];
            if (childView != nil) [stack addArrangedSubview:childView];
        }
        return stack;
    }

    if ([component isEqualToString:@"grid"]) {
        NSInteger columns = [node[@"columns"] integerValue];
        if (columns < 1 || columns > 4) columns = 1;
        UIStackView *grid = [[UIStackView alloc] initWithFrame:CGRectZero];
        grid.axis = UILayoutConstraintAxisVertical;
        grid.spacing = A2SpaceS;
        NSArray *children = [node[@"children"] isKindOfClass:NSArray.class] ? node[@"children"] : @[];
        NSMutableArray<UIView *> *views = [NSMutableArray array];
        for (NSDictionary *child in children) {
            UIView *childView = [self viewForNode:child itemContext:itemContext];
            if (childView != nil) [views addObject:childView];
        }
        for (NSUInteger index = 0; index < views.count; index += (NSUInteger)columns) {
            UIStackView *row = [[UIStackView alloc] initWithFrame:CGRectZero];
            row.axis = UILayoutConstraintAxisHorizontal;
            row.spacing = A2SpaceS;
            row.distribution = UIStackViewDistributionFillEqually;
            row.alignment = UIStackViewAlignmentFill;
            NSUInteger end = MIN(index + (NSUInteger)columns, views.count);
            for (NSUInteger i = index; i < end; i++) [row addArrangedSubview:views[i]];
            [grid addArrangedSubview:row];
        }
        return grid;
    }

    if ([component isEqualToString:@"progress.linear"]) {
        UIStackView *stack = [[UIStackView alloc] initWithFrame:CGRectZero];
        stack.axis = UILayoutConstraintAxisVertical;
        stack.spacing = A2SpaceXS;
        if (node[@"label"] != nil) {
            UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
            label.text = [self textForLabel:node[@"label"]];
            label.font = [A2Typography caption];
            label.textColor = theme.cOnSurfaceVariant;
            [stack addArrangedSubview:label];
        }
        UIProgressView *progress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        progress.progress = [node[@"value"] floatValue];
        progress.progressTintColor = theme.cPrimary;
        [stack addArrangedSubview:progress];
        return stack;
    }

    if ([component isEqualToString:@"switch.toggle"]) {
        NSString *setting = node[@"setting"];
        UIStackView *row = [[UIStackView alloc] initWithFrame:CGRectZero];
        row.axis = UILayoutConstraintAxisHorizontal;
        row.spacing = A2SpaceS;
        row.alignment = UIStackViewAlignmentCenter;
        UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
        label.text = [self textForLabel:node[@"label"]];
        label.font = [A2Typography body];
        label.textColor = theme.cOnSurface;
        label.numberOfLines = 0;
        [row addArrangedSubview:label];
        UISwitch *toggle = [[UISwitch alloc] initWithFrame:CGRectZero];
        A2PluginSettingsStore *store = [A2PluginContributionHost settingsStore];
        toggle.on = [store boolForPluginId:self.page.pluginId key:setting defaultValue:NO];
        A2PluginRegistryEntry *entry =
            [[A2PluginContributionHost packageRegistry] entryForPluginId:self.page.pluginId];
        BOOL canWrite = entry != nil &&
                        [entry.permissionsGranted containsObject:@"settings.write"];
        for (A2PluginCriticalGrant *grant in entry.criticalGrants) {
            if ([grant.permissionId isEqualToString:@"settings.write"]) canWrite = YES;
        }
        if (entry == nil || !entry.isEnabled || !canWrite) {
            toggle.enabled = NO;
            label.textColor = theme.cOnSurfaceVariant;
            [A2Log log:@"[A2-PLUGIN-PAGE] 静态 switch 禁用 plugin=%@ setting=%@（需要 settings.write）",
             self.page.pluginId, setting];
        } else {
            __weak typeof(self) weakSelf = self;
            [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
                (void)action;
                __strong typeof(weakSelf) self = weakSelf;
                BOOL ok = [self performSetSetting:@{ @"key": setting ?: @"",
                                                     @"value": @(toggle.isOn) }];
                if (!ok) toggle.on = !toggle.isOn;
            }] forControlEvents:UIControlEventValueChanged];
        }
        [row addArrangedSubview:toggle];
        return row;
    }

    if ([component isEqualToString:@"column"] ||
        [component isEqualToString:@"row"] ||
        [component isEqualToString:@"scroll"]) {
        UIStackView *stack = [[UIStackView alloc] initWithFrame:CGRectZero];
        stack.axis = [component isEqualToString:@"row"] ? UILayoutConstraintAxisHorizontal
                                                        : UILayoutConstraintAxisVertical;
        stack.spacing = A2SpaceS;
        stack.alignment = UIStackViewAlignmentFill;
        stack.distribution = UIStackViewDistributionFill;
        for (NSDictionary *child in node[@"children"] ?: @[]) {
            UIView *childView = [self viewForNode:child itemContext:itemContext];
            if (childView != nil) [stack addArrangedSubview:childView];
        }
        return stack;
    }

    if ([component isEqualToString:@"card"]) {
        UIView *card = [[UIView alloc] initWithFrame:CGRectZero];
        card.backgroundColor = theme.cSurfaceContainerLow;
        card.layer.cornerRadius = A2RadiusXL;
        card.layer.cornerCurve = kCACornerCurveContinuous;
        UIStackView *stack = [[UIStackView alloc] initWithFrame:CGRectZero];
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        stack.axis = UILayoutConstraintAxisVertical;
        stack.spacing = A2SpaceS;
        for (NSDictionary *child in node[@"children"] ?: @[]) {
            UIView *childView = [self viewForNode:child itemContext:itemContext];
            if (childView != nil) [stack addArrangedSubview:childView];
        }
        [card addSubview:stack];
        [NSLayoutConstraint activateConstraints:@[
            [stack.topAnchor constraintEqualToAnchor:card.topAnchor constant:A2SpaceL],
            [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-A2SpaceL],
            [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:A2SpaceL],
            [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-A2SpaceL],
        ]];
        return card;
    }

    if ([component isEqualToString:@"section"]) {
        UIStackView *stack = [[UIStackView alloc] initWithFrame:CGRectZero];
        stack.axis = UILayoutConstraintAxisVertical;
        stack.spacing = A2SpaceS;
        NSString *heading = [self textForLabel:node[@"label"]];
        if (heading.length > 0) {
            UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
            label.text = heading;
            label.font = [A2Typography titleCard];
            label.textColor = theme.cOnSurface;
            label.numberOfLines = 1;
            [stack addArrangedSubview:label];
        }
        for (NSDictionary *child in node[@"children"] ?: @[]) {
            UIView *childView = [self viewForNode:child itemContext:itemContext];
            if (childView != nil) [stack addArrangedSubview:childView];
        }
        return stack;
    }

    if ([component isEqualToString:@"text.label"] ||
        [component isEqualToString:@"text.caption"] ||
        [component isEqualToString:@"text.heading"]) {
        UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
        label.text = [self textForTextNode:node itemContext:itemContext];
        label.textColor = [component isEqualToString:@"text.caption"]
            ? theme.cOnSurfaceVariant : theme.cOnSurface;
        label.font = [component isEqualToString:@"text.heading"]
            ? [A2Typography titleCard]
            : ([component isEqualToString:@"text.caption"] ? [A2Typography caption]
                                                           : [A2Typography body]);
        NSNumber *maxLines = node[@"maxLines"];
        label.numberOfLines = maxLines != nil ? [maxLines integerValue]
                                              : ([component isEqualToString:@"text.label"] ? 1 : 0);
        label.lineBreakMode = NSLineBreakByTruncatingTail;
        return label;
    }

    if ([component isEqualToString:@"button.primary"] ||
        [component isEqualToString:@"button.secondary"] ||
        [component isEqualToString:@"button.text"]) {
        NSString *title = [self textForLabel:node[@"label"]];
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        [button setTitle:title forState:UIControlStateNormal];
        button.titleLabel.font = [A2Typography button];
        [button.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
        [button.widthAnchor constraintGreaterThanOrEqualToConstant:120].active = YES;
        button.layer.cornerRadius = 20;
        button.layer.cornerCurve = kCACornerCurveContinuous;
        if ([component isEqualToString:@"button.primary"]) {
            button.backgroundColor = theme.cPrimary;
            [button setTitleColor:theme.cOnPrimary forState:UIControlStateNormal];
        } else if ([component isEqualToString:@"button.secondary"]) {
            button.backgroundColor = theme.cSecondaryContainer;
            [button setTitleColor:theme.cOnSecondaryContainer forState:UIControlStateNormal];
        } else {
            [button setTitleColor:theme.cPrimary forState:UIControlStateNormal];
        }
        id actionValue = node[@"action"];
        if (actionValue != nil) {
            __weak typeof(self) weakSelf = self;
            [button addAction:[UIAction actionWithHandler:^(UIAction *action) {
                (void)action;
                [weakSelf handleActionValue:actionValue];
            }] forControlEvents:UIControlEventTouchUpInside];
        } else {
            button.enabled = NO;
        }
        return button;
    }

    if ([component isEqualToString:@"badge.status"]) {
        UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
        label.text = [self textForLabel:node[@"label"]];
        label.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        label.textColor = theme.cOnSecondaryContainer;
        label.backgroundColor = theme.cSecondaryContainer;
        label.textAlignment = NSTextAlignmentCenter;
        label.layer.cornerRadius = A2RadiusS;
        label.layer.masksToBounds = YES;
        [label.heightAnchor constraintEqualToConstant:24].active = YES;
        return label;
    }

    if ([component isEqualToString:@"icon.glyph"]) {
        UIImageSymbolConfiguration *cfg =
            [UIImageSymbolConfiguration configurationWithPointSize:20
                                                            weight:UIImageSymbolWeightMedium];
        UIImage *image = [UIImage systemImageNamed:
                          [A2Icon symbolForSemanticIconID:node[@"icon"]]
                                withConfiguration:cfg];
        if (image == nil) return nil;
        UIImageView *imageView = [[UIImageView alloc] initWithImage:image];
        imageView.contentMode = UIViewContentModeCenter;
        imageView.tintColor = theme.cOnSurfaceVariant;
        [imageView.heightAnchor constraintEqualToConstant:32].active = YES;
        return imageView;
    }

    if ([component isEqualToString:@"divider"]) {
        UIView *line = [[UIView alloc] initWithFrame:CGRectZero];
        line.backgroundColor = theme.cOutlineVariant;
        [line.heightAnchor constraintEqualToConstant:1].active = YES;
        return line;
    }

    if ([component isEqualToString:@"spacer"]) {
        NSNumber *value = node[@"value"];
        UIView *space = [[UIView alloc] initWithFrame:CGRectZero];
        [space.heightAnchor constraintEqualToConstant:[value doubleValue] > 0
             ? [value doubleValue] : A2SpaceM].active = YES;
        return space;
    }

    return nil;
}

- (NSString *)textForLabel:(NSDictionary<NSString *, id> *)label {
    if (![label isKindOfClass:NSDictionary.class]) return @"";
    NSString *text = label[@"text"];
    if ([text isKindOfClass:NSString.class] && text.length > 0) return text;
    NSString *i18n = label[@"i18n"];
    if ([i18n isKindOfClass:NSString.class] && i18n.length > 0) return i18n;
    return @"";
}

- (nullable id)itemValueForBinding:(NSString *)binding
                       itemContext:(NSDictionary<NSString *, id> *)itemContext {
    if (![binding hasPrefix:@"item."] || itemContext == nil) return nil;
    NSString *path = [binding substringFromIndex:5];
    id current = itemContext;
    for (NSString *segment in [path componentsSeparatedByString:@"."]) {
        if (![current isKindOfClass:NSDictionary.class]) return nil;
        current = ((NSDictionary *)current)[segment];
    }
    return current;
}

- (NSString *)textForTextNode:(NSDictionary<NSString *, id> *)node
                  itemContext:(NSDictionary<NSString *, id> *)itemContext {
    id binding = node[@"binding"];
    if (![binding isKindOfClass:NSString.class]) return [self textForLabel:node[@"label"]];
    id itemValue = [self itemValueForBinding:(NSString *)binding itemContext:itemContext];
    if (itemValue != nil) return [A2PluginPageBinding displayStringForValue:itemValue];
    A2PluginSettingsStore *store = [A2PluginContributionHost settingsStore];
    id value = [A2PluginPageBinding resolveBinding:(NSString *)binding
                                          pluginId:self.page.pluginId
                                     pluginVersion:self.page.pluginVersion
                              settingsValueProvider:^id(NSString *pluginId, NSString *key) {
        return [store valueForPluginId:pluginId key:key];
    }
                                 currentVersionName:A2VersionManager.shared.currentVersion.name];
    return [A2PluginPageBinding displayStringForValue:value];
}

- (UIView *)imageViewForAsset:(NSString *)asset {
    A2ColorScheme *theme = A2ThemeManager.shared.scheme;
    UIImage *image = nil;
    if (asset.length > 0) {
        A2PluginInstaller *installer = [A2PluginContributionHost installer];
        NSString *root = [installer installedDirectoryForPluginId:self.page.pluginId error:NULL];
        A2PluginManifest *manifest = [installer installedManifestForPluginId:self.page.pluginId
                                                                      error:NULL];
        NSError *error = nil;
        NSDictionary *resolved =
            [A2PluginLaunchFileResolver resolveScopedPath:
                [@"plugin:" stringByAppendingString:asset]
                                                pluginRoot:root
                                                   gameDir:nil
                                                  manifest:manifest
                                            expectedSHA256:nil
                                              expectedSize:nil
                                        allowedExtensions:@[ @"png", @"jpg", @"jpeg" ]
                                                 maxBytes:8ULL * 1024ULL * 1024ULL
                                                    error:&error];
        if (resolved != nil) {
            image = [UIImage imageWithContentsOfFile:resolved[@"resolvedPath"]];
        } else {
            [A2Log log:@"[A2-PLUGIN-PAGE] image.asset 加载失败 plugin=%@ asset=%@：%@",
             self.page.pluginId, asset, error.localizedDescription ?: @"未知原因"];
        }
    }
    if (image != nil) {
        UIImageView *imageView = [[UIImageView alloc] initWithImage:image];
        imageView.contentMode = UIViewContentModeScaleAspectFit;
        imageView.translatesAutoresizingMaskIntoConstraints = NO;
        [imageView.heightAnchor constraintLessThanOrEqualToConstant:240].active = YES;
        [imageView.heightAnchor constraintGreaterThanOrEqualToConstant:48].active = YES;
        return imageView;
    }

    UIView *placeholder = [[UIView alloc] initWithFrame:CGRectZero];
    placeholder.backgroundColor = theme.cSurfaceContainerLow;
    placeholder.layer.cornerRadius = A2RadiusM;
    UIStackView *stack = [[UIStackView alloc] initWithFrame:CGRectZero];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = A2SpaceXS;
    UIImageView *icon = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"photo"]];
    icon.tintColor = theme.cOnSurfaceVariant;
    icon.contentMode = UIViewContentModeCenter;
    [stack addArrangedSubview:icon];
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.text = @"图片不可用";
    label.font = [A2Typography caption];
    label.textColor = theme.cOnSurfaceVariant;
    label.textAlignment = NSTextAlignmentCenter;
    [stack addArrangedSubview:label];
    [placeholder addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:placeholder.topAnchor constant:A2SpaceM],
        [stack.bottomAnchor constraintEqualToAnchor:placeholder.bottomAnchor constant:-A2SpaceM],
        [stack.leadingAnchor constraintEqualToAnchor:placeholder.leadingAnchor constant:A2SpaceM],
        [stack.trailingAnchor constraintEqualToAnchor:placeholder.trailingAnchor constant:-A2SpaceM],
    ]];
    return placeholder;
}

#pragma mark - 动作

- (void)handleActionValue:(id)actionValue {
    NSString *actionId = nil;
    NSDictionary<NSString *, id> *payload = nil;
    if ([actionValue isKindOfClass:NSString.class]) {
        actionId = actionValue;
    } else if ([actionValue isKindOfClass:NSDictionary.class]) {
        NSDictionary *action = actionValue;
        actionId = action[@"id"];
        id payloadValue = action[@"payload"];
        if ([payloadValue isKindOfClass:NSDictionary.class]) payload = payloadValue;
    }

    if ([actionId isEqualToString:@"host.close"]) {
        [self closePage];
    } else if ([actionId isEqualToString:@"host.openPage"]) {
        NSString *pageId = payload[@"pageId"];
        [self openPageId:pageId];
    } else if ([actionId isEqualToString:@"host.toast"]) {
        NSString *message = payload[@"message"];
        [self showToast:message];
    } else if ([actionId isEqualToString:@"host.setSetting"]) {
        [self performSetSetting:payload];
    } else {
        [A2Log log:@"[A2-PLUGIN-PAGE] 未知动作已拒绝 plugin=%@ action=%@", self.page.pluginId, actionId ?: @""];
        [self showToast:@"未知操作"];
    }
}

- (void)openPageId:(NSString *)pageId {
    if (![pageId isKindOfClass:NSString.class] || pageId.length == 0) {
        [self showToast:@"页面不存在"];
        return;
    }
    if ([pageId isEqualToString:self.page.pageId]) {
        [self showToast:@"已经在这个页面"];
        return;
    }
    A2PluginPageDescriptor *target = nil;
    for (A2PluginPageDescriptor *candidate in self.pages) {
        if ([candidate.pageId isEqualToString:pageId]) {
            target = candidate;
            break;
        }
    }
    if (target == nil) {
        [A2Log log:@"[A2-PLUGIN-PAGE] host.openPage 目标不存在 plugin=%@ page=%@",
         self.page.pluginId, pageId];
        [self showToast:@"页面不存在"];
        return;
    }
    A2PluginNativePageViewController *controller =
        [[A2PluginNativePageViewController alloc] initWithPages:self.pages
                                                  currentPage:target
                                                   pluginName:self.pluginName];
    if (self.navigationController != nil) {
        [self.navigationController pushViewController:controller animated:YES];
    } else {
        UINavigationController *navigation =
            [[UINavigationController alloc] initWithRootViewController:controller];
        [self presentViewController:navigation animated:YES completion:nil];
    }
}

- (BOOL)performSetSetting:(NSDictionary<NSString *, id> *)payload {
    NSString *key = payload[@"key"];
    id value = payload[@"value"];
    if (key.length == 0 || ![value isKindOfClass:NSNumber.class]) {
        [self showToast:@"设置参数不合法"];
        return NO;
    }

    A2PluginRegistry *registry = [A2PluginContributionHost packageRegistry];
    A2PluginRegistryEntry *entry = [registry entryForPluginId:self.page.pluginId];
    if (entry == nil || !entry.isEnabled) {
        [self showToast:@"插件未启用，不能写设置"];
        return NO;
    }
    BOOL granted = [entry.permissionsGranted containsObject:@"settings.write"];
    for (A2PluginCriticalGrant *grant in entry.criticalGrants) {
        if ([grant.permissionId isEqualToString:@"settings.write"]) granted = YES;
    }
    if (!granted) {
        [A2Log log:@"[A2-PLUGIN-PAGE] host.setSetting 越权拒绝 plugin=%@ key=%@（需要 settings.write）",
         self.page.pluginId, key];
        [self showToast:@"插件没有写设置权限，已拒绝"];
        return NO;
    }

    BOOL declared = NO;
    for (A2PluginSlotContribution *item in [[A2PluginContributionHost contributionRegistry] settingsItems]) {
        if ([item.pluginId isEqualToString:self.page.pluginId] &&
            [item.identifier isEqualToString:key] &&
            [item.component isEqualToString:@"switch.toggle"]) {
            declared = YES;
            break;
        }
    }
    if (!declared) {
        [self showToast:@"这个设置项不属于该插件"];
        return NO;
    }

    NSError *error = nil;
    BOOL ok = [[A2PluginContributionHost settingsStore] applyBoolValue:[value boolValue]
                                                         forPluginId:self.page.pluginId
                                                                 key:key
                                                               error:&error];
    if (!ok) {
        [A2Log log:@"[A2-PLUGIN-PAGE] host.setSetting 写入失败 plugin=%@ key=%@：%@",
         self.page.pluginId, key, error.localizedDescription ?: @"未知原因"];
        [self showToast:@"设置保存失败"];
        return NO;
    }
    [A2Log criterion:@"[A2-PLUGIN-PAGE] host.setSetting 已保存 plugin=%@ key=%@ value=%@",
     self.page.pluginId, key, [value boolValue] ? @"on" : @"off"];
    [self showToast:@"设置已更新"];
    return YES;
}

- (void)showToast:(NSString *)message {
    NSString *text = [message isKindOfClass:NSString.class] ? message : @"";
    if (text.length == 0) return;
    [A2Toast show:text inView:self.view];
}

- (void)closePage {
    if (self.navigationController != nil) {
        [self.navigationController popViewControllerAnimated:YES];
    } else {
        [self dismissViewControllerAnimated:YES completion:nil];
    }
}

@end
