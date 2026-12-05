//
//  A2BackendCapabilities.h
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
//  ★ADR-026 决策 1★ 后端能力的**纯数据声明**。
//
//  ## 为什么能力表是代码常量，不是配置项
//
//  能力表描述的是「这份代码事实上一能做到什么」，不是「我们希望它做到什么」。
//  一旦配置化，就会出现「配置说支持 java-8，代码里根本没那条路径」——
//  这类不一致无法在编译期或启动期被发现，只会在用户点启动时变成一次黑屏。
//  所以：`.m` 里两个 `static` 常量对象，`+registry` 是唯一读取入口。
//
//  ## 为什么没有 rendererIDs
//
//  设计稿里原本有 `rendererIDs`（「与 A2RendererCatalog 同一套 ID」）。
//  Phase 1 实现时**移除**了它，理由是：Pojav 到底能吃哪些 dylib，要等 Phase 5
//  `A2PojavSurface` 真正落地才知道；现在写一份「猜出来的 ID 集合」，等于把一份
//  未验证的判据放进策略层，而策略层是唯一会被 40 例黄金测试锁住的地方 ——
//  锁住一份猜的东西比不锁更糟。渲染器维度改由 Phase 5 的 surface 能力声明引入。
//
//  ## 这些字段各自作用在哪
//
//  · `javaMajors`         —— 与矩阵给出的目标 Java 档求交。1.17 以下不会出现 `self`，
//                            不是 UI 隐藏，是这里根本不含 8。
//  · `supportsLegacyLWJGL2` —— 1.12.2 及以前的 LWJGL2 链路。自研侧没有这条路。
//  · `providesOwnSurface` —— 是否需要 coordinator 注入 surface（Pojav 自己建 surface，
//                            self 由宿主给 A2GameHostView）。
//  · `experimental`       —— UI 上标「实验」。它不参与选择，只影响展示与默认推荐。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 后端标识。★字符串，不是枚举★：新增后端不需要改任何 `switch`，
/// 只要在 `+registry` 里多一条。枚举会让「加后端」变成「改枚举 + 改所有分支」。
FOUNDATION_EXPORT NSString *const A2BackendIDSelf;
FOUNDATION_EXPORT NSString *const A2BackendIDPojav;

@interface A2BackendCapabilities : NSObject

/// `A2BackendIDSelf` / `A2BackendIDPojav`。
@property (nonatomic, copy, readonly) NSString *backendID;

/// 该后端能跑的 Java 大版本集合（`@(8)` / `@(17)` / `@(21)` / `@(25)`）。
@property (nonatomic, copy, readonly) NSSet<NSNumber *> *javaMajors;

/// 是否支持 LWJGL2 链路（1.12.2 及以前）。
@property (nonatomic, assign, readonly) BOOL supportsLegacyLWJGL2;

/// 是否自带 surface（YES ⇒ coordinator 不注入 surface，由后端自己接管 CAMetalLayer/CAEAGLLayer）。
@property (nonatomic, assign, readonly) BOOL providesOwnSurface;

/// UI 上是否标「实验」。**不参与选择**：允许 ≠ 推荐。
@property (nonatomic, assign, readonly) BOOL experimental;

- (instancetype)initWithBackendID:(NSString *)backendID
                       javaMajors:(NSSet<NSNumber *> *)javaMajors
            supportsLegacyLWJGL2:(BOOL)supportsLegacyLWJGL2
               providesOwnSurface:(BOOL)providesOwnSurface
                     experimental:(BOOL)experimental NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

/// ★唯一注册点★：policy 只认这张表里出现的后端。未注册的 ID 一律不可选，
/// 避免「拼错一个字符串就多出第三个后端」。
+ (NSDictionary<NSString *, A2BackendCapabilities *> *)registry;

/// 便利取用（等价于 `registry[A2BackendIDSelf]`）。
+ (A2BackendCapabilities *)selfCapabilities;
+ (A2BackendCapabilities *)pojavCapabilities;

@end

NS_ASSUME_NONNULL_END
