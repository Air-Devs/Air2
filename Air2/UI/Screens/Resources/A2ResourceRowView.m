//
//  A2ResourceRowView.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2ResourceRowView.h"
#import "A2ResourceItem.h"
#import "A2Switch.h"
#import "A2ColorScheme.h"
#import "A2ThemeManager.h"
#import "A2Typography.h"
#import "A2Metrics.h"

@interface A2ResourceRowView ()
@property (nonatomic, strong) A2ResourceItem *item;
@property (nonatomic, strong) UIView *fillView;
@property (nonatomic, strong) UIView *iconBox;
@property (nonatomic, strong) UILabel *initialLabel;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *metaLabel;
@property (nonatomic, strong) UIStackView *textStack;
@property (nonatomic, strong, nullable) A2Switch *toggle;
@property (nonatomic, strong, nullable) UIButton *deleteButton;
@property (nonatomic, assign) BOOL canToggle;
@property (nonatomic, assign, getter=isEnabledState) BOOL enabledState;
@property (nonatomic, strong) UISelectionFeedbackGenerator *feedback;
@end

@implementation A2ResourceRowView

// 与头文件 NS_UNAVAILABLE 对应（声明/实现一致性检查要求有实现）。
- (instancetype)initWithFrame:(CGRect)frame {
    return nil;
}

- (instancetype)init {
    return [self initWithFrame:CGRectZero];
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    return nil;
}

- (instancetype)initWithItem:(A2ResourceItem *)item {
    self = [super initWithFrame:CGRectZero];
    if (!self) {
        return nil;
    }
    _item = item;
    _canToggle = (item.capabilities & A2ResourceCapabilityToggle) != 0;
    _enabledState = item.isEnabled;
    _feedback = [UISelectionFeedbackGenerator new];
    self.translatesAutoresizingMaskIntoConstraints = NO;

    [self buildSubviews];
    [self buildConstraints];
    [self applyTheme];

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(applyTheme)
                                               name:A2ThemeDidChangeNotification
                                             object:nil];
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

#pragma mark - 构建

- (void)buildSubviews {
    _fillView = [[UIView alloc] initWithFrame:CGRectZero];
    _fillView.translatesAutoresizingMaskIntoConstraints = NO;
    _fillView.userInteractionEnabled = NO;
    _fillView.layer.cornerRadius = A2RadiusM;
    _fillView.layer.cornerCurve = kCACornerCurveContinuous;
    [self addSubview:_fillView];

    _iconBox = [[UIView alloc] initWithFrame:CGRectZero];
    _iconBox.translatesAutoresizingMaskIntoConstraints = NO;
    _iconBox.layer.cornerRadius = A2RadiusS;
    _iconBox.layer.cornerCurve = kCACornerCurveContinuous;
    _iconBox.clipsToBounds = YES;
    [self addSubview:_iconBox];

    _initialLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _initialLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _initialLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    _initialLabel.textAlignment = NSTextAlignmentCenter;
    _initialLabel.text = self.item.displayName.length
        ? [[self.item.displayName substringToIndex:1] uppercaseString] : @"?";
    [_iconBox addSubview:_initialLabel];

    _nameLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _nameLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    _nameLabel.text = self.item.displayName;
    _nameLabel.numberOfLines = 1;
    _nameLabel.adjustsFontSizeToFitWidth = YES;
    _nameLabel.minimumScaleFactor = 0.75;

    _metaLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _metaLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _metaLabel.font = [A2Typography subtitleCard];
    _metaLabel.numberOfLines = 1;

    NSMutableArray<NSString *> *metaParts = [NSMutableArray array];
    if (self.item.subtitle.length > 0) {
        [metaParts addObject:self.item.subtitle];
    }
    if (self.item.detail.length > 0) {
        [metaParts addObject:self.item.detail];
    }
    _metaLabel.text = [metaParts componentsJoinedByString:@" · "];

    _textStack = [[UIStackView alloc] initWithArrangedSubviews:@[_nameLabel, _metaLabel]];
    _textStack.translatesAutoresizingMaskIntoConstraints = NO;
    _textStack.axis = UILayoutConstraintAxisVertical;
    _textStack.spacing = 1;
    [self addSubview:_textStack];

    if (self.canToggle) {
        _toggle = [[A2Switch alloc] initWithFrame:CGRectZero];
        _toggle.translatesAutoresizingMaskIntoConstraints = NO;
        [_toggle setOn:self.item.isEnabled animated:NO];
        __weak typeof(self) weakSelf = self;
        _toggle.onChange = ^(BOOL isOn) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            [strongSelf.feedback selectionChanged];
            if (strongSelf.onToggle) {
                strongSelf.onToggle(isOn);
            }
        };
        [self addSubview:_toggle];
    }

    if ((self.item.capabilities & A2ResourceCapabilityDelete) != 0) {
        UIImageSymbolConfiguration *cfg =
            [UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightMedium];
        _deleteButton = [UIButton buttonWithType:UIButtonTypeSystem];
        _deleteButton.translatesAutoresizingMaskIntoConstraints = NO;
        [_deleteButton setImage:[UIImage systemImageNamed:@"trash" withConfiguration:cfg]
                       forState:UIControlStateNormal];
        [_deleteButton addTarget:self action:@selector(handleDelete)
                forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:_deleteButton];
    }

    // 行身点按 = 拨开关（只有可开关的资源才响应；开关自身点击由 onChange 处理）。
    if (self.canToggle) {
        [self addTarget:self action:@selector(handleRowTap) forControlEvents:UIControlEventTouchUpInside];
    }
}

