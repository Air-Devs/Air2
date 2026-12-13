//
//  A2TaskDrawer.m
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

#import "A2TaskDrawer.h"
#import "A2TaskProgressView.h"
#import "A2ThemeManager.h"
#import "A2Metrics.h"
#import "A2Typography.h"

static const CGFloat kA2TaskDrawerPeekHeight = 18;

@interface A2TaskDrawer () <UIGestureRecognizerDelegate>
// ★原来是 UIVisualEffectView + SystemThickMaterialDark（系统深色材质）★
// 用户批注：下载进度界面太黑。二级界面一律 MD3、不用系统材质，
// 这里换成不透明的 MD3 surfaceContainerHigh 填充（与其它卡片同一层语义色）。
@property (nonatomic, strong) UIView *fillView;
@property (nonatomic, strong) UIView *grabber;
@property (nonatomic, strong) UILabel *summaryLabel;
@property (nonatomic, strong) UILabel *percentLabel;
@property (nonatomic, strong) UIButton *hideButton;
@property (nonatomic, assign) BOOL userHidden;
@property (nonatomic, strong) UIView *summaryTrack;
@property (nonatomic, strong) UIView *summaryFill;
@property (nonatomic, strong) UIScrollView *listScroll;
@property (nonatomic, strong) UIStackView *listStack;
@property (nonatomic, strong) NSLayoutConstraint *summaryFillWidth;
@property (nonatomic, strong) UITapGestureRecognizer *tapGesture;
@property (nonatomic, strong) UIPanGestureRecognizer *panGesture;
@property (nonatomic, assign) CGFloat panStartHeight;
@end

