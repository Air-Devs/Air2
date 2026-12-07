//
//  A2Metrics.m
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

#import "A2Metrics.h"

#pragma mark - 间距

const CGFloat A2SpaceXS  = 4;
const CGFloat A2SpaceS   = 8;
const CGFloat A2SpaceM   = 12;
const CGFloat A2SpaceL   = 16;
const CGFloat A2SpaceXL  = 24;
const CGFloat A2SpaceXXL = 32;

const CGFloat A2CardPadding       = 12;
const CGFloat A2CardSpacing       = 12;
const CGFloat A2PanelOuterPadding = 12;

/// 二级页面的左右边距用 16 —— 比操作区宽一点，
/// 因为页面内容没有卡片包裹，需要更多呼吸空间。
const CGFloat A2PageMargin        = 16;

const CGFloat A2ContentMaxWidth   = 680;

#pragma mark - 圆角

const CGFloat A2RadiusXS = 4;
const CGFloat A2RadiusS  = 8;
const CGFloat A2RadiusM  = 12;
const CGFloat A2RadiusL  = 16;
const CGFloat A2RadiusXL = 28;

#pragma mark - 高度

const CGFloat A2TopBarHeight   = 52;
const CGFloat A2ButtonHeight   = 52;
const CGFloat A2MinTouchTarget = 44;

#pragma mark - 头像

const CGFloat A2AvatarSizeLarge = 64;
const CGFloat A2AvatarSizeSmall = 48;

#pragma mark - 布局

/// 操作区 : 内容区 = 3 : 7。
/// 这个比例让左侧背景有足够的展示空间，右侧操作区不显臃肿。
const CGFloat A2PanelWidthRatio = 0.30;

/// 高度够时可以用更宽松的布局（多展示一块区域）
const CGFloat A2TallLayoutThreshold = 600;

#pragma mark - 动效

// ★2026-11-07 用户拍板：对齐 iOS 17 观感★
const NSTimeInterval A2AnimDuration     = 0.35;
const NSTimeInterval A2AnimDurationFast = 0.18;
const NSTimeInterval A2AnimDurationSlow = 0.6;
const NSTimeInterval A2AnimDurationCard = 0.40;   // 卡片入场 0.4s

/// MD3 Expressive 的弹簧比标准 MD3 更有弹性，
/// damping 取 0.72（标准是 0.78），回弹更明显。
// ★iOS 17 基准★ damping 0.9、初速 0（推入/返回的标准手感）
const CGFloat A2SpringDamping  = 0.90;
const CGFloat A2SpringVelocity = 0.0;

const NSTimeInterval A2CardStaggerDelay = 0.03;   // 逐个入场 0.03s
/// ★卡片逐个入场最多 6 个★：再多就不 stagger（后面的直接同时出现，避免"排队"感）
const NSUInteger A2CardStaggerLimit = 6;

#pragma mark - 动画器

BOOL A2ReduceMotionEnabled(void) {
    return UIAccessibilityIsReduceMotionEnabled();
}

/// 线性/缓出动画器：给「减弱动态效果」的瞬时切换和纯淡入使用。
/// UIViewPropertyAnimator 没有裸的 initWithDuration:，必须带 timingParameters。
static UIViewPropertyAnimator *A2EaseOutAnimator(NSTimeInterval duration) {
    UICubicTimingParameters *params =
        [[UICubicTimingParameters alloc] initWithAnimationCurve:UIViewAnimationCurveEaseOut];
    return [[UIViewPropertyAnimator alloc] initWithDuration:duration timingParameters:params];
}

/// 「减弱动态效果」下的瞬时动画器：保留 UIViewPropertyAnimator 的
/// completion 语义，但不再有可见的弹簧 / 位移。
static UIViewPropertyAnimator *A2InstantAnimator(void) {
    return A2EaseOutAnimator(0.01);
}

UIViewPropertyAnimator *A2SpringAnimator(NSTimeInterval duration) {
    if (A2ReduceMotionEnabled()) return A2InstantAnimator();
    UISpringTimingParameters *params =
        [[UISpringTimingParameters alloc] initWithDampingRatio:A2SpringDamping
                                              initialVelocity:CGVectorMake(0, A2SpringVelocity)];
    return [[UIViewPropertyAnimator alloc] initWithDuration:duration timingParameters:params];
}

UIViewPropertyAnimator *A2StandardSpring(void) {
    return A2SpringAnimator(A2AnimDuration);
}

/// 更软的弹簧：damping 高、初速低，适合大面积元素（背景、抽屉）
UIViewPropertyAnimator *A2SoftSpring(NSTimeInterval duration) {
    if (A2ReduceMotionEnabled()) return A2InstantAnimator();
    UISpringTimingParameters *params =
        [[UISpringTimingParameters alloc] initWithDampingRatio:0.88
                                              initialVelocity:CGVectorMake(0, 0.1)];
    return [[UIViewPropertyAnimator alloc] initWithDuration:duration timingParameters:params];
}

/// MD3 Expressive 风格：回弹更强，用于「启动游戏」这类强调操作。
/// 系统自带的 damping 在 0.7 附近会明显「弹一下」，正是 expressive 的观感。
UIViewPropertyAnimator *A2ExpressiveSpring(NSTimeInterval duration) {
    if (A2ReduceMotionEnabled()) return A2InstantAnimator();
    UISpringTimingParameters *params =
        [[UISpringTimingParameters alloc] initWithDampingRatio:0.72
                                              initialVelocity:CGVectorMake(0, 0.5)];
    return [[UIViewPropertyAnimator alloc] initWithDuration:duration timingParameters:params];
}

#pragma mark - 卡片入场

/// 卡片依次入场：淡入 + 上浮 16pt，每个延迟 staggerDelay 依次启动。
///
/// UIViewPropertyAnimator 没有可写的 delay 属性（只有只读的查询属性），
/// 所以错峰必须靠 dispatch_after 实现。
UIViewPropertyAnimator *A2AnimateCardEntrance(NSArray<UIView *> *views,
                                              CGFloat staggerDelay,
                                              void (^completion)(void)) {
    if (views.count == 0) return nil;

    // 减弱动态效果：去掉上浮与逐个延迟，只做一次短淡入。
    if (A2ReduceMotionEnabled()) {
        for (UIView *v in views) {
            v.alpha = 0;
            v.transform = CGAffineTransformIdentity;
        }
        UIViewPropertyAnimator *a = A2EaseOutAnimator(0.15);
        [a addAnimations:^{
            for (UIView *v in views) v.alpha = 1;
        }];
        if (completion) {
            [a addCompletion:^(UIViewAnimatingPosition pos) { completion(); }];
        }
        [a startAnimation];
        return a;
    }

    __block UIViewPropertyAnimator *firstAnimator = nil;

    for (NSUInteger i = 0; i < views.count; i++) {
        UIView *v = views[i];
        v.alpha = 0;
        v.transform = CGAffineTransformMakeTranslation(0, 16);

        // ★最多 6 个逐个入场★ 之后的元素统一在最后一批出现
        const NSUInteger staggerIndex = MIN(i, A2CardStaggerLimit - 1);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(staggerIndex * staggerDelay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIViewPropertyAnimator *a = A2ExpressiveSpring(A2AnimDurationCard);
            [a addAnimations:^{
                v.alpha = 1;
                v.transform = CGAffineTransformIdentity;
            }];
            if (i == views.count - 1 && completion) {
                [a addCompletion:^(UIViewAnimatingPosition pos) { completion(); }];
            }
            [a startAnimation];

            if (i == 0) firstAnimator = a;
        });
    }

    return firstAnimator;
}