- (void)buildConstraints {
    NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray array];
    [constraints addObject:[self.heightAnchor constraintGreaterThanOrEqualToConstant:64]];

    [constraints addObjectsFromArray:@[
        [_fillView.topAnchor constraintEqualToAnchor:self.topAnchor],
        [_fillView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [_fillView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_fillView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],

        [_iconBox.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:A2SpaceM],
        [_iconBox.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_iconBox.widthAnchor constraintEqualToConstant:36],
        [_iconBox.heightAnchor constraintEqualToConstant:36],
        [_initialLabel.centerXAnchor constraintEqualToAnchor:_iconBox.centerXAnchor],
        [_initialLabel.centerYAnchor constraintEqualToAnchor:_iconBox.centerYAnchor],
    ]];

    // 尾部视图从右往左排：删除在最右，开关在其左。
    UIView *rightMost = nil;
    if (self.deleteButton != nil) {
        [constraints addObjectsFromArray:@[
            [self.deleteButton.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-A2SpaceS],
            [self.deleteButton.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [self.deleteButton.widthAnchor constraintEqualToConstant:A2MinTouchTarget],
            [self.deleteButton.heightAnchor constraintEqualToConstant:A2MinTouchTarget],
        ]];
        rightMost = self.deleteButton;
    }
    if (self.toggle != nil) {
        CGFloat trailing = rightMost ? -A2SpaceS : -A2SpaceM;
        NSLayoutXAxisAnchor *anchor = rightMost ? rightMost.leadingAnchor : self.trailingAnchor;
        [constraints addObjectsFromArray:@[
            [self.toggle.trailingAnchor constraintEqualToAnchor:anchor constant:trailing],
            [self.toggle.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        ]];
        rightMost = self.toggle;
    }

    [constraints addObjectsFromArray:@[
        [_textStack.leadingAnchor constraintEqualToAnchor:_iconBox.trailingAnchor constant:A2SpaceM],
        [_textStack.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
    ]];
    if (rightMost != nil) {
        [constraints addObject:[_textStack.trailingAnchor constraintLessThanOrEqualToAnchor:rightMost.leadingAnchor
                                                                                  constant:-A2SpaceS]];
    } else {
        [constraints addObject:[_textStack.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor
                                                                                  constant:-A2SpaceM]];
    }

    [NSLayoutConstraint activateConstraints:constraints];
}

#pragma mark - 交互

- (void)handleRowTap {
    BOOL desired = !self.isEnabledState;
    [self setEnabled:desired animated:YES];
    if (self.onToggle) {
        self.onToggle(desired);
    }
}

- (void)handleDelete {
    [self.feedback selectionChanged];
    if (self.onDelete) {
        self.onDelete();
    }
}

- (void)setEnabled:(BOOL)enabled animated:(BOOL)animated {
    _enabledState = enabled;
    [self.toggle setOn:enabled animated:animated];
    [self applyTheme];
}

#pragma mark - 主题

- (void)applyTheme {
    A2ColorScheme *t = A2ThemeManager.shared.scheme;
    self.fillView.backgroundColor = t.cSurfaceContainerLow;
    self.iconBox.backgroundColor = self.item.isValid ? t.cPrimaryContainer : t.cSurfaceContainerHighest;
    self.initialLabel.textColor = self.item.isValid ? t.cOnPrimaryContainer : t.cOnSurfaceVariant;
    self.nameLabel.textColor = self.item.isValid ? t.cOnSurface : t.cOnSurfaceVariant;
    self.metaLabel.textColor = t.cOnSurfaceVariant;
    self.deleteButton.tintColor = t.cError;
    [self.toggle applyTheme];

    BOOL dimmed = self.canToggle && !self.isEnabledState;
    self.alpha = dimmed ? 0.55 : 1.0;
}

@end
