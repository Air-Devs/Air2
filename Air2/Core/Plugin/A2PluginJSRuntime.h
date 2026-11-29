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
//  ## 可中断执行（P3b）
//
//  每个 JS 入口都通过 JavaScriptCore 的 `JSContextGroupSetExecutionTimeLimit`
//  安装执行时限。超时由 JSCore 自己中断（不是「标记后等脚本自己结束」），
//  因此 `while(true){}` 不会永久占住该插件的串行队列。该符号属于 JSCore 的
//  非公开 C API，宿主用 dlsym 解析；解析不到时**拒绝执行插件 JS**（安全优先），
//  不会退回「只能标记、无法中断」的旧语义。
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

/// 当前 JavaScriptCore 是否提供可中断执行所需的 C API。
/// 为 NO 时 `loadWithError:` 会以 E_NOT_SUPPORTED 拒绝运行，不会退化成死循环可卡死队列。
FOUNDATION_EXPORT BOOL A2PluginJSExecutionInterruptAvailable(void);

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

/// P4：`air2.files.export` 的宿主出口。运行时只交出「已通过 token 校验的路径」；
/// 系统分享面板 / 文件名清洗 / 临时落点由宿主负责，插件**不能**指定落盘路径。
typedef void (^A2PluginJSExportSink)(NSString *filePath,
                                    NSString *suggestedName,
                                    NSString *mimeType);

/// P4：出站 HTTP 的唯一出口。运行时先做域名/方法/大小校验，再把请求交给它。
/// `allowedDomains` 是 manifest 声明的完整域名列表；宿主也必须用它校验重定向目标。
/// 宿主默认实现用 NSURLSession；单测注入假实现，不碰真实网络。
typedef void (^A2PluginJSNetworkRequester)(NSURLRequest *request,
                                           NSArray<NSString *> *allowedDomains,
                                           void (^completion)(NSData * _Nullable data,
                                                              NSURLResponse * _Nullable response,
                                                              NSError * _Nullable error));

/// P4：download.fetch 的宿主调度器。运行时校验 URL/权限/dest token，宿主负责真正下载。
/// 返回的 block 用于取消；返回 nil ⇒ 当前宿主不支持。
typedef void (^A2PluginJSDownloadProgress)(int64_t receivedBytes, int64_t totalBytes);
typedef void (^A2PluginJSDownloadCompletion)(BOOL success, NSError * _Nullable error);
typedef void (^A2PluginJSDownloadCancel)(void);
typedef A2PluginJSDownloadCancel _Nullable (^A2PluginJSDownloadScheduler)(
    NSURL *url,
    NSArray<NSString *> *allowedDomains,
    NSString *destinationPath,
    NSString * _Nullable expectedSHA256,
    unsigned long long maxBytes,
    A2PluginJSDownloadProgress progress,
    A2PluginJSDownloadCompletion completion);

/// 轻提示出口。在插件队列上同步调用；实现方需要自己切到主线程再碰 UIKit。
typedef void (^A2PluginJSToastSink)(NSString *message);

/// 已通过权限与格式校验、等待启动链消费的启动参数快照。
/// 在插件队列上同步调用；实现方不得反向调用该 runtime 的 JS 入口。
typedef void (^A2PluginJSLaunchStateSink)(NSDictionary<NSString *, id> *state);

/// `air2.settings.get(key)` 的只读数据源：宿主按 pluginId 隔离后返回该插件的
/// `settings.section` 开关值（当前是 NSNumber 布尔），没有则返回 nil。
typedef id _Nullable (^A2PluginJSSettingsValueProvider)(NSString *pluginId, NSString *key);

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

/// `air2.ui.toast` 的实际展示出口；未设置时只写诊断日志。
@property (nonatomic, copy, nullable) A2PluginJSToastSink toastSink;

/// `air2.launch.setProperty/addArg/addGameArg` 每成功写入一次后的通知。
/// 运行时只负责权限、大小、键名与禁止项校验；真正拼进启动命令由宿主启动链接线。
@property (nonatomic, copy, nullable) A2PluginJSLaunchStateSink launchStateSink;

/// 当前已通过校验、尚未被启动链消费的启动参数快照（只读副本）。
/// 结构固定为 `{ schemaVersion, pluginId, properties, jvmArgs, gameArgs, env }`。
@property (nonatomic, copy, readonly) NSDictionary<NSString *, id> *pendingLaunchState;

/// `air2.settings.get` 的只读出口；必须在 load 之前设置。未设置时返回 null。
@property (nonatomic, copy, nullable) A2PluginJSSettingsValueProvider settingsValueProvider;

/// P4：当前版本的「游戏目录」根（宿主注入；测试可设临时目录）。
/// nil ⇒ game token 构造返回 E_NOT_SUPPORTED，不会退回某个猜测路径。
@property (nonatomic, copy, nullable) NSString *gameDirectory;

/// P4：实例 id → 实例目录根。nil / 返回 nil ⇒ `air2.paths.instanceDir(id)` 报错。
@property (nonatomic, copy, nullable) NSString *(^instanceDirectoryResolver)(NSString *instanceId);

/// P4：`air2.files.export` 的宿主出口；nil 时 export 调用报 E_NOT_SUPPORTED。
@property (nonatomic, copy, nullable) A2PluginJSExportSink exportSink;

/// P4：`air2.net` 的宿主传输实现；nil 时网络调用报 E_NOT_SUPPORTED。
@property (nonatomic, copy, nullable) A2PluginJSNetworkRequester networkRequester;

/// P4：`air2.download.fetchToFile` 的宿主调度器；nil 时方法存在但调用报 E_NOT_SUPPORTED。
@property (nonatomic, copy, nullable) A2PluginJSDownloadScheduler downloadScheduler;

/// P4：`download.addSource` 已追加的候选源（只读快照；仅本插件实例）。
@property (nonatomic, copy, readonly) NSArray<NSDictionary<NSString *, id> *> *pendingDownloadSources;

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

/// P4：实例守卫。只能返回 allow/deny + message，不能改实例数据。
/// **必须在 runtime.queue 上调用**；未授权 `instance.guard` / 未定义回调 ⇒ allow。
- (BOOL)evaluateInstanceGuardEvent:(NSString *)event
                          instance:(NSDictionary<NSString *, id> *)instance
                           changes:(nullable NSDictionary<NSString *, id> *)changes
                             allow:(BOOL *)allow
                           message:(NSString *_Nullable *_Nullable)message
                             error:(NSError **)error;

/// 调 `onUnload` 并释放上下文。可以重复调用。
- (void)unload;

@end

NS_ASSUME_NONNULL_END
