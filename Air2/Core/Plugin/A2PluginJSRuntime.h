//
//  A2PluginJSRuntime.h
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
//  ★P3a：一个插件一个 JSCore 上下文（纯核心，不含磁盘/注册表知识）★
//
//  ## 边界
//
//  本类只负责「把一个已安装目录里的 entry.js 跑起来」与「按授权注入 air2.*」：
//    · 每个实例一条自己的串行队列；调用方必须在 `queue` 上调用 load/boot/invoke；
//    · 能力面在上下文创建时一次决定，之后不再变化（PLUGIN-API 3.3）；
//    · 未授权能力 **不注入**（不是调用时拒绝）；
//    · eval / Function / WebAssembly / fetch / require / DOM 在 entry 执行前删除。
//
//  安装器、注册表、权限库的接线在 `A2PluginJSRuntimeHost`；本类不 import 它们，
//  因此单测可以直接链接本文件（macOS）而不拖进整个安装链。
//
//  ## 线程
//
//  JSCore 的 JSContext/JSValue 都绑在创建它的线程上。`queue` 是该实例的**唯一**
//  执行入口：Phase B 的 onLoad/onBoot、后续 render/onAction 都投到这条队列。
//  宿主主线程永远不直接调用 JS。
//

#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>

#import "A2PluginManifest.h"

NS_ASSUME_NONNULL_BEGIN

/// 运行时错误域（与安装期 `A2PluginErrorDomain` 分开：一个是包不合格，
/// 一个是已装插件的执行失败）。
extern NSString *const A2PluginJSRuntimeErrorDomain;

typedef NS_ENUM(NSInteger, A2PluginJSRuntimeError) {
    /// 当前平台没有 JavaScriptCore（单测在 Linux 上走这条）。
    A2PluginJSRuntimeErrorUnavailable = 1,
    /// entry.js 不存在 / 读不出来 / 不是 UTF-8。
    A2PluginJSRuntimeErrorEntry,
    /// entry.js 语法错误或执行时抛出异常。
    A2PluginJSRuntimeErrorScript,
    /// 脚本没有调用 definePlugin，或调用了多次。
    A2PluginJSRuntimeErrorDefinition,
    /// 回调超过硬超时；本次结果作废。
    A2PluginJSRuntimeErrorTimeout,
    /// 回调返回值不是 JSON 值，或超过 1 MB。
    A2PluginJSRuntimeErrorResult,
    /// 运行时已卸载 / 已因连续异常停用。
    A2PluginJSRuntimeErrorUnavailableState,
};

/// 当前进程是否带 JavaScriptCore（iOS / macOS 为 YES；Linux 类型检查为 NO）。
FOUNDATION_EXPORT BOOL A2PluginJSCoreAvailable(void);

/// 回调的软预算 / 硬超时（毫秒），口径见 `PLUGIN-API.md` 6.2。
/// 未列出的回调按 `onLoad` 的 200 / 2000 处理。
FOUNDATION_EXPORT double A2PluginJSCallbackSoftBudgetMS(NSString *callback);
FOUNDATION_EXPORT double A2PluginJSCallbackHardTimeoutMS(NSString *callback);

/// 只读数据源：版本 / 实例元数据。由宿主装配处注入，运行时核心不碰 `A2VersionManager`。
/// 所有方法返回的字典必须只含 JSON 值（string / number / bool / null / array / object）。
@protocol A2PluginJSRuntimeDataProvider <NSObject>

/// 版本元数据数组。字段：`id` / `name` / `versionId` / `loader` / `lastPlayedAt` / `isCurrent`。
- (NSArray<NSDictionary<NSString *, id> *> *)a2_versionList;

/// 当前版本；没有则 nil。
- (nullable NSDictionary<NSString *, id> *)a2_currentVersion;

/// 实例元数据数组。字段：`id` / `name` / `versionId` / `loader` / `lastPlayedAt`。
- (NSArray<NSDictionary<NSString *, id> *> *)a2_instanceList;

/// 按 id 查一个实例；不存在返回 nil。
- (nullable NSDictionary<NSString *, id> *)a2_instanceWithId:(NSString *)instanceId;

@end

