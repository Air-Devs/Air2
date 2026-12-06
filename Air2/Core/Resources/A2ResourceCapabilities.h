//
//  A2ResourceCapabilities.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  资源能力位 —— UI 渲染的唯一判据。
//
//  目的：把「哪类资源能做什么」从代码分支变成数据。
//  列表页只读这些位决定显示开关 / 删除 / 排序 / 更新入口，
//  禁止在 UI 层写 `if (kind == A2ResourceKindMod)` 这类分支。
//  新增能力 = 加一位 + 在对应 Provider 声明 + 能力矩阵黄金表改一行。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_OPTIONS(NSUInteger, A2ResourceCapabilities) {
    A2ResourceCapabilityNone      = 0,
    A2ResourceCapabilityToggle    = 1 << 0, ///< 启用 / 禁用
    A2ResourceCapabilityDelete    = 1 << 1, ///< 删除
    A2ResourceCapabilityRename    = 1 << 2, ///< 重命名
    A2ResourceCapabilityReorder   = 1 << 3, ///< 调整优先级顺序
    A2ResourceCapabilityUpdate    = 1 << 4, ///< 在线检查 / 更新
    A2ResourceCapabilityDuplicate = 1 << 5, ///< 复制
    A2ResourceCapabilityExport    = 1 << 6, ///< 导出 / 分享
    A2ResourceCapabilityPreview   = 1 << 7, ///< 缩略图 / 详情
};

NS_ASSUME_NONNULL_END
