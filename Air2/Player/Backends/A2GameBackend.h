//
//  A2GameBackend.h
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

#import "A2BackendCapabilities.h"
#import "A2BackendRequest.h"

NS_ASSUME_NONNULL_BEGIN

/// 后端向上报告的事件。只有三个 —— 多一个都意味着 coordinator 要在后端之间比较状态，
/// 而那正是"两套生命周期"的起点。
typedef NS_ENUM(NSInteger, A2BackendEvent) {
    /// JVM 已建、主类 main 已派发。★不代表首帧★（首帧由 Phase 5 的 surface 判据管）。
    A2BackendEventDidLaunch = 1,
    /// 游戏退出（正常或异常），进程仍活着。
    A2BackendEventDidExit = 2,
    /// 启动失败：未建 VM，或建了即崩。此时 JVM 状态不可信，调用方应走
    /// `A2LauncherRelaunch` 而不是再试一次。
    A2BackendEventDidFail = 3,
};

/// 一个"游戏后端"的全部对外契约。★三个成员，一个都不多★。
///
/// 为什么这么窄：后端最容易变成"什么都管"的地方 —— 它天然知道 JVM、知道 surface、
/// 知道输入、知道账号。一旦它开始自己去找 UI、自己去预检、自己去拼 argv，
/// 双后端就退化成"两套启动器共用一些文件"。所以协议只留三件：
///   静态能力声明 / 执行一次启动 / 请求停止。
///
/// ★刻意没有的东西★（每次想加之前先读这一段）
///
/// - 没有 `prepareWithContext:`。预检属于 coordinator：它要看版本、看 JRE 是否装了、
///   看用户覆盖，这些都不该由后端判断 —— 后端一旦能"预检失败"，就有了第二条
///   拒绝启动的路径，而两条路径给出的 reason 一定不一致。
/// - 没有 `surfaceView` / `inputSink` 属性。surface 与 sink 由 coordinator 在
///   建会话时**显式注入**（Phase 5 / Phase 6 的 facade 负责）。后端自己去找 UI，
///   等于让隔离区反向依赖 UI 生命周期 —— 这正是 O5 要挡的东西。
/// - 没有 `isRunning` / `state`。会话状态只归 `A2BackendSession`（Phase 1 已落地，
///   7 条合法迁移 + 非法即 NO）。后端再存一份 = 第二份真相。
/// - 没有 `- (void)handleURL:` 之类的旁路。要加先证明 coordinator 拿不到那个信息。
///
/// 实现约束（写在这里，因为协议本身表达不了）：
///   · `capabilities` 必须是**纯数据**：禁止 IO、禁止读设置、禁止看设备。
///     它描述的是代码事实，不是运行环境。可配置的能力表会让"代码不支持但配置说支持"
///     变成可能，而那种错误只在真机上以黑屏形式出现。
///   · `launchWithRequest:` 的 onEvent 回调**可能在任意线程**。后端不要自己
///     dispatch 到主线程（它不知道 coordinator 在哪个队列上），切线程是后者的事。
///   · `requestStop` **不销毁 JVM**。JVM 归宿主（`A2JvmHost`，O1），后端只卸载
///     surface、释放输入、断渲染桥。
@protocol A2GameBackend <NSObject>

/// 静态能力声明。两次调用必须返回等价对象（实现里通常是 `static` 常量）。
- (A2BackendCapabilities *)capabilities;

/// 执行一次启动。★唯一职责 = 把 request 变成 JVM★ —— 不判断、不预检、不拼 argv。
///
/// @param request 不可变、已解析（见 `A2BackendRequest`）。后端不得修改，也改不了
///                （全部 readonly + 工厂构造）。
/// @param onEvent 事件回调。可空。**可在任意线程触发**。
/// @return NO = 同步就失败了（连尝试都没发生）。YES 只表示"已开始"，
///         真正的结果经 onEvent 给。
- (BOOL)launchWithRequest:(A2BackendRequest *)request
                  onEvent:(nullable void (^)(A2BackendEvent event, NSError *_Nullable error))onEvent;

/// 请求停止：卸载 surface / 释放输入 / 断渲染桥。★不销毁 JVM★。
/// 幂等：没在跑时调用不得崩、不得报错。
- (void)requestStop;

@end

NS_ASSUME_NONNULL_END