@implementation A2TaskDrawer

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    _collapsedHeight = 56;
    _expandedHeight = 280;

    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.clipsToBounds = YES;
    self.layer.cornerRadius = 22;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner;

    [self setupFill];
    [self setupSummary];
    [self setupList];

    // 拖拽手柄
    _grabber = [[UIView alloc] initWithFrame:CGRectZero];
    _grabber.translatesAutoresizingMaskIntoConstraints = NO;
    _grabber.layer.cornerRadius = 2;
    _grabber.userInteractionEnabled = NO;
    [self addSubview:_grabber];

    // 点击展开/收起
    _tapGesture = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTap)];
    [self addGestureRecognizer:_tapGesture];

    // ★不与内嵌列表的滚动抢手势★：展开态下手指落在列表区时，pan 应该归 UIScrollView；
    //   原来没有 delegate，拖列表会同时把抽屉高度一起拽着变。
    _panGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
    _panGesture.delegate = self;
    [self addGestureRecognizer:_panGesture];

    [NSLayoutConstraint activateConstraints:@[
        [_grabber.topAnchor constraintEqualToAnchor:self.topAnchor constant:8],
        [_grabber.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [_grabber.widthAnchor constraintEqualToConstant:36],
        [_grabber.heightAnchor constraintEqualToConstant:4],

        [_fillView.topAnchor constraintEqualToAnchor:self.topAnchor],
        [_fillView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [_fillView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_fillView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
    ]];

    [self applyTheme];

    [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(handleThemeChanged:)
                                              name:A2ThemeDidChangeNotification
                                            object:nil];
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

#pragma mark - 构建

- (void)setupFill {
    _fillView = [[UIView alloc] initWithFrame:CGRectZero];
    _fillView.translatesAutoresizingMaskIntoConstraints = NO;
    _fillView.userInteractionEnabled = NO;
    [self addSubview:_fillView];
}

- (void)setupSummary {
    _summaryLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _summaryLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _summaryLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightMedium];
    _summaryLabel.text = @"暂无任务";
    [self addSubview:_summaryLabel];

    _percentLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _percentLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _percentLabel.font = [A2Typography numeric];
    _percentLabel.textAlignment = NSTextAlignmentRight;
    _percentLabel.text = @"";
    [self addSubview:_percentLabel];

    _hideButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _hideButton.translatesAutoresizingMaskIntoConstraints = NO;
    UIImageSymbolConfiguration *hideCfg =
        [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightSemibold];
    [_hideButton setImage:[UIImage systemImageNamed:@"chevron.down" withConfiguration:hideCfg]
                 forState:UIControlStateNormal];
    _hideButton.accessibilityLabel = @"隐藏下载栏";
    [_hideButton addTarget:self action:@selector(handleHideTapped)
          forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_hideButton];

    _summaryTrack = [[UIView alloc] initWithFrame:CGRectZero];
    _summaryTrack.translatesAutoresizingMaskIntoConstraints = NO;
    _summaryTrack.layer.cornerRadius = 1.25;
    _summaryTrack.clipsToBounds = YES;
    [self addSubview:_summaryTrack];

    _summaryFill = [[UIView alloc] initWithFrame:CGRectZero];
    _summaryFill.translatesAutoresizingMaskIntoConstraints = NO;
    [_summaryTrack addSubview:_summaryFill];

    _summaryFillWidth = [_summaryFill.widthAnchor constraintEqualToConstant:0];

    [NSLayoutConstraint activateConstraints:@[
        [_summaryLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:A2SpaceXL],
        [_summaryLabel.centerYAnchor constraintEqualToAnchor:self.topAnchor constant:_collapsedHeight / 2],
        [_summaryLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_percentLabel.leadingAnchor constant:-A2SpaceS],

        [_percentLabel.trailingAnchor constraintEqualToAnchor:_hideButton.leadingAnchor
                                                      constant:-A2SpaceS],
        [_percentLabel.centerYAnchor constraintEqualToAnchor:_summaryLabel.centerYAnchor],
        [_percentLabel.widthAnchor constraintGreaterThanOrEqualToConstant:44],

        [_hideButton.trailingAnchor constraintEqualToAnchor:self.trailingAnchor
                                                   constant:-A2SpaceM],
        [_hideButton.centerYAnchor constraintEqualToAnchor:_summaryLabel.centerYAnchor],
        [_hideButton.widthAnchor constraintEqualToConstant:28],
        [_hideButton.heightAnchor constraintEqualToConstant:28],

        [_summaryTrack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_summaryTrack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_summaryTrack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [_summaryTrack.heightAnchor constraintEqualToConstant:2.5],

        [_summaryFill.leadingAnchor constraintEqualToAnchor:_summaryTrack.leadingAnchor],
        [_summaryFill.topAnchor constraintEqualToAnchor:_summaryTrack.topAnchor],
        [_summaryFill.bottomAnchor constraintEqualToAnchor:_summaryTrack.bottomAnchor],
    ]];
    _summaryFillWidth.active = YES;
}

- (void)setupList {
    _listScroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _listScroll.translatesAutoresizingMaskIntoConstraints = NO;
    _listScroll.showsVerticalScrollIndicator = YES;
    [self addSubview:_listScroll];

    _listStack = [[UIStackView alloc] initWithFrame:CGRectZero];
    _listStack.translatesAutoresizingMaskIntoConstraints = NO;
    _listStack.axis = UILayoutConstraintAxisVertical;
    _listStack.spacing = A2SpaceL;
    [_listScroll addSubview:_listStack];

    [NSLayoutConstraint activateConstraints:@[
        [_listScroll.topAnchor constraintEqualToAnchor:self.topAnchor constant:_collapsedHeight + A2SpaceS],
        [_listScroll.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:A2SpaceXL],
        [_listScroll.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-A2SpaceXL],
        [_listScroll.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-A2SpaceXL],

        [_listStack.topAnchor constraintEqualToAnchor:_listScroll.topAnchor],
        [_listStack.bottomAnchor constraintEqualToAnchor:_listScroll.bottomAnchor],
        [_listStack.leadingAnchor constraintEqualToAnchor:_listScroll.leadingAnchor],
        [_listStack.trailingAnchor constraintEqualToAnchor:_listScroll.trailingAnchor],
        [_listStack.widthAnchor constraintEqualToAnchor:_listScroll.widthAnchor],
    ]];
}

#pragma mark - 任务管理

- (void)addTaskView:(A2TaskProgressView *)taskView {
    [_listStack addArrangedSubview:taskView];
    taskView.alpha = 0;
    [UIView animateWithDuration:A2AnimDuration animations:^{ taskView.alpha = 1; }];
    [self updateVisibility];
}

- (void)removeTaskView:(A2TaskProgressView *)taskView {
    if (![_listStack.arrangedSubviews containsObject:taskView]) return;
    [UIView animateWithDuration:A2AnimDurationFast animations:^{
        taskView.alpha = 0;
        taskView.transform = CGAffineTransformMakeScale(0.96, 0.96);
    } completion:^(BOOL finished) {
        [self.listStack removeArrangedSubview:taskView];
        [taskView removeFromSuperview];
        [self updateVisibility];
    }];
}

- (void)setSummaryTitle:(NSString *)title progress:(CGFloat)progress speed:(NSString *)speed {
    _summaryLabel.text = title;
    _percentLabel.text = speed.length
        ? speed
        : [NSString stringWithFormat:@"%.0f%%", progress * 100];

    // ★不加动画★：任务中心 100ms 广播一次，0.35s 的布局动画会被反复重启，
    // 填充块一直在追目标、看着发黏，主线程还要每 100ms 起一个 UIViewPropertyAnimator。
    // 10Hz 的直接落位本身已经够连贯（任务页的行内进度块也是 animated:NO，同一口径）。
    _summaryFillWidth.constant = self.bounds.size.width * MAX(0, MIN(1, progress));
    [self setNeedsLayout];
}

- (void)updateVisibility {
    BOOL hasTasks = _listStack.arrangedSubviews.count > 0;
    if (!hasTasks) {
        // ★没有任务就必须收起并隐藏，不管之前是否展开/藏起过★
        _userHidden = NO;
        _expanded = NO;
        if (self.heightConstraint.constant != _collapsedHeight) {
            self.heightConstraint.constant = _collapsedHeight;
            [self.superview layoutIfNeeded];
        }
        [UIView animateWithDuration:A2AnimDuration animations:^{
            self.transform = CGAffineTransformMakeTranslation(0, self.collapsedHeight + 30);
            self.alpha = 0;
        }];
    } else {
        CGFloat target = _userHidden ? kA2TaskDrawerPeekHeight
                      : (_expanded ? _expandedHeight : _collapsedHeight);
        [UIView animateWithDuration:A2AnimDuration animations:^{
            self.heightConstraint.constant = target;
            [self.superview layoutIfNeeded];
            self.transform = CGAffineTransformIdentity;
            self.alpha = 1;
        }];
    }
}

#pragma mark - 展开 / 收起

#pragma mark UIGestureRecognizerDelegate

/// 展开态下，手指落在任务列表里 ⇒ 这是一次「滚列表」，pan 归 UIScrollView。
/// 只有点在摘要条 / 抓手那一带才当「拖抽屉高度」。
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer != _panGesture) return YES;
    if (!self.isExpanded) return YES;
    CGPoint p = [gestureRecognizer locationInView:self];
    return !CGRectContainsPoint(_listScroll.frame, p);
}

- (void)setExpanded:(BOOL)expanded animated:(BOOL)animated {
    if (_userHidden) _userHidden = NO;
    if (_expanded == expanded) return;
    _expanded = expanded;

    CGFloat target = expanded ? _expandedHeight : _collapsedHeight;
    void (^change)(void) = ^{
        self.heightConstraint.constant = target;
        [self.superview layoutIfNeeded];
    };

    if (animated) {
        UIViewPropertyAnimator *a = A2SpringAnimator(A2AnimDuration);
        [a addAnimations:change];
        [a startAnimation];
    } else {
        change();
    }

    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [fb impactOccurred];
}

- (void)setUserHidden:(BOOL)userHidden animated:(BOOL)animated {
    if (_userHidden == userHidden) return;
    _userHidden = userHidden;
    if (userHidden) _expanded = NO;

    CGFloat target = userHidden ? kA2TaskDrawerPeekHeight
                                : (_expanded ? _expandedHeight : _collapsedHeight);
    void (^change)(void) = ^{
        self.heightConstraint.constant = target;
        [self.superview layoutIfNeeded];
    };
    if (animated) {
        UIViewPropertyAnimator *a = A2SpringAnimator(A2AnimDuration);
        [a addAnimations:change];
        [a startAnimation];
    } else {
        change();
    }

    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [fb impactOccurred];
    if (self.onUserHiddenChanged) self.onUserHiddenChanged(userHidden);
}

- (void)handleHideTapped {
    [self setUserHidden:YES animated:YES];
}

/// 点击按钮（隐藏/暂停/取消）时不要让抽屉的 tap 手势再展开一次。
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    if (gestureRecognizer != _tapGesture) return YES;
    UIView *view = touch.view;
    while (view && view != self) {
        if ([view isKindOfClass:UIControl.class]) return NO;
        view = view.superview;
    }
    return YES;
}

