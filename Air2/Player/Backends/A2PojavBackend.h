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
    /// 已接线，但**开关没打开**（默认状态）。关着的时候一个字节的 native 都不碰。
    ///
    /// ★为什么默认关★：这条路上的代码（argv 组装、环境注入、JLI 启动）都是新写的，
    /// 还没有一次真机启动验证过。默认关 = 生产行为与接线前**逐字相同**；
    /// 打开是一个显式动作（`+setEnablementProvider:`），由 App 层读设置项实现。
    A2PojavBackendErrorDisabled = 1,
    /// request 的 backendID 不是 `pojav`（协调方装错了后端）。
    A2PojavBackendErrorWrongBackend = 2,
    /// request 组不出可用命令行（字段缺失 / 选项冲突）。原因在 `userInfo` 里。
    /// 这这一类**必须**在上真机之前拒掉，见 `A2PojavArgvBuilder` 的八条判据。
    A2PojavBackendErrorInvalidRequest = 3,
    /// 本进程已经建过 VM。★这不是失败★ —— UI 应引导重启 App，而不是显示错误。
    A2PojavBackendErrorAlreadyCreated = 4,
    /// host / native 启动失败（`rc != 0`）。VM 可能已创建，调用方应走 relaunch。
    A2PojavBackendErrorLaunchFailed = 5,
};

/// Pojav 后端的**门面**：`A2GameBackend` 协议的第二个真实实现。
///
/// ## 它负责什么（三件事，一个都不多）
///
/// 1. **argv**：`request` → java 命令行（`A2PojavArgvBuilder`，纯函数，39 条断言）；
/// 2. **环境**：`request.environment` → `setenv`（Pojav 的 Java 侧读 `POJAV_HOME`）；
/// 3. **交给唯一的 JVM 入口**：`A2JvmHost`（★不许自己调 `pJLI_Launch`★，O1）。
///
/// ## 关于 `setenv` 的进程级副作用（★必须理解，别"顺手优化"掉★）
///
/// Pojav 的 Java 侧靠 `System.getenv("POJAV_HOME")` 之类定位游戏目录，而 JVM 继承
/// 进程环境 ⇒ 这些键**必须在建 VM 之前**写进进程环境。这看起来与"不存全局状态"
/// 相冲突，其实不然：O1 已经保证**一个进程只建一次 VM**，所以这次写入不会影响
/// 「下一次启动」—— 不会有下一次。门面仍然把每一处改动（旧值 → 新值）打进
/// `statusLine`/日志，因为"环境不对"这种问题在真机上只能靠这条线索。
///
/// ## 开关（为什么默认关）
///
/// `+setEnablementProvider:` 没设，或它返回 `NO` 时，本类**只**返回
/// `A2PojavBackendErrorDisabled`：一个字节的 native 都不碰，行为与接线前逐字相同。
/// 打开它需要 App 层显式注入一个 provider（通常是读设置项 `backend.pojav.enabled`）。
///
/// ★为什么不直接读设置项★：那样门面就依赖了设置系统，且测试里没法把"开/关"两态
/// 都跑一遍。provider 是注入点，语义与 `A2JvmHost setNativeOps:` 同款 —— 装配在
/// 外层，判断在内层。
///
/// ## 刻意没有的东西
///
/// - 没有 `isWired` / `canLaunch`：那会变成「第二份能力真相」，能力真相只能有一份
///   （`A2BackendCapabilities`）。接线状态由**行为**表达（`Disabled` vs `DidLaunch`）。
/// - 没有单例：生命周期归协调方。
/// - 不做预检（版本是否装了、JRE 在不在）：那是 coordinator 的事，后端只执行。
@interface A2PojavBackend : NSObject <A2GameBackend>

/// 注入"是否允许真启动"的判据。`nil`（默认）= 不允许。
///
/// provider 在每次 `-launchWithRequest:onEvent:` 时**现取**，不是缓存 ——
/// 这样设置里改完立刻生效，且测试能在一个进程里跑"关→开→关"三态。
+ (void)setEnablementProvider:(BOOL (^_Nullable)(void))provider;

/// 门面自身的诊断行（`[POJAV-BACKEND] wired=YES armed=0 ...`）。真机排障时用来区分
/// 「没点启动」「点了但开关没开」「开了但启动失败」—— 这三种在日志里长得很像。
- (NSString *)statusLine;

@end

NS_ASSUME_NONNULL_END
