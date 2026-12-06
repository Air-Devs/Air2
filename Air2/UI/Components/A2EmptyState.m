//
//  A2EmptyState.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2EmptyState.h"
#import "A2ColorScheme.h"
#import "A2ThemeManager.h"
#import "A2Typography.h"
#import "A2Metrics.h"
#import "A2PrimaryButton.h"

@interface A2EmptyState ()
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *messageLabel;
@property (nonatomic, strong) UIStackView *stack;
@property (nonatomic, strong, nullable) A2PrimaryButton *actionButton;
@end

@implementation A2EmptyState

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

- (instancetype)initWithSymbol:(NSString *)symbolName
                         title:(NSString *)title
                       message:(nullable NSString *)message {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        self.translatesAutoresizingMaskIntoConstraints = NO;

        UIImageSymbolConfiguration *config =
            [UIImageSymbolConfiguration configurationWithPointSize:36 weight:UIImageSymbolWeightRegular];
        _iconView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbolName withConfiguration:config]];
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;
        _iconView.contentMode = UIViewContentModeScaleAspectFit;

        _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _titleLabel.font = [A2Typography titleCard];
        _titleLabel.textAlignment = NSTextAlignmentCenter;
        _titleLabel.numberOfLines = 0;
        _titleLabel.text = title;

        _messageLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _messageLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _messageLabel.font = [A2Typography subtitleCard];
        _messageLabel.textAlignment = NSTextAlignmentCenter;
        _messageLabel.numberOfLines = 0;
        _messageLabel.text = message;

        NSMutableArray<UIView *> *arranged = [NSMutableArray arrayWithObjects:_iconView, _titleLabel, nil];
        if (message.length > 0) {
            [arranged addObject:_messageLabel];
        }

        _stack = [[UIStackView alloc] initWithArrangedSubviews:arranged];
        _stack.translatesAutoresizingMaskIntoConstraints = NO;
        _stack.axis = UILayoutConstraintAxisVertical;
        _stack.alignment = UIStackViewAlignmentCenter;
        _stack.spacing = A2SpaceM;

        [self addSubview:_stack];

        [NSLayoutConstraint activateConstraints:@[
            [_iconView.widthAnchor constraintEqualToConstant:48],
            [_iconView.heightAnchor constraintEqualToConstant:48],

            [_stack.topAnchor constraintEqualToAnchor:self.topAnchor constant:A2SpaceXXL],
            [_stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-A2SpaceXXL],
            [_stack.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [_stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.leadingAnchor constant:A2PageMargin],
            [_stack.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-A2PageMargin],
        ]];

        [self applyTheme];
    }
    return self;
}

- (void)setActionTitle:(NSString *)actionTitle {
    _actionTitle = [actionTitle copy];

    if (actionTitle.length == 0) {
        if (self.actionButton != nil) {
            [self.stack removeArrangedSubview:self.actionButton];
            [self.actionButton removeFromSuperview];
            self.actionButton = nil;
        }
        return;
    }

    if (self.actionButton == nil) {
        A2PrimaryButton *button = [[A2PrimaryButton alloc] initWithTitle:actionTitle
                                                                   style:A2ButtonStyleSecondary];
        button.translatesAutoresizingMaskIntoConstraints = NO;
        button.minHeight = A2ButtonHeight;
        [button addTarget:self action:@selector(handleAction) forControlEvents:UIControlEventTouchUpInside];
        [self.stack addArrangedSubview:button];
        [NSLayoutConstraint activateConstraints:@[
            [button.widthAnchor constraintGreaterThanOrEqualToConstant:168],
            [button.heightAnchor constraintEqualToConstant:A2ButtonHeight],
        ]];
        self.actionButton = button;
    } else {
        self.actionButton.title = actionTitle;
    }
    [self.actionButton applyTheme];
}

- (void)handleAction {
    if (self.onAction != nil) {
        self.onAction();
    }
}

- (void)applyTheme {
    A2ColorScheme *theme = A2ThemeManager.shared.scheme;
    self.iconView.tintColor = theme.cOnSurfaceVariant;
    self.titleLabel.textColor = theme.cOnSurface;
    self.messageLabel.textColor = theme.cOnSurfaceVariant;
    [self.actionButton applyTheme];
}

@end
