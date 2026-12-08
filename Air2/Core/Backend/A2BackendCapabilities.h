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
//  · `javaMajors`         —— 与矩阵给出的目标 Java 档求交。self 现含 8（1.12.2 及更早），
//                            但仍不含其他老档；1.13~1.16.5 的缺口由矩阵（只给 pojav）表达。
//  · `supportsLegacyLWJGL2` —— 1.12.2 及以前的 legacy LWJGL2 API。self 走 LWJGL3+lwjglx
//                            兼容层，pojav 走真 lwjgl-2 fat jar，两者均为 YES。
//  · `providesOwnSurface` —— 是否需要 coordinator 注入 surface（Pojav 自己建 surface，
//                            self 由宿主给 A2GameHostView）。
//  · `entryPolicy`        —— JLI / JNI。Pojav = JLI（上游 `pJLI_Launch`），self = Auto
//                            （交给 native 按 JRE 版本分流）。两者在 java-21 上答案不同，
//                            所以必须显式，不能靠默认值。
//  · `experimental`       —— UI 上标「实验」。它不参与选择，只影响展示与默认推荐。
//

#import <Foundation/Foundation.h>
// `A2JvmThreadPolicy` 定义在 request 侧（它最终要写进 request）。能力表引用它，
// 而不是反过来 —— 依赖方向是「能力描述后端，后端产出 request」。
#import "A2BackendRequest.h"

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

/// 该后端要求的 JVM 线程策略。★后端的固有属性，不是运行期决定★（ADR-026 §5.2）。
///
/// 为什么放在能力表而不是留给调用方判断：
///   Pojav 的 `JLI_Launch` 带 `-XstartOnFirstThread`，必须在 thread 0 上跑；
///   自研链由 `a2_vmloader` 自建 8MB 大栈线程（`Dedicated`）。这不是「这次启动
///   想怎么跑」，而是「这条链本身只能这么跑」。放错位置的话，接线时每个调用点
///   都要重新判断一次，而判断错的后果是 SIGABRT + 一堆 Cocoa UI 调用栈 ——
///   属于「最难从崩溃日志反推到策略」的一类。
@property (nonatomic, assign, readonly) A2JvmThreadPolicy threadPolicy;

/// 该后端要求的 **JVM 入口**策略。★同样是固有属性，不是运行期决定★。
///
/// 为什么它不能靠 native 的默认值：`a2_launch.m` 现在按 Java 版本分流
/// （java-8→JLI、现代→JNI），而 Pojav 上游一直用 `JLI_Launch`（java-21 也是）。
/// 两者在 java-21 上**给出不同答案**，且退化过程完全静默。声明在这里之后，
/// policy 会把它带进 decision、再进 request，由 `A2JvmHost` 负责兑现或明确失败。
@property (nonatomic, assign, readonly) A2JvmEntryPolicy entryPolicy;

- (instancetype)initWithBackendID:(NSString *)backendID
                       javaMajors:(NSSet<NSNumber *> *)javaMajors
            supportsLegacyLWJGL2:(BOOL)supportsLegacyLWJGL2
               providesOwnSurface:(BOOL)providesOwnSurface
                     experimental:(BOOL)experimental
                     threadPolicy:(A2JvmThreadPolicy)threadPolicy
                      entryPolicy:(A2JvmEntryPolicy)entryPolicy NS_DESIGNATED_INITIALIZER;

/// 旧形态（`entryPolicy` 取 `Auto`）。保留以兼容既有调用点；
/// **新增后端不要用它** —— 那会把入口策略静默设成 Auto。
- (instancetype)initWithBackendID:(NSString *)backendID
                       javaMajors:(NSSet<NSNumber *> *)javaMajors
            supportsLegacyLWJGL2:(BOOL)supportsLegacyLWJGL2
               providesOwnSurface:(BOOL)providesOwnSurface
                     experimental:(BOOL)experimental
                     threadPolicy:(A2JvmThreadPolicy)threadPolicy;

- (instancetype)init NS_UNAVAILABLE;

/// ★唯一注册点★：policy 只认这张表里出现的后端。未注册的 ID 一律不可选，
/// 避免「拼错一个字符串就多出第三个后端」。
+ (NSDictionary<NSString *, A2BackendCapabilities *> *)registry;

/// 便利取用（等价于 `registry[A2BackendIDSelf]`）。
+ (A2BackendCapabilities *)selfCapabilities;
+ (A2BackendCapabilities *)pojavCapabilities;

@end

NS_ASSUME_NONNULL_END
