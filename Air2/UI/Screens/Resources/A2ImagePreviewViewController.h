//
//  A2ImagePreviewViewController.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  全屏图片查看器 —— 截图预览的唯一出口。
//
//  为什么不继承 A2BaseViewController：这一页要「图独占整个屏幕」，
//  顶栏、滚动容器、页面背景全部不需要。MD3 里全屏媒体观看器用 scrim
//  （近黑底 + 白色控件），与普通二级页的实心表面是两套规格。
//
//  做什么：显示原图、分享（导出）、关闭。不做缩放/翻页 ——
//  截图管理的核心是「看清 + 发出去 + 删掉」，缩放交给系统手势的部分先不加复杂度。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface A2ImagePreviewViewController : UIViewController

/// imagePath 必须是本地图片绝对路径。
- (instancetype)initWithImagePath:(NSString *)imagePath NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithNibName:(nullable NSString *)nameOrNil
                         bundle:(nullable NSBundle *)nibOrNil NS_UNAVAILABLE;
- (instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;
- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
