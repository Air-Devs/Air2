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
@property (nonatomic, strong) UIStackView *trailingStack;
@property (nonatomic, strong, nullable) A2Switch *toggle;
@property (nonatomic, strong, nullable) UIButton *moveEarlierButton;
@property (nonatomic, strong, nullable) UIButton *moveLaterButton;
@property (nonatomic, strong, nullable) UIButton *moreButton;
@property (nonatomic, strong, nullable) UIButton *deleteButton;
@property (nonatomic, assign) BOOL canToggle;
@property (nonatomic, assign) BOOL canReorder;
@property (nonatomic, assign) BOOL canMoveEarlier;
@property (nonatomic, assign) BOOL canMoveLater;
@property (nonatomic, assign, getter=isEnabledState) BOOL enabledState;
@property (nonatomic, strong) UISelectionFeedbackGenerator *feedback;

- (void)buildSubviews;
- (void)buildConstraints;
- (UIButton *)makeTrailingButtonWithSymbol:(NSString *)symbol action:(SEL)action;
- (void)refreshTrailingVisibility;
- (void)handleRowTap;
- (void)handleMoveEarlier;
- (void)handleMoveLater;
- (void)handleMore;
- (void)handleDelete;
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
    _canReorder = (item.capabilities & A2ResourceCapabilityReorder) != 0;
    _canMoveEarlier = YES;
    _canMoveLater = YES;
    _enabledState = item.isEnabled;
    _feedback = [UISelectionFeedbackGenerator new];
    self.translatesAutoresizingMaskIntoConstraints = NO;

    [self buildSubviews];
    [self buildConstraints];
    [self refreshTrailingVisibility];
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
    // 首字母块要够重才压得住 36×36 的底：这里不用排版 token（token 最重只到 semibold）。
    _initialLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    _initialLabel.textAlignment = NSTextAlignmentCenter;
    _initialLabel.text = self.item.displayName.length
        ? [[self.item.displayName substringToIndex:1] uppercaseString] : @"?";
    [_iconBox addSubview:_initialLabel];

    _nameLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _nameLabel.font = [A2Typography titleCard];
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
    }

    if (self.canReorder) {
        _moveEarlierButton = [self makeTrailingButtonWithSymbol:@"chevron.up"
                                                          action:@selector(handleMoveEarlier)];
        _moveEarlierButton.accessibilityLabel = @"上移";
        _moveLaterButton = [self makeTrailingButtonWithSymbol:@"chevron.down"
                                                       action:@selector(handleMoveLater)];
        _moveLaterButton.accessibilityLabel = @"下移";
    }

    A2ResourceCapabilities extras = A2ResourceCapabilityRename
                                  | A2ResourceCapabilityDuplicate
                                  | A2ResourceCapabilityExport;
    if ((self.item.capabilities & extras) != 0) {
        _moreButton = [self makeTrailingButtonWithSymbol:@"ellipsis" action:@selector(handleMore)];
        _moreButton.accessibilityLabel = [NSString stringWithFormat:@"%@ 的更多操作", self.item.displayName];
    }

    if ((self.item.capabilities & A2ResourceCapabilityDelete) != 0) {
        _deleteButton = [self makeTrailingButtonWithSymbol:@"trash" action:@selector(handleDelete)];
        _deleteButton.accessibilityLabel = [NSString stringWithFormat:@"删除 %@", self.item.displayName];
    }

    NSMutableArray<UIView *> *trailing = [NSMutableArray array];
    if (self.toggle != nil) [trailing addObject:self.toggle];
    if (self.moveEarlierButton != nil) [trailing addObject:self.moveEarlierButton];
    if (self.moveLaterButton != nil) [trailing addObject:self.moveLaterButton];
    if (self.moreButton != nil) [trailing addObject:self.moreButton];
    if (self.deleteButton != nil) [trailing addObject:self.deleteButton];

    _trailingStack = [[UIStackView alloc] initWithArrangedSubviews:trailing];
    _trailingStack.translatesAutoresizingMaskIntoConstraints = NO;
    _trailingStack.axis = UILayoutConstraintAxisHorizontal;
    _trailingStack.alignment = UIStackViewAlignmentCenter;
    _trailingStack.spacing = A2SpaceXS;
    [self addSubview:_trailingStack];

    // 行身点按：可开关的拨开关；不可开关但有 Preview 的打开预览（例如截图）。
    BOOL canPreview = (self.item.capabilities & A2ResourceCapabilityPreview) != 0;
    if (self.canToggle || canPreview) {
        [self addTarget:self action:@selector(handleRowTap) forControlEvents:UIControlEventTouchUpInside];
    }
}

