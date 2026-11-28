//
//  A2HomePluginCardsViewController.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  「可添加的插件卡片」页 —— 插件与主页之间**唯一**的用户动作发生地。
//
//  ## 为什么需要这一页（决策 2026-11-21）
//
//  插件只能「贡献卡片」，不写主页配置：装一个插件不该悄悄改掉用户的主页。
//  于是需要有地方把「插件贡献了、但还没上主页」的卡片列出来，由用户一张一张点。
//  没有这一页，`home.card` 这个贡献点就是一个用户永远看不到的能力。
//
//  ## 页面结构
//
//    ┌──────────────────────────────────────┐
//    │ 可添加                                │
//    │ [图标] 服务器状态      添加           │  ← 点一行 = 写进当前方案并落盘
//    │        来自插件「示例插件」           │
//    ├──────────────────────────────────────┤
//    │ 已在主页上（1）                        │
//    │ [图标] 服务器状态          移除       │
//    └──────────────────────────────────────┘
//
//  ## 边界
//
//  · 加 / 移都走 `A2HomeStore` 的那两个入口（校验、去重、原子写盘都在 Core），
//    本页不自己拼 JSON、也不自己改文档。
//  · 不提供档位 / 位置 / 排序 —— 那三样归主页编辑态（用户的东西）。
//  · 空列表要如实说「没有」，不画一行假的条目。
//

#import "A2BaseViewController.h"

NS_ASSUME_NONNULL_BEGIN

/// 入口：设置 › 插件 ›「可添加的插件卡片」（`A2SettingsViewController` 的插件分类）。
@interface A2HomePluginCardsViewController : A2BaseViewController
@end

NS_ASSUME_NONNULL_END
