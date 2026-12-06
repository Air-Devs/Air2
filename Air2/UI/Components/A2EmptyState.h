//
//  A2EmptyState.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  统一空态 —— 图标 + 标题 + 说明 + 可选动作。
//
//  为什么抽组件：旧页面各自拼 card + label + 文案，同类空态在不同页长得不一样，
//  文案也各写各的。这里按 MD3 规格统一（图标 48 onSurfaceVariant、
//  标题 titleSmall、说明 labelSmall onSurfaceVariant），供资源列表与其它页面复用。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface A2EmptyState : UIView

- (instancetype)initWithSymbol:(NSString *)symbolName
                         title:(NSString *)title
                       message:(nullable NSString *)message NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithFrame:(CGRect)frame NS_UNAVAILABLE;
- (instancetype)init NS_UNAVAILABLE;
- (instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;

/// 可选的动作按钮文案（设置后显示按钮）。为空则只显示图文。
@property (nonatomic, copy, nullable) NSString *actionTitle;

/// 动作回调。
@property (nonatomic, copy, nullable) void (^onAction)(void);

/// 主题变化后由页面调用。
- (void)applyTheme;

@end

NS_ASSUME_NONNULL_END
