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
#import "A2Metrics.h"
#import "A2ThemeManager.h"
#import "A2Typography.h"

@interface A2PluginNativePageViewController ()
@property (nonatomic, strong) A2PluginPageDescriptor *page;
@property (nonatomic, copy, nullable) NSString *pluginName;

- (UIView *)viewForNode:(NSDictionary<NSString *, id> *)node;
- (NSString *)textForLabel:(NSDictionary<NSString *, id> *)label;
- (void)closePage;
@end

@implementation A2PluginNativePageViewController

- (instancetype)initWithPage:(A2PluginPageDescriptor *)page
                  pluginName:(nullable NSString *)pluginName {
    self = [super init];
    if (self) {
        _page = page;
        _pluginName = [pluginName copy];
    }
    return self;
}

- (instancetype)init {
    return nil;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    NSString *title = self.page.titleText.length ? self.page.titleText
                                                  : self.page.titleI18n;
    self.pageTitle = title.length ? title : self.page.pageId;
    [self renderRoot];
}

- (void)renderRoot {
    UIView *rootView = [self viewForNode:self.page.root];
    if (rootView != nil) [self.contentStack addArrangedSubview:rootView];
    if (self.pluginName.length > 0) {
        UILabel *footer = [[UILabel alloc] initWithFrame:CGRectZero];
        footer.text = [NSString stringWithFormat:@"由「%@」提供的内置页面", self.pluginName];
        footer.font = [A2Typography caption];
        footer.textColor = A2ThemeManager.shared.scheme.cOnSurfaceVariant;
        footer.textAlignment = NSTextAlignmentCenter;
        footer.numberOfLines = 2;
        [self.contentStack addArrangedSubview:footer];
    }
}

- (UIView *)viewForNode:(NSDictionary<NSString *, id> *)node {
    if (![node isKindOfClass:NSDictionary.class]) return nil;
    NSString *component = node[@"component"];
    if (![component isKindOfClass:NSString.class]) return nil;
    A2ColorScheme *theme = A2ThemeManager.shared.scheme;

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
            UIView *childView = [self viewForNode:child];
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
            UIView *childView = [self viewForNode:child];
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
            UIView *childView = [self viewForNode:child];
            if (childView != nil) [stack addArrangedSubview:childView];
        }
        return stack;
    }

    if ([component isEqualToString:@"text.label"] ||
        [component isEqualToString:@"text.caption"] ||
        [component isEqualToString:@"text.heading"]) {
        UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
        label.text = [self textForLabel:node[@"label"]];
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
        BOOL hasClose = node[@"action"] != nil;
        if (hasClose) {
            [button addAction:[UIAction actionWithHandler:^(UIAction *action) {
                (void)action;
                [self closePage];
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

- (void)closePage {
    if (self.navigationController != nil) {
        [self.navigationController popViewControllerAnimated:YES];
    } else {
        [self dismissViewControllerAnimated:YES completion:nil];
    }
}

@end
