//
//  A2ScreenshotResourceProvider.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  screenshots 目录的 Provider。
//
//  截图不是「可配置的资源」：没有启用态、没有元数据文件，只有文件名（游戏用
//  时间戳命名）与磁盘属性。所以这里不引入模型类 —— 直接从文件属性拼 Item，
//  少一层没有信息量的中间对象。
//
//  能力：Delete | Preview | Export
//    · Preview 用 item.iconPath 指回图片本身（列表页据此打开查看器）；
//    · Export 由查看器里的分享面板完成（不在这里另开一条导出路径）。
//

#import <Foundation/Foundation.h>
#import "A2ResourceProvider.h"

NS_ASSUME_NONNULL_BEGIN

@interface A2ScreenshotResourceProvider : NSObject <A2ResourceProvider>

/// directory 是该版本实际的 screenshots 目录。
- (instancetype)initWithScreenshotsDirectory:(NSString *)directory NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
