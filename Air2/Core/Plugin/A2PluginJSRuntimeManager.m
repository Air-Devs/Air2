//
//  A2PluginJSRuntimeManager.m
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
//  见头文件。调度只有一件事：**不阻塞宿主**。
//  每个插件的载入/生命周期都投到它自己的串行队列；任何一个插件抛异常、
//  死循环或卡在初始化，都只影响它自己那条队列，主线程照常跑。
//

#import "A2PluginJSRuntimeManager.h"

@interface A2PluginJSRuntimeDescriptor ()
@property (nonatomic, copy, readwrite) NSString *pluginId;
@property (nonatomic, copy, readwrite) NSString *pluginVersion;
@property (nonatomic, copy, readwrite) NSString *rootDirectory;
@property (nonatomic, strong, readwrite) A2PluginManifest *manifest;
@property (nonatomic, copy, readwrite) NSSet<NSString *> *grantedPermissions;
@end

@implementation A2PluginJSRuntimeDescriptor

- (instancetype)initWithPluginId:(NSString *)pluginId
                   pluginVersion:(NSString *)pluginVersion
                   rootDirectory:(NSString *)rootDirectory
                        manifest:(A2PluginManifest *)manifest
              grantedPermissions:(NSSet<NSString *> *)grantedPermissions {
    self = [super init];
    if (self) {
        _pluginId = [pluginId copy] ?: @"";
        _pluginVersion = [pluginVersion copy] ?: @"";
        _rootDirectory = [rootDirectory copy] ?: @"";
        _manifest = manifest;
        _grantedPermissions = [grantedPermissions copy] ?: [NSSet set];
    }
    return self;
}

@end

@interface A2PluginJSRuntimeManager ()
@property (nonatomic, strong) id<A2PluginJSRuntimePluginSource> source;
@property (nonatomic, copy) NSDictionary<NSString *, id> *hostInfo;
@property (nonatomic, strong, nullable) id<A2PluginJSRuntimeDataProvider> dataProvider;
@property (nonatomic, copy, nullable) A2PluginJSLogSink logSink;
@property (nonatomic, assign, readwrite) BOOL started;
@property (nonatomic, strong) NSMutableDictionary<NSString *, A2PluginJSRuntime *> *runtimeMap;

- (void)logLine:(NSString *)line;
@end

@implementation A2PluginJSRuntimeManager

- (instancetype)initWithSource:(id<A2PluginJSRuntimePluginSource>)source
                      hostInfo:(NSDictionary<NSString *, id> *)hostInfo
                  dataProvider:(id<A2PluginJSRuntimeDataProvider>)dataProvider
                       logSink:(A2PluginJSLogSink)logSink {
    self = [super init];
    if (self) {
        _source = source;
        _hostInfo = [hostInfo copy] ?: @{};
        _dataProvider = dataProvider;
        _logSink = [logSink copy];
        _runtimeMap = [NSMutableDictionary dictionary];
        _started = NO;
    }
    return self;
}

- (void)logLine:(NSString *)line {
    A2PluginJSLogSink sink = self.logSink;
    if (sink != nil) {
        sink(line ?: @"");
        return;
    }
    NSLog(@"[A2-PLUGIN-JS] %@", line ?: @"");
}

- (void)startAfterFirstFrame {
    @synchronized(self) {
        if (self.started) return;
        self.started = YES;
    }

    NSArray<A2PluginJSRuntimeDescriptor *> *descriptors = @[];
    @try {
        descriptors = [self.source descriptorsForEnabledJSPlugins] ?: @[];
    } @catch (NSException *exception) {
        [self logLine:[NSString stringWithFormat:
                       @"Phase B 读取启用集失败（已隔离）：%@",
                       exception.reason ?: exception.name]];
        return;
    }

    if (descriptors.count == 0) {
        [self logLine:@"Phase B：没有已启用的 JS 插件"];
        return;
    }

    [self logLine:[NSString stringWithFormat:@"Phase B：准备启动 %lu 个 JS 插件",
                   (unsigned long)descriptors.count]];

    NSDictionary *currentVersion = [self.dataProvider a2_currentVersion];
    id versionId = currentVersion[@"id"] ?: NSNull.null;

    for (A2PluginJSRuntimeDescriptor *descriptor in descriptors) {
        if (descriptor.pluginId.length == 0 || descriptor.rootDirectory.length == 0 ||
            descriptor.manifest == nil) {
            [self logLine:@"Phase B 跳过一条不完整的描述符"];
            continue;
        }

        A2PluginJSRuntime *runtime =
            [[A2PluginJSRuntime alloc] initWithPluginId:descriptor.pluginId
                                          pluginVersion:descriptor.pluginVersion
                                          rootDirectory:descriptor.rootDirectory
                                               manifest:descriptor.manifest
                                     grantedPermissions:descriptor.grantedPermissions
                                               hostInfo:self.hostInfo
                                           dataProvider:self.dataProvider];
        runtime.logSink = self.logSink;
        runtime.toastSink = self.toastSink;
        runtime.launchStateSink = self.launchStateSink;
        runtime.settingsValueProvider = self.settingsValueProvider;
        runtime.gameDirectory = self.gameDirectory;
        runtime.instanceDirectoryResolver = self.instanceDirectoryResolver;
        runtime.exportSink = self.exportSink;
        runtime.networkRequester = self.networkRequester;
        runtime.downloadScheduler = self.downloadScheduler;
        @synchronized(self) {
            self.runtimeMap[descriptor.pluginId] = runtime;
        }

        NSDictionary *bootInfo = @{
            @"bootId": NSUUID.UUID.UUIDString ?: @"",
            @"gameDirToken": NSNull.null,
            @"versionId": versionId,
        };

        dispatch_async(runtime.queue, ^{
            @try {
                NSError *loadError = nil;
                if (![runtime loadWithError:&loadError]) {
                    [self logLine:[NSString stringWithFormat:
                                   @"启动失败 %@（%@）：%@",
                                   descriptor.pluginId,
                                   loadError.userInfo[A2PluginErrorCodeKey] ?: @"E_UNKNOWN",
                                   loadError.localizedDescription ?: @"未知原因"]];
                    return;
                }

                NSError *bootError = nil;
                if (![runtime bootWithInfo:bootInfo error:&bootError]) {
                    [self logLine:[NSString stringWithFormat:
                                   @"onLoad/onBoot 失败 %@（%@）：%@",
                                   descriptor.pluginId,
                                   bootError.userInfo[A2PluginErrorCodeKey] ?: @"E_UNKNOWN",
                                   bootError.localizedDescription ?: @"未知原因"]];
                    return;
                }

                if (runtime.isCrashDisabled) {
                    [self logLine:[NSString stringWithFormat:
                                   @"插件 %@ 已因连续异常停用（实例保留用于诊断）",
                                   descriptor.pluginId]];
                }
            } @catch (NSException *exception) {
                // 最后一道隔离：运行时内部已经 @try，这里只防「未来新增代码忘了包」。
                [self logLine:[NSString stringWithFormat:
                               @"插件 %@ 载入时宿主捕获到异常（已隔离）：%@",
                               descriptor.pluginId,
                               exception.reason ?: exception.name]];
            }
        });
    }
}

