//
//  A2ResourceRowView.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  已安装资源列表的一行 —— 能力驱动：开关 / 排序 / 删除只在能力位开启时出现。
//
//  为什么不是 UITableViewCell：A2BaseViewController 的二级页统一用滚动容器
//  （contentStack），全仓没有第二套列表机制。为一行资源引入 UITableView
//  会多出一套 cell 复用/数据源/滚动嵌套规则，反而更难维护；
//  资源条目量级（数十到数百）用行视图完全够用。后续确需虚拟化再单独立项迁移。
//
//  视觉沿用版本模组页的既有行形态（独立圆角卡片 + 首字母图标 + 双行文本 + 尾部操作），
//  保证「模组管理」从旧页迁到新页时观感不变。
//
//  ★两种尾部形态★
//    · 常规：开关（可开关的）+ 删除（可删的）
//    · 排序：上移 / 下移，只在页面进入「排序」态且该条目可排序时出现
//  用同一个横向 stack 承载，靠 hidden 切换 —— 不做两套布局，也不重排行视图。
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

/// 行身点按（条目不可开关、但有 Preview 能力时走这里，例如打开截图）。
@property (nonatomic, copy, nullable) void (^onTap)(void);

/// 「更多」——重命名 / 复制 / 导出这类非高频动作统一收进弹出菜单。
/// 只有条目带 Rename / Duplicate / Export 任一位时才出现该按钮。
@property (nonatomic, copy, nullable) void (^onMore)(void);

/// 上移 / 下移（仅在排序态、且条目可排序时可见）。
@property (nonatomic, copy, nullable) void (^onMoveEarlier)(void);
@property (nonatomic, copy, nullable) void (^onMoveLater)(void);

/// 页面级「排序」开关。YES 时尾部换成上移/下移。
@property (nonatomic, assign, getter=isOrdering) BOOL ordering;

/// 是否已在首位 / 末位（排序态下置灰，避免点了没反应）。
- (void)setCanMoveEarlier:(BOOL)earlier later:(BOOL)later;

/// 外部回写开关态（操作失败时回滚到旧值，不重扫）。
- (void)setEnabled:(BOOL)enabled animated:(BOOL)animated;

- (void)applyTheme;

@end

NS_ASSUME_NONNULL_END
