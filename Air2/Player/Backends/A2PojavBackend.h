//
//  A2PojavBackend.h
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

#import <Foundation/Foundation.h>

#import "A2GameBackend.h"

NS_ASSUME_NONNULL_BEGIN

/// `A2PojavBackend` 的错误域。
FOUNDATION_EXPORT NSString *const A2PojavBackendErrorDomain;

/// `error.code` 取值。
typedef NS_ENUM(NSInteger, A2PojavBackendErrorCode) {
    /// 还没接线：隔离区里的 Pojav 启动器（`JavaLauncher` / `SurfaceViewController`）
    /// 尚未搬入并被本类调用。★这是当前唯一会出现的错误★。
    A2PojavBackendErrorNotWired = 1,
    /// request 的 backendID 不是 `pojav`（协调方装错了后端）。
    A2PojavBackendErrorWrongBackend = 2,
};

/// Pojav 后端的**门面**：`A2GameBackend` 协议的第二个真实实现。
///
/// ## 为什么先建门面、而不是等接线时一起写
///
/// 协议（`A2GameBackend`）现在只有一个 mock 实现。只有 mock 的协议等于没有协议：
/// 形状对不对、`capabilities` 能不能两次返回等价对象、`requestStop` 幂不幂等，
/// 全靠人读代码确认。加一个真实实现之后，这些都由编译器与单测钉住。
///
/// 更重要的是：**门面是「接线」这件事唯一被允许发生的地方**。Pojav 的
/// `JavaLauncher` / `SurfaceViewController` / `egl_bridge` 都在隔离区
/// （`Air2/Player/Backends/Pojav/`），隔离区不进主 target；把它们接进 App 的那一层
/// 必须是这个文件 —— 否则「隔离区」就只是目录约定，不是物理边界（O5）。
///
/// ## 当前状态：未接线（NOT WIRED），且**故意不假装能跑**
///
/// `-launchWithRequest:onEvent:` 现在返回 `NO` + `A2PojavBackendErrorNotWired`，
/// 一个字节的 native 都不碰。这不是占位符心态，而是三条硬事实：
///
/// 1. Pojav 的启动器还没搬进来（Phase 3.2 只搬了 11 个依赖闭包自洽的文件）；
/// 2. 它的 Java 侧（`air2-pojav-core.jar`）虽然能独立编译（`make verify-pojav`），
///    但**还没进 app bundle**（Phase 4 的打包步骤）；
/// 3. `A2JvmHostNative.forceEntry` 仍是 NULL —— Pojav 要求的 JLI 现在还兑现不了，
///    host 会明确失败（`A2JvmHostErrorEntryUnsupported`）。
///
/// 换句话说：**现在就让它"能启动"的唯一办法是绕过 host 自己 `pJLI_Launch`，
/// 而那正是 O1（JVM 唯一所有者）要禁止的事**。
///
/// ## 接线时要做什么（按顺序，别跳）
///
/// 1. 在 `-launchWithRequest:onEvent:` 里组装 Pojav 的环境（`PojavRuntimeProjection`
///    产出的字典 → `setenv`，或经 `A2BackendRequest.environment` 注入）；
/// 2. 用 `request` 经 `A2JvmHost` 启动（**不许**自己调 `pJLI_Launch`）：
///    `launchWithArgv:count:threadPolicy:entryPolicy:nativeInput:error:`，
///    `entryPolicy` 取 `request.entryPolicy`（pojav 恒为 JLI）；
/// 3. 结果经 `onEvent` 上报：`DidLaunch` / `DidFail`，失败时**不要**自行重启；
/// 4. surface 与输入在 Phase 5 / 6 由协调方注入，本类不持有它们的生命周期。
///
/// ## 刻意没有的东西
///
/// - 没有 `isWired` / `canLaunch` 之类的查询：那会变成「第二份能力真相」，
///   而能力真相只能有一份（`A2BackendCapabilities`）。接线状态由本类行为表达：
///   没接线 ⇒ 启动就明确失败。
/// - 没有单例：生命周期归协调方，后端自己不主张存在。
@interface A2PojavBackend : NSObject <A2GameBackend>

/// 门面自身的诊断行（`[POJAV-BACKEND] wired=NO ...`）。真机排障时用来区分
/// 「没点启动」与「点了但后端没接线」—— 这两种在日志里长得很像。
- (NSString *)statusLine;

@end

NS_ASSUME_NONNULL_END
