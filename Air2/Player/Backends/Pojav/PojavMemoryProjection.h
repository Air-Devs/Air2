//
//  PojavMemoryProjection.h
//  Air2
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  隔离区：Pojav 后端的「内存档位」投影（★纯函数，Foundation-only★）。
//
//  ── 为什么需要这个文件（ADR-030 决定 2）──────────────────────────────────
//  上游 `JavaLauncher.m` 里读的是 `A2MemorySettings.shared` 的四个成员：
//
//      effectiveHeapMB / deviceMemoryMB / processLimitMB / mode
//
//  而本仓**有一个同名类** `A2MemorySettings`，它是 `Air2/UI/Screens/Settings` 下的
//  **设置页构建器**（`+ (A2SettingsSection *)buildWithHost:`，声明在 `A2SettingsSections.h`），
//  与本仓的 `A2LaunchMemory`（Utils 叶子层，纯预算计算）也**不是**同一个东西。
//
//  ⇒ 上游那句 `#import "A2MemorySettings.h"` 搬进来有两条错路：
//     ① 本仓没有这个头 ⇒ 编译失败（会当场暴露，这是好事）；
//     ② 有人把它改成 `#import "A2SettingsSections.h"` ⇒ 隔离区 import 了 `UI/`（R2 直接违规），
//        而且类型形状对不上（没有 `effectiveHeapMB`）。
//  ⇒ 正确做法就是本文件：把「上游那四个成员」做成一次纯函数投影，
//     底层**只用** `A2LaunchMemory` 的预算函数（安全顶 / 档位 / 钳制都在那里，不在这里重写）。
//
//  ★不要在本文件里重新实现一遍预算算法★：那会让「-Xmx 到底怎么算」出现第二份真相
//  （O5 的同类问题）。本文件只做**形状翻译**与**差异记账**。
//
//  ── 与上游的语义差异（★真机上对不上账时先看这里★）──────────────────────
//  | 项 | 上游 `A2MemorySettings` | 本仓（经本投影） |
//  |---|---|---|
//  | 自动档 | `min(物理内存 × ratio, 进程上限 × 0.8)`，ratio 用户可调 0.2~0.8 | `安全顶 = 真实 available − 1200MB`（拿不到 available 时退化为 `物理内存 × 0.6`） |
//  | 手动档 | 用户 MB，上限 = 进程上限 | 用户 MB，上限 = **安全顶**（超顶必被 jetsam 杀，无 Java 异常） |
//  | `processLimitMB` | jetsam 阈值估算 | = 安全顶。★两者不是同一个量，不要拿来互比★ |
//  | `ratio` | 有 | **没有**（`A2Settings` 只有 `memoryMode` + `ramAllocationMB`）⇒ 投影不提供 ratio，也不臆造 |
//
//  结论：本仓自动档**比上游保守**（按真实可用内存算，而不是按设备总量乘比例）。
//  差异集中在「同一台设备上本仓给的 -Xmx 更小」这一个方向上，不会反过来撑破 jetsam 阈值。
//

#import <Foundation/Foundation.h>

#import "A2LaunchMemory.h"   // A2MemoryProbe / A2LaunchMemoryMode / 预算函数（唯一真相）

NS_ASSUME_NONNULL_BEGIN

/// 一次内存投影的结果（★不可变值对象★）。
/// 字段名与上游 `A2MemorySettings` 对齐，好让 `JavaLauncher.m` 的调用点改动最小。
@interface PojavMemoryPlan : NSObject

/// 最终生效的堆大小（MB）—— 对应上游 `effectiveHeapMB`，也就是 `-Xmx` 里那个数。
@property (nonatomic, readonly) NSInteger effectiveHeapMB;

/// 设备物理内存（MB）—— 对应上游 `deviceMemoryMB`。读数拿不到时为 0（不猜）。
@property (nonatomic, readonly) NSInteger deviceMemoryMB;

/// 本仓口径的「进程上限」（MB）—— 对应上游 `processLimitMB`，此处 **= 安全堆顶**。
@property (nonatomic, readonly) NSInteger processLimitMB;

/// 用户配置的堆大小（MB）。自动档下它是 0（不参与取值），原样带出来只为判据行。
@property (nonatomic, readonly) NSInteger requestedMB;

/// 档位（自动 / 手动）。
@property (nonatomic, readonly) A2LaunchMemoryMode mode;

/// ★钳制是否真的发生了★：手动填了比安全顶更大的值 ⇒ YES。
/// 为什么单独标出来：真机上「我明明填了 4096，日志里却是 2048」如果只表现为数字不同，
/// 会被当成 bug 查；标出来后它就是一条**预期行为**。
@property (nonatomic, readonly) BOOL clampedByCeiling;

/// 探测来源（`api` / `default`）—— 直接透传 `A2MemoryProbe.source`，判据行用它区分
/// 「按真实读数算的」与「按退化估算算的」。
@property (nonatomic, readonly, copy) NSString *probeSource;

/// 档位名（`auto` / `manual`）—— 日志用，避免各处自己写三元表达式。
@property (nonatomic, readonly, copy) NSString *modeName;

/// 判据行：`[POJAV-MEM] mode=manual req=4096 ceiling=2048 xmx=2048 clamped=1 phys=6144 src=api`
/// ★它是一条可 grep 的机器判据★，不是给人看的散文。
- (NSString *)summaryLine;

@end

/// 内存投影（★纯函数，无副作用、不读全局、不写盘★）。
@interface PojavMemoryProjection : NSObject

/// 由一次探测 + 用户配置算最终堆。
///
/// @param availableMB 进程当前可安全申请的内存（MB）；≤0 表示没拿到权威读数 ⇒ 走退化路径。
/// @param physicalMB  设备物理内存（MB）；≤0 表示也没有 ⇒ 用默认值保底。
/// @param requestedMB 用户配置值（MB）；自动档下忽略。
/// @param mode        档位。
+ (PojavMemoryPlan *)planWithAvailableMB:(NSInteger)availableMB
                              physicalMB:(NSInteger)physicalMB
                             requestedMB:(NSInteger)requestedMB
                                    mode:(A2LaunchMemoryMode)mode;

/// 便捷入口：直接用探测对象。
+ (PojavMemoryPlan *)planWithProbe:(nullable A2MemoryProbe *)probe
                       requestedMB:(NSInteger)requestedMB
                              mode:(A2LaunchMemoryMode)mode;

@end

NS_ASSUME_NONNULL_END