- (UIButton *)makeTrailingButtonWithSymbol:(NSString *)symbol action:(SEL)action {
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightMedium];
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button setImage:[UIImage systemImageNamed:symbol withConfiguration:cfg]
            forState:UIControlStateNormal];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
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

        [_trailingStack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-A2SpaceS],
        [_trailingStack.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],

        [_textStack.leadingAnchor constraintEqualToAnchor:_iconBox.trailingAnchor constant:A2SpaceM],
        [_textStack.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_textStack.trailingAnchor constraintLessThanOrEqualToAnchor:_trailingStack.leadingAnchor
                                                            constant:-A2SpaceS],
    ]];

    // 尾部按钮统一 44×44（MD3 最小触控目标）。
    for (UIButton *button in @[self.moveEarlierButton, self.moveLaterButton,
                               self.moreButton, self.deleteButton]) {
        if (button != nil) {
            [constraints addObjectsFromArray:@[
                [button.widthAnchor constraintEqualToConstant:A2MinTouchTarget],
                [button.heightAnchor constraintEqualToConstant:A2MinTouchTarget],
            ]];
        }
    }

    [NSLayoutConstraint activateConstraints:constraints];
}

#pragma mark - 状态

- (void)setOrdering:(BOOL)ordering {
    _ordering = ordering;
    [self refreshTrailingVisibility];
    [self applyTheme];
}

- (void)setCanMoveEarlier:(BOOL)earlier later:(BOOL)later {
    _canMoveEarlier = earlier;
    _canMoveLater = later;
    self.moveEarlierButton.enabled = earlier;
    self.moveLaterButton.enabled = later;
    [self applyTheme];
}

/// 常规态只要开关/删除，排序态只要上下移；不可排序的条目在排序态留空。
- (void)refreshTrailingVisibility {
    BOOL ordering = self.isOrdering;
    self.toggle.hidden = ordering;
    self.moreButton.hidden = ordering;
    self.deleteButton.hidden = ordering;
    self.moveEarlierButton.hidden = !ordering;
    self.moveLaterButton.hidden = !ordering;
}

#pragma mark - 交互

- (void)handleRowTap {
    if (self.isOrdering) {
        return;
    }
    if (!self.canToggle) {
        if (self.onTap) {
            self.onTap();
        }
        return;
    }
    BOOL desired = !self.isEnabledState;
    [self setEnabled:desired animated:YES];
    if (self.onToggle) {
        self.onToggle(desired);
    }
}

- (void)handleMoveEarlier {
    [self.feedback selectionChanged];
    if (self.onMoveEarlier) {
        self.onMoveEarlier();
    }
}

- (void)handleMoveLater {
    [self.feedback selectionChanged];
    if (self.onMoveLater) {
        self.onMoveLater();
    }
}

- (void)handleMore {
    [self.feedback selectionChanged];
    if (self.onMore) {
        self.onMore();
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
    self.moreButton.tintColor = t.cOnSurfaceVariant;
    self.deleteButton.tintColor = t.cError;

    UIColor *arrowColor = t.cOnSurfaceVariant;
    self.moveEarlierButton.tintColor = self.canMoveEarlier
        ? arrowColor : [arrowColor colorWithAlphaComponent:0.3];
    self.moveLaterButton.tintColor = self.canMoveLater
        ? arrowColor : [arrowColor colorWithAlphaComponent:0.3];

    [self.toggle applyTheme];

    BOOL dimmed = self.canToggle && !self.isEnabledState && !self.isOrdering;
    self.alpha = dimmed ? 0.55 : 1.0;
}

@end