/// 日志出口。运行时已经带 `[PLUGIN:<id>]` 前缀并做过 token 脱敏；
/// 实现方只需要把它写进宿主日志。
typedef void (^A2PluginJSLogSink)(NSString *line);

/// 一个 JS 插件实例。
@interface A2PluginJSRuntime : NSObject

- (instancetype)initWithPluginId:(NSString *)pluginId
                   pluginVersion:(NSString *)pluginVersion
                   rootDirectory:(NSString *)rootDirectory
                        manifest:(A2PluginManifest *)manifest
              grantedPermissions:(NSSet<NSString *> *)grantedPermissions
                        hostInfo:(NSDictionary<NSString *, id> *)hostInfo
                    dataProvider:(nullable id<A2PluginJSRuntimeDataProvider>)dataProvider;

@property (nonatomic, copy, readonly) NSString *pluginId;
@property (nonatomic, copy, readonly) NSString *pluginVersion;

/// 该插件唯一的串行执行队列（JSCore 的线程边界）。
@property (nonatomic, strong, readonly) dispatch_queue_t queue;

@property (nonatomic, assign, readonly) BOOL isLoaded;
@property (nonatomic, assign, readonly) BOOL isBooted;
@property (nonatomic, assign, readonly) BOOL isUnloaded;
/// 连续异常 / 预算违规达到阈值后为 YES；之后不再执行任何回调。
@property (nonatomic, assign, readonly) BOOL isCrashDisabled;

/// 最近一次失败的回调名 / 稳定错误码 / 人话原因 / 耗时（毫秒）。
@property (nonatomic, copy, readonly, nullable) NSString *lastCallback;
@property (nonatomic, copy, readonly, nullable) NSString *lastErrorCode;
@property (nonatomic, copy, readonly, nullable) NSString *lastErrorMessage;
@property (nonatomic, assign, readonly) double lastDurationMilliseconds;

@property (nonatomic, assign, readonly) NSUInteger timeoutCount;
@property (nonatomic, assign, readonly) NSUInteger budgetViolationCount;
@property (nonatomic, assign, readonly) NSUInteger exceptionCount;
@property (nonatomic, assign, readonly) NSUInteger consecutiveFailureCount;

/// 日志出口（默认 `NSLog`）。必须在 load 之前设置。
@property (nonatomic, copy, nullable) A2PluginJSLogSink logSink;

/// 建 JSContext、注入 air2.*、执行 entry.js 并校验 definePlugin。
/// **只能在该实例的 queue 上调用**。失败时上下文被丢弃，不会留下半初始化实例。
- (BOOL)loadWithError:(NSError **)error;

/// 依次调用 `onLoad` 与 `onBoot`（同一条队列、同一上下文）。
/// `bootInfo` 至少含 `bootId`；`gameDirToken` / `versionId` 为只读值或 null。
/// 任一回调抛异常 → 返回 NO，但运行时仍可被宿主回收；不会拖垮进程。
- (BOOL)bootWithInfo:(NSDictionary<NSString *, id> *)bootInfo error:(NSError **)error;

/// P3b 页面入口的最小实现：调用 `render(pageId, state)`；没有 render 返回 nil + YES。
/// 页面模型本身不在 P3a 范围内，本方法只保证生命周期面完整。
- (nullable id)renderPage:(NSString *)pageId
                    state:(nullable id)state
                    error:(NSError **)error;

/// P3b 动作入口的最小实现：调用 `onAction(pageId, actionId, payload, state)`。
/// `result` 是返回值（通常是新 state / `{state, toast}`），没有回调时为 nil。
- (BOOL)performAction:(NSString *)pageId
               action:(NSString *)actionId
              payload:(nullable id)payload
                state:(nullable id)state
               result:(id _Nullable * _Nullable)result
                error:(NSError **)error;

/// 通用回调入口（onVersionList / onLaunch / onLaunchResult 等按名字调用）。
/// 未定义的回调视为成功、result=nil；已定义但抛异常返回 NO。
- (BOOL)invokeCallbackNamed:(NSString *)callback
                  arguments:(NSArray *)arguments
                     result:(id _Nullable * _Nullable)result
                      error:(NSError **)error;

/// 调 `onUnload` 并释放上下文。可以重复调用。
- (void)unload;

@end

NS_ASSUME_NONNULL_END