- (void)handleTap {
    if (_userHidden) {
        [self setUserHidden:NO animated:YES];
        return;
    }
    [self setExpanded:!self.isExpanded animated:YES];
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    CGPoint translation = [pan translationInView:self.superview];
    CGFloat baseHeight = self.heightConstraint.constant;

    switch (pan.state) {
        case UIGestureRecognizerStateBegan:
            _panStartHeight = baseHeight;
            break;

        case UIGestureRecognizerStateChanged: {
            // 手指向上为负，抽屉变高；藏起时也能从 14pt 抓手往上拉。
            CGFloat h = _panStartHeight - translation.y;
            h = MAX(kA2TaskDrawerPeekHeight, MIN(_expandedHeight, h));
            self.heightConstraint.constant = h;
            [self.superview layoutIfNeeded];
            break;
        }

        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled: {
            CGFloat velocity = [pan velocityInView:self.superview].y;
            CGFloat h = self.heightConstraint.constant;
            BOOL shouldExpand;
            if (fabs(velocity) > 400) {
                shouldExpand = (velocity < 0);
            } else {
                CGFloat mid = (_collapsedHeight + _expandedHeight) / 2;
                shouldExpand = (h > mid);
            }

            if (h <= kA2TaskDrawerPeekHeight + 12 && velocity > 200) {
                [self setUserHidden:YES animated:YES];
            } else {
                [self setExpanded:shouldExpand animated:YES];
            }
            break;
        }

        default:
            break;
    }
}

#pragma mark - 主题

- (void)handleThemeChanged:(NSNotification *)note {
    [self applyTheme];
}

- (void)applyTheme {
    A2ColorScheme *t = A2ThemeManager.shared.scheme;
    // MD3 表面（不透明），替代原来的 SystemThickMaterialDark 深色材质
    _fillView.backgroundColor = t.cSurfaceContainerHigh;
    _grabber.backgroundColor = [t.cOnSurfaceVariant colorWithAlphaComponent:0.5];
    _summaryLabel.textColor = t.cOnSurface;
    _percentLabel.textColor = t.cPrimary;
    _hideButton.tintColor = t.cOnSurfaceVariant;
    _summaryTrack.backgroundColor = [t.cOnSurface colorWithAlphaComponent:0.12];
    _summaryFill.backgroundColor = t.cPrimary;
    self.layer.borderWidth = 0.5;
    self.layer.borderColor = [t.cOutlineVariant colorWithAlphaComponent:0.9].CGColor;
}

@end
