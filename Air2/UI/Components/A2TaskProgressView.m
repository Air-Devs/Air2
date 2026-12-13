//
//  A2TaskProgressView.m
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
//
//  任务卡片 —— 下载任务列表的一项。
//  含状态点（运行中呼吸）、标题、副标题、进度条、暂停/继续按钮。
//

#import "A2TaskProgressView.h"
#import "A2ProgressBar.h"
#import "A2ThemeManager.h"
#import "A2Metrics.h"
#import "A2Typography.h"

@interface A2TaskProgressView ()
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) A2ProgressBar *bar;
@property (nonatomic, strong) UIButton *toggleButton;
@property (nonatomic, strong) UIView *statusDot;
@end

@implementation A2TaskProgressView

- (instancetype)initWithTitle:(NSString *)title subtitle:(NSString *)subtitle {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    _title = [title copy];
    _subtitle = [subtitle copy];
    _state = A2TaskStatePending;
    _allowsPause = YES;
    [self setup];
    return self;
}

- (void)setup {
    self.translatesAutoresizingMaskIntoConstraints = NO;

    _statusDot = [[UIView alloc] initWithFrame:CGRectZero];
    _statusDot.translatesAutoresizingMaskIntoConstraints = NO;
    _statusDot.layer.cornerRadius = 4;

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.font = [A2Typography titleCard];
    _titleLabel.text = _title;

    _subtitleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _subtitleLabel.font = [A2Typography caption];
    _subtitleLabel.text = _subtitle;

    UIStackView *textStack = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _subtitleLabel]];
    textStack.translatesAutoresizingMaskIntoConstraints = NO;
    textStack.axis = UILayoutConstraintAxisVertical;
    textStack.spacing = 2;

    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightSemibold];
    _toggleButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _toggleButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_toggleButton setImage:[UIImage systemImageNamed:@"pause.fill" withConfiguration:cfg]
                   forState:UIControlStateNormal];
    [_toggleButton addTarget:self action:@selector(handleToggle) forControlEvents:UIControlEventTouchUpInside];

    [self addSubview:_statusDot];
    [self addSubview:textStack];
    [self addSubview:_toggleButton];

    _bar = [[A2ProgressBar alloc] initWithFrame:CGRectZero];
    _bar.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_bar];

    [NSLayoutConstraint activateConstraints:@[
        [_statusDot.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_statusDot.centerYAnchor constraintEqualToAnchor:_titleLabel.centerYAnchor],
        [_statusDot.widthAnchor constraintEqualToConstant:8],
        [_statusDot.heightAnchor constraintEqualToConstant:8],

        [textStack.leadingAnchor constraintEqualToAnchor:_statusDot.trailingAnchor constant:A2SpaceS],
        [textStack.topAnchor constraintEqualToAnchor:self.topAnchor],
        [textStack.trailingAnchor constraintLessThanOrEqualToAnchor:_toggleButton.leadingAnchor constant:-A2SpaceS],

        [_toggleButton.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_toggleButton.centerYAnchor constraintEqualToAnchor:_titleLabel.centerYAnchor],
        [_toggleButton.widthAnchor constraintEqualToConstant:A2MinTouchTarget],
        [_toggleButton.heightAnchor constraintEqualToConstant:36],

        [_bar.topAnchor constraintEqualToAnchor:textStack.bottomAnchor constant:A2SpaceM],
        [_bar.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_bar.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_bar.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
    ]];

    [self applyTheme];

    [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(handleThemeChanged:)
                                              name:A2ThemeDidChangeNotification
                                            object:nil];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)setTitle:(NSString *)title {
    _title = [title copy];
    _titleLabel.text = title;
}

- (void)setSubtitle:(NSString *)subtitle {
    _subtitle = [subtitle copy];
    _subtitleLabel.text = subtitle;
}

- (void)setSpeedText:(NSString *)speedText {
    _speedText = [speedText copy];
    _bar.speedText = speedText;
}

- (void)setProgress:(CGFloat)progress {
    [self setProgress:progress animated:NO];
}

