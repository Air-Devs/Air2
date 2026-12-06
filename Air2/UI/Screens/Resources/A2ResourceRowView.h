//
//  A2ResourceRowView.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  已安装资源列表的一行 —— 能力驱动：开关/删除只在能力位开启时出现。
//
//  为什么不是 UITableViewCell：A2BaseViewController 的二级页统一用滚动容器
//  （contentStack），全仓没有第二套列表机制。为一行资源引入 UITableView
//  会多出一套 cell 复用/数据源/滚动嵌套规则，反而更难维护；
//  资源条目量级（数十到数百）用行视图完全够用。后续确需虚拟化再单独立项迁移。
//
//  视觉沿用版本模组页的既有行形态（独立圆角卡片 + 首字母图标 + 双行文本 + 尾部操作），
//  保证「模组管理」从旧页迁到新页时观感不变。
//

#import <UIKit/UIKit.h>
#import "A2ResourceItem.h"

NS_ASSUME_NONNULL_BEGIN

@interface A2ResourceRowView : UIControl

- (instancetype)initWithItem:(A2ResourceItem *)item NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithFrame:(CGRect)frame NS_UNAVAILABLE;
- (instancetype)init NS_UNAVAILABLE;
- (instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;

@property (nonatomic, strong, readonly) A2ResourceItem *item;

/// 开关翻转（参数是期望的新状态，不是当前状态）。
@property (nonatomic, copy, nullable) void (^onToggle)(BOOL desiredEnabled);

/// 删除。
@property (nonatomic, copy, nullable) void (^onDelete)(void);

/// 外部回写开关态（操作失败时回滚到旧值，不重扫）。
- (void)setEnabled:(BOOL)enabled animated:(BOOL)animated;

- (void)applyTheme;

@end

NS_ASSUME_NONNULL_END