- (void)stopAll {
    NSArray<A2PluginJSRuntime *> *runtimes = [self runtimes];
    for (A2PluginJSRuntime *runtime in runtimes) {
        dispatch_async(runtime.queue, ^{
            @try {
                [runtime unload];
            } @catch (NSException *exception) {
                [self logLine:[NSString stringWithFormat:
                               @"卸载 %@ 时捕获异常（已隔离）：%@",
                               runtime.pluginId, exception.reason ?: exception.name]];
            }
        });
    }
    [self logLine:[NSString stringWithFormat:@"已投递卸载 %lu 个 JS 插件",
                   (unsigned long)runtimes.count]];
}

- (NSArray<A2PluginJSRuntime *> *)runtimes {
    NSArray<A2PluginJSRuntime *> *snapshot = nil;
    @synchronized(self) {
        snapshot = [self.runtimeMap.allValues
                    sortedArrayUsingComparator:^NSComparisonResult(A2PluginJSRuntime *a,
                                                                   A2PluginJSRuntime *b) {
            return [a.pluginId compare:b.pluginId];
        }];
    }
    return snapshot ?: @[];
}

- (nullable A2PluginJSRuntime *)runtimeForPluginId:(NSString *)pluginId {
    if (pluginId.length == 0) return nil;
    @synchronized(self) {
        return self.runtimeMap[pluginId];
    }
}

+ (NSDictionary<NSString *, id> *)instanceGuardInfoWithId:(NSString *)instanceId
                                                     name:(NSString *)name
                                                versionId:(NSString *)versionId
                                                   loader:(NSString *)loader
                                                isCurrent:(BOOL)isCurrent {
    return @{
        @"id": instanceId ?: @"",
        @"name": name ?: @"",
        @"versionId": versionId ?: @"",
        @"loader": loader ?: @"",
        @"isCurrent": @(isCurrent),
    };
}

- (BOOL)evaluateInstanceGuardEvent:(NSString *)event
                          instance:(NSDictionary<NSString *, id> *)instance
                           changes:(NSDictionary<NSString *, id> *)changes
                             allow:(BOOL *)allow
                           message:(NSString * _Nullable * _Nullable)message {
    if (allow) *allow = YES;
    if (message) *message = nil;
    for (A2PluginJSRuntime *runtime in [self runtimes]) {
        if (!runtime.isBooted) continue;
        __block BOOL childAllow = YES;
        __block NSString *childMessage = nil;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        dispatch_async(runtime.queue, ^{
            @try {
                [runtime evaluateInstanceGuardEvent:event
                                           instance:instance
                                            changes:changes
                                              allow:&childAllow
                                            message:&childMessage
                                              error:NULL];
            } @catch (NSException *exception) {
                childAllow = YES;
                [self logLine:[NSString stringWithFormat:
                               @"instance.guard %@ 插件 %@ 异常（按允许）：%@",
                               event, runtime.pluginId,
                               exception.reason ?: exception.name]];
            } @finally {
                dispatch_semaphore_signal(done);
            }
        });
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:62.0];
        BOOL finished = NO;
        while (deadline.timeIntervalSinceNow > 0) {
            if (dispatch_semaphore_wait(done, DISPATCH_TIME_NOW) == 0) {
                finished = YES;
                break;
            }
            [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode
                                   beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        }
        if (!finished) {
            [self logLine:[NSString stringWithFormat:
                           @"instance.guard %@ 插件 %@ 超过 62s 未返回 ⇒ 按允许",
                           event, runtime.pluginId]];
            continue;
        }
        if (!childAllow) {
            if (allow) *allow = NO;
            if (message) *message = childMessage ?: @"实例守卫拒绝了本次操作";
            return NO;
        }
        if (childMessage.length > 0 && message && *message == nil) *message = childMessage;
    }
    return YES;
}

@end