- (void)setProgress:(CGFloat)progress animated:(BOOL)animated {
    _progress = MAX(0, MIN(1, progress));
    [_bar setProgress:_progress animated:animated];
    _bar.detailText = [NSString stringWithFormat:@"%.0f%%", _progress * 100];
}

- (void)setState:(A2TaskState)state {
    _state = state;
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightSemibold];

    switch (state) {
        case A2TaskStateRunning:
            [_toggleButton setImage:[UIImage systemImageNamed:@"pause.fill" withConfiguration:cfg]
                           forState:UIControlStateNormal];
            _toggleButton.hidden = NO;
            break;
        case A2TaskStatePaused:
            [_toggleButton setImage:[UIImage systemImageNamed:@"play.fill" withConfiguration:cfg]
                           forState:UIControlStateNormal];
            _toggleButton.hidden = NO;
            break;
        case A2TaskStateCompleted:
            [_toggleButton setImage:[UIImage systemImageNamed:@"checkmark" withConfiguration:cfg]
                           forState:UIControlStateNormal];
            _toggleButton.hidden = NO;
            break;
        case A2TaskStateFailed:
            [_toggleButton setImage:[UIImage systemImageNamed:@"arrow.clockwise" withConfiguration:cfg]
                           forState:UIControlStateNormal];
            _toggleButton.hidden = NO;
            break;
        case A2TaskStatePending:
        default:
            _toggleButton.hidden = YES;
            break;
    }
    if (!self.allowsPause &&
        (state == A2TaskStateRunning || state == A2TaskStatePaused)) {
        _toggleButton.hidden = YES;
    }
    [self applyTheme];
}

- (void)setAllowsPause:(BOOL)allowsPause {
    _allowsPause = allowsPause;
    if (!allowsPause &&
        (_state == A2TaskStateRunning || _state == A2TaskStatePaused)) {
        _toggleButton.hidden = YES;
    }
}

- (void)handleToggle {
    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [fb impactOccurred];
    if (self.onTogglePause) self.onTogglePause();
}

- (void)handleThemeChanged:(NSNotification *)note {
    [self applyTheme];
}

- (void)applyTheme {
    A2ColorScheme *t = A2ThemeManager.shared.scheme;
    _titleLabel.textColor = t.cOnSurface;
    _subtitleLabel.textColor = t.cOnSurfaceVariant;

    switch (_state) {
        case A2TaskStateRunning:   _statusDot.backgroundColor = t.cPrimary; break;
        case A2TaskStateCompleted: _statusDot.backgroundColor = t.cSuccess; break;
        case A2TaskStateFailed:    _statusDot.backgroundColor = t.cError; break;
        case A2TaskStatePaused:    _statusDot.backgroundColor = t.cOutline; break;
        default:                   _statusDot.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.3]; break;
    }
    // 运行中的圆点呼吸，提示"正在动"
    if (_state == A2TaskStateRunning) {
        if (!_statusDot.layer.animationKeys.count) {
            CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"opacity"];
            pulse.fromValue = @1.0;
            pulse.toValue = @0.35;
            pulse.duration = 0.85;
            pulse.autoreverses = YES;
            pulse.repeatCount = HUGE_VALF;
            [_statusDot.layer addAnimation:pulse forKey:@"pulse"];
        }
    } else {
        [_statusDot.layer removeAllAnimations];
    }

    _toggleButton.tintColor = t.cOnSurfaceVariant;
    // ★无障碍★ 只有图标的按钮 VoiceOver 读不出任何东西；把状态说清楚。
    switch (_state) {
        case A2TaskStateRunning:   _toggleButton.accessibilityLabel = @"暂停"; break;
        case A2TaskStatePaused:    _toggleButton.accessibilityLabel = @"继续"; break;
        case A2TaskStateCompleted: _toggleButton.accessibilityLabel = @"已完成"; break;
        case A2TaskStateFailed:    _toggleButton.accessibilityLabel = @"重试"; break;
        case A2TaskStatePending:
        default:                   _toggleButton.accessibilityLabel = nil; break;
    }
}

@end
