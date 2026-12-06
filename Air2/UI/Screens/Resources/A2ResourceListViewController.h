//
//  A2ResourceListViewController.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  已安装资源通用列表页 —— 单一数据源（A2ResourceStore）+ 能力驱动渲染。
//
//  页面本身不认识「模组 / 资源包 / 光影 / 存档 / 截图」的差异：
//  开关、删除入口由 item.capabilities 决定；文案与空态按 kind 集中映射。
//  新增一类资源 = 装配层多给一个 Provider，本页不改。
//

#import "A2BaseViewController.h"
#import "A2ResourceStore.h"
#import "A2ResourceKind.h"

NS_ASSUME_NONNULL_BEGIN

@interface A2ResourceListViewController : A2BaseViewController

- (instancetype)initWithStore:(A2ResourceStore *)store
                         kind:(A2ResourceKind)kind NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// 打开预览的出口。页面本身不认识「图片/文本/网页」，
/// 由装配层决定点开后是什么（当前用于截图 → 全屏查看器）。
/// 为 nil 时行身不响应点按（没有预览能力就不装样子）。
@property (nonatomic, copy, nullable) void (^previewHandler)(UIViewController *host,
                                                             A2ResourceItem *item);

@end

NS_ASSUME_NONNULL_END
