//
//  A2PluginJSRuntimeHost.m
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
//  见头文件。所有路径/注册表知识都复用安装器与注册表的既有入口，
//  这里不拼 `<id>/<version>`，也不另读一份 registry.json。
//

#import "A2PluginJSRuntimeHost.h"

#import <UIKit/UIKit.h>

#import "A2Log.h"
#import "A2DownloadEngine.h"
#import "A2PluginContributionHost.h"
#import "A2PluginInstaller.h"
#import "A2PluginLaunchMerge.h"
#import "A2PluginLaunchStateStore.h"
#import "A2PluginRegistry.h"
#import "A2PluginSettingsStore.h"
#import "A2Toast.h"
#import "A2VersionIsolation.h"
#import "A2VersionManager.h"

/// 插件 toast 只允许投到当前最上层控制器；没有可见界面时直接丢弃（不补弹窗、不抢焦点）。
static UIViewController *A2PluginJSTopViewController(void) {
    UIWindow *keyWindow = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        if (scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow) { keyWindow = window; break; }
        }
        if (keyWindow != nil) break;
    }
    UIViewController *controller = keyWindow.rootViewController;
    while (controller.presentedViewController != nil) {
        controller = controller.presentedViewController;
    }
    return controller;
}

/// P4：实例守卫拒绝提示同一时间只允许一个。插件 guard 可能同步等待数秒，
/// 期间用户连点会让多个拒绝回调排队；这里在主线程去重，避免连续 present 闪退。
static UIAlertController *gA2InstanceGuardAlert = nil;

/// P4：`files.export` 的 UI 出口。插件只能交 token；这里把 token 解析后的文件
/// 复制到宿主临时目录（用 suggestedName 命名），再交给系统分享面板。
/// 插件无法指定任何落盘路径。
/// P4：网络重定向守卫。只允许跳到 manifest 声明的域名，最多 5 跳，禁止 https→http。
@interface A2PluginJSNetworkRedirectGuard : NSObject <NSURLSessionTaskDelegate>
@property (nonatomic, copy) NSArray<NSString *> *allowedDomains;
@property (nonatomic, assign) NSUInteger redirectCount;
@end

@implementation A2PluginJSNetworkRedirectGuard

- (void)URLSession:(NSURLSession *)session
                      task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response
                    newRequest:(NSURLRequest *)request
             completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    (void)session;
    (void)response;
    self.redirectCount++;
    NSString *host = request.URL.host.lowercaseString;
    BOOL allowed = host.length > 0 && [self.allowedDomains containsObject:host];
    BOOL downgrade = [task.originalRequest.URL.scheme.lowercaseString isEqualToString:@"https"] &&
                     [request.URL.scheme.lowercaseString isEqualToString:@"http"];
    if (!allowed || downgrade || self.redirectCount > 5) {
        completionHandler(nil);   // 返回原 3xx，不再跟随
        return;
    }
    completionHandler(request);
}

@end

static void A2PluginJSPresentExport(NSString *filePath, NSString *suggestedName, NSString *mime) {    if (filePath.length == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *top = A2PluginJSTopViewController();
        if (top == nil) return;
        NSString *name = suggestedName.lastPathComponent;
        if (name.length == 0) name = filePath.lastPathComponent ?: @"export.bin";
        NSString *directory = [NSTemporaryDirectory() stringByAppendingPathComponent:
                               [NSString stringWithFormat:@"Air2PluginExportShare/%@",
                                NSUUID.UUID.UUIDString]];
        [[NSFileManager defaultManager] createDirectoryAtPath:directory
                                  withIntermediateDirectories:YES attributes:nil error:NULL];
        NSString *destination = [directory stringByAppendingPathComponent:name];
        NSError *copyError = nil;
        if (![[NSFileManager defaultManager] copyItemAtPath:filePath
                                                     toPath:destination
                                                      error:&copyError]) {
            [A2Log log:@"[A2-PLUGIN-EXPORT] 复制导出文件失败：%@",
             copyError.localizedDescription ?: @"未知原因"];
            return;
        }
        [A2Log log:@"[A2-PLUGIN-EXPORT] 分享面板：%@（mime=%@）", name, mime ?: @"-"];
        UIActivityViewController *activity =
            [[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:destination]]
                                              applicationActivities:nil];
        activity.popoverPresentationController.sourceView = top.view;
        activity.popoverPresentationController.sourceRect = CGRectMake(
            CGRectGetMidX(top.view.bounds), CGRectGetMidY(top.view.bounds), 1, 1);
        [top presentViewController:activity animated:YES completion:nil];
    });
}

#pragma mark - 只读元数据

@interface A2PluginJSLauncherDataProvider : NSObject <A2PluginJSRuntimeDataProvider>
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, id> *> *versionsSnapshot;
@property (nonatomic, copy, nullable) NSDictionary<NSString *, id> *currentSnapshot;
- (void)captureSnapshot;
- (NSString *)iso8601StringFromDate:(NSDate *)date;
- (NSDictionary<NSString *, id> *)metadataForVersion:(A2Version *)version
                                            current:(nullable A2Version *)current;
@end

@implementation A2PluginJSLauncherDataProvider

- (instancetype)init {
    self = [super init];
    if (self) {
        [self captureSnapshot];
    }
    return self;
}

/// 首帧后在主线程抓一次只读快照。原因有两个：
///  1. `A2VersionManager` 首次初始化会扫磁盘并发版本变更通知，不该在插件队列上做；
///  2. JS 插件只读元数据，快照足够；用户改版本后下次启动自然刷新。
- (void)captureSnapshot {
    A2VersionManager *manager = A2VersionManager.shared;
    NSArray<A2Version *> *versions = manager.versions ?: @[];
    A2Version *current = manager.currentVersion;
    NSMutableArray<NSDictionary<NSString *, id> *> *snapshot =
        [NSMutableArray arrayWithCapacity:versions.count];
    for (A2Version *version in versions) {
        NSDictionary *meta = [self metadataForVersion:version current:current];
        if (meta) [snapshot addObject:meta];
    }
    self.versionsSnapshot = snapshot;
    self.currentSnapshot = current ? [self metadataForVersion:current current:current] : nil;
}

- (NSString *)iso8601StringFromDate:(NSDate *)date {
    if (![date isKindOfClass:NSDate.class]) return nil;
    static NSISO8601DateFormatter *formatter = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [[NSISO8601DateFormatter alloc] init];
        formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    });
    return [formatter stringFromDate:date];
}

- (NSDictionary<NSString *, id> *)metadataForVersion:(A2Version *)version
                                            current:(nullable A2Version *)current {
    if (![version isKindOfClass:A2Version.class]) return nil;
    A2VersionInfo *info = version.versionInfo;
    NSString *versionId = info.minecraftVersion ?: version.name;
    NSString *loader = info.loaderDisplayString ?: version.loaderInfo ?: @"";
    id lastPlayed = [self iso8601StringFromDate:version.lastPlayed] ?: NSNull.null;
    return @{
        @"id": version.name ?: @"",
        @"name": version.name ?: @"",
        @"versionId": versionId ?: @"",
        @"loader": loader ?: @"",
        @"lastPlayedAt": lastPlayed,
        @"isCurrent": @(current != nil && [version.name isEqualToString:current.name]),
    };
}

- (NSArray<NSDictionary<NSString *, id> *> *)a2_versionList {
    return self.versionsSnapshot ?: @[];
}

- (nullable NSDictionary<NSString *, id> *)a2_currentVersion {
    return self.currentSnapshot;
}

- (NSArray<NSDictionary<NSString *, id> *> *)a2_instanceList {
    // 当前启动器的「实例」就是版本目录（PLUGIN-API 4.9 的字段口径）。
    return self.versionsSnapshot ?: @[];
}

- (nullable NSDictionary<NSString *, id> *)a2_instanceWithId:(NSString *)instanceId {
    if (instanceId.length == 0) return nil;
    for (NSDictionary<NSString *, id> *item in self.a2_versionList) {
        if ([item[@"id"] isEqualToString:instanceId]) return item;
    }
    return nil;
}

@end

#pragma mark - 启用集

@interface A2PluginJSInstalledPluginSource : NSObject <A2PluginJSRuntimePluginSource>
@property (nonatomic, strong) A2PluginRegistry *registry;
@property (nonatomic, strong) A2PluginInstaller *installer;
@end

@implementation A2PluginJSInstalledPluginSource

- (NSArray<A2PluginJSRuntimeDescriptor *> *)descriptorsForEnabledJSPlugins {
    NSError *loadError = nil;
    if (![self.registry loadWithError:&loadError]) {
        [A2Log log:@"[A2-PLUGIN-JS] Phase B 跳过：registry 读不出来（%@）",
         loadError.localizedDescription ?: @"未知原因"];
        return @[];
    }

    NSMutableArray<A2PluginJSRuntimeDescriptor *> *result = [NSMutableArray array];
    for (A2PluginRegistryEntry *entry in [self.registry allEntries]) {
        if (!entry.isEnabled) continue;

        NSError *manifestError = nil;
        A2PluginManifest *manifest =
            [self.installer installedManifestForPluginId:entry.pluginId error:&manifestError];
        if (manifest == nil || manifest.type != A2PluginTypeJS) {
            if (manifest == nil) {
                [A2Log log:@"[A2-PLUGIN-JS] 跳过 %@：manifest 读不出来（%@）",
                 entry.pluginId,
                 manifestError.localizedDescription ?: @"未知原因"];
            }
            continue;
        }

        NSError *directoryError = nil;
        NSString *root = [self.installer installedDirectoryForPluginId:entry.pluginId
                                                                 error:&directoryError];
        if (root.length == 0) {
            [A2Log log:@"[A2-PLUGIN-JS] 跳过 %@：安装目录不存在（%@）",
             entry.pluginId,
             directoryError.localizedDescription ?: @"未知原因"];
            continue;
        }

        // 授权只读 registry 里的实际记录：低/中 permissionsGranted + criticalGrants。
        // 再与 manifest 申请集求交，保证「注册表里多出来的历史项」不会变成能力。
        NSMutableSet<NSString *> *granted = [NSMutableSet setWithArray:entry.permissionsGranted ?: @[]];
        for (A2PluginCriticalGrant *grant in entry.criticalGrants) {
            if (grant.permissionId.length > 0) [granted addObject:grant.permissionId];
        }
        [granted intersectSet:[NSSet setWithArray:manifest.permissions ?: @[]]];

        A2PluginJSRuntimeDescriptor *descriptor =
            [[A2PluginJSRuntimeDescriptor alloc] initWithPluginId:manifest.pluginId
                                                   pluginVersion:manifest.version
                                                   rootDirectory:root
                                                        manifest:manifest
                                              grantedPermissions:granted];
        [result addObject:descriptor];
    }
    return result;
}

@end

#pragma mark - 宿主装配

@interface A2PluginJSRuntimeHost ()
+ (NSDictionary<NSString *, id> *)hostInfo;
@end

@implementation A2PluginJSRuntimeHost

+ (A2PluginJSRuntimeManager *)sharedManager {
    static A2PluginJSRuntimeManager *manager = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        A2PluginRegistry *registry = [A2PluginContributionHost packageRegistry];
        A2PluginInstaller *installer = [A2PluginContributionHost installer];

        A2PluginJSInstalledPluginSource *source = [A2PluginJSInstalledPluginSource new];
        source.registry = registry;
        source.installer = installer;

        A2PluginJSLauncherDataProvider *dataProvider = [A2PluginJSLauncherDataProvider new];
        manager = [[A2PluginJSRuntimeManager alloc]
                   initWithSource:source
                         hostInfo:[self hostInfo]
                     dataProvider:dataProvider
                          logSink:^(NSString *line) {
            [A2Log log:@"%@", line ?: @""];
        }];
        manager.toastSink = ^(NSString *message) {
            dispatch_async(dispatch_get_main_queue(), ^{
                UIViewController *top = A2PluginJSTopViewController();
                if (top.view.window != nil) [A2Toast show:message inView:top.view];
            });
        };
        manager.launchStateSink = ^(NSDictionary<NSString *, id> *state) {
            NSString *pluginId = [state[@"pluginId"] isKindOfClass:NSString.class]
                ? state[@"pluginId"] : @"";
            if (pluginId.length > 0) {
                [[A2PluginLaunchStateStore sharedStore] setState:state forPluginId:pluginId];
            }
            NSDictionary *properties = state[@"properties"] ?: @{};
            NSArray *jvmArgs = state[@"jvmArgs"] ?: @[];
            NSArray *gameArgs = state[@"gameArgs"] ?: @[];
            [A2Log log:@"[A2-PLUGIN-JS] 启动参数暂存已更新：plugin=%@ properties=%lu jvm=%lu game=%lu（等待启动链接线）",
             pluginId, (unsigned long)properties.count,
             (unsigned long)jvmArgs.count, (unsigned long)gameArgs.count];
        };
        manager.settingsValueProvider = ^id(NSString *pluginId, NSString *key) {
            return [[A2PluginContributionHost settingsStore] valueForPluginId:pluginId key:key];
        };
        manager.gameDirectory = A2VersionManager.shared.currentVersion.gameDirectory;
        A2GamePath *gamePath = [A2GamePath pathWithGameHome:A2GamePath.defaultGameHome];
        manager.instanceDirectoryResolver = ^NSString *(NSString *instanceId) {
            if (instanceId.length == 0) return nil;
            return [gamePath versionPath:instanceId];
        };
        manager.exportSink = ^(NSString *filePath, NSString *suggestedName, NSString *mime) {
            A2PluginJSPresentExport(filePath, suggestedName, mime);
        };
        manager.networkRequester = ^(NSURLRequest *request, NSArray<NSString *> *allowedDomains,
                                     void (^completion)(NSData *, NSURLResponse *, NSError *)) {
            NSURLSessionConfiguration *configuration =
                [NSURLSessionConfiguration ephemeralSessionConfiguration];
            configuration.timeoutIntervalForRequest =
                MAX(5.0, MIN(60.0, request.timeoutInterval));
            configuration.timeoutIntervalForResource = 60.0;
            configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
            A2PluginJSNetworkRedirectGuard *guard = [A2PluginJSNetworkRedirectGuard new];
            guard.allowedDomains = allowedDomains ?: @[];
            NSURLSession *session =
                [NSURLSession sessionWithConfiguration:configuration
                                              delegate:guard
                                         delegateQueue:nil];
            NSURLSessionDataTask *task =
                [session dataTaskWithRequest:request
                           completionHandler:^(NSData *data, NSURLResponse *response,
                                               NSError *error) {
                    completion(data, response, error);
                    [session finishTasksAndInvalidate];
                }];
            [task resume];
        };
        A2PluginJSDownloadScheduler scheduler =
            ^A2PluginJSDownloadCancel (NSURL *url, NSArray<NSString *> *allowedDomains,
                                      NSString *destinationPath, NSString *expectedSHA256,
                                      unsigned long long maxBytes,
                                      A2PluginJSDownloadProgress progress,
                                      A2PluginJSDownloadCompletion completion) {
            A2DownloadRequest *request = [A2DownloadRequest new];
            request.candidateURLs = @[url];
            request.destinationPath = destinationPath;
            request.expectedSHA256 = expectedSHA256;
            request.maxBytes = maxBytes;
            request.allowedRedirectHosts = allowedDomains;
            request.allowZipFallbackCheck = NO;
            __block int64_t received = 0;
            A2DownloadOperation *operation =
                [[A2DownloadEngine sharedClient] startRequest:request
                    progress:^(int64_t deltaBytes, int64_t totalExpectedBytes) {
                        received = MAX((int64_t)0, received + deltaBytes);
                        progress(received, totalExpectedBytes);
                    }
                    speed:nil
                    completion:^(BOOL success, NSError *error) {
                        completion(success, error);
                    }];
            if (operation == nil) return (A2PluginJSDownloadCancel)nil;
            A2PluginJSDownloadCancel cancelBlock = ^{
                [[A2DownloadEngine sharedClient] cancelOperation:operation];
            };
            return cancelBlock;
        };
        manager.downloadScheduler = scheduler;
    });
    return manager;
}

+ (BOOL)evaluateInstanceGuardEvent:(NSString *)event
                           version:(A2Version *)version
                           changes:(NSDictionary<NSString *, id> *)changes
                              from:(UIViewController *)presenter {
    // 本方法同步返回守卫结论，且会弹 UIKit 提示：统一在主线程执行。
    if (![NSThread isMainThread]) {
        __block BOOL result = YES;
        dispatch_sync(dispatch_get_main_queue(), ^{
            result = [self evaluateInstanceGuardEvent:event
                                              version:version
                                              changes:changes
                                                 from:nil];
        });
        return result;
    }
    if (![version isKindOfClass:A2Version.class]) return YES;
    A2PluginJSRuntimeManager *manager = [self sharedManager];
    if (manager == nil) return YES;

    NSString *versionId = version.versionInfo.minecraftVersion ?: version.name ?: @"";
    NSDictionary *instance =
        [A2PluginJSRuntimeManager instanceGuardInfoWithId:version.name ?: @""
                                                     name:version.name ?: @""
                                                versionId:versionId
                                                   loader:version.loaderInfo ?: @""
                                                isCurrent:(A2VersionManager.shared.currentVersion == version)];
    BOOL allow = YES;
    NSString *message = nil;
    (void)[manager evaluateInstanceGuardEvent:event
                                     instance:instance
                                      changes:changes
                                        allow:&allow
                                      message:&message];
    [A2Log log:@"[A2-PLUGIN-GUARD] %@ version=%@ allow=%d reason=%@",
     event, version.name ?: @"?", allow ? 1 : 0, message ?: @"-"];
    if (allow) return YES;

    NSString *reason = message.length ? message : @"插件拒绝了本次操作";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gA2InstanceGuardAlert != nil) {
            [A2Log log:@"[A2-PLUGIN-GUARD] 拒绝提示已在显示，忽略重复弹窗"];
            return;
        }
        UIViewController *top = presenter;
        if (top == nil || top.view.window == nil) top = A2PluginJSTopViewController();
        if (top == nil) return;
        // 已有别的弹窗（例如重命名输入框）就不叠加；调用方自己负责行内错误文案。
        if (top.presentedViewController != nil) {
            [A2Log log:@"[A2-PLUGIN-GUARD] 已有 presentedViewController，忽略叠加提示"];
            return;
        }

        UIAlertController *alert =
            [UIAlertController alertControllerWithTitle:@"实例守卫拒绝"
                                                message:reason
                                         preferredStyle:UIAlertControllerStyleAlert];
        gA2InstanceGuardAlert = alert;
        __weak UIAlertController *weakAlert = alert;
        [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
                                                 style:UIAlertActionStyleDefault
                                               handler:^(UIAlertAction *action) {
            (void)action;
            if (gA2InstanceGuardAlert == weakAlert) gA2InstanceGuardAlert = nil;
        }]];
        [top presentViewController:alert animated:YES completion:^{
            // present 失败（例如当前控制器正在转场）时不能把去重标记永久占住。
            if (weakAlert.presentingViewController == nil && weakAlert.view.window == nil &&
                gA2InstanceGuardAlert == weakAlert) {
                gA2InstanceGuardAlert = nil;
            }
        }];
    });
    return NO;
}

+ (NSDictionary<NSString *, id> *)hostInfo {
    NSString *version = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"];
    if (!A2PluginIsValidVersion(version)) version = @"0.1.0";
    NSOperatingSystemVersion os = NSProcessInfo.processInfo.operatingSystemVersion;
    NSString *osVersion = [NSString stringWithFormat:@"%ld.%ld",
                           (long)os.majorVersion, (long)os.minorVersion];
    NSString *locale = NSLocale.preferredLanguages.firstObject
        ?: NSLocale.currentLocale.localeIdentifier;
    return @{
        @"apiVersion": @1,
        @"hostVersion": version,
        @"platform": @"ios",
        @"osVersion": osVersion,
        @"locale": locale ?: @"en",
        @"nativePluginsSupported": @NO,
        @"uiCapabilities": @{
            @"color.glass": @YES,
            @"motion.spring": @YES,
            @"haptics": @YES,
            @"blur.backdrop": @NO,
            @"grid.columns": @3,
            @"minTapTarget": @44,
        },
    };
}

+ (void)startAfterFirstFrame {
    // 首帧之后才允许执行插件代码（PLUGIN-SYSTEM 5.1）。
    // 装配（含 A2VersionManager 首次扫描 / 通知）留在主线程完成；真正的注册表读取
    // 与 JSCore 建上下文切到后台队列，不把 Phase B 压在首帧上。
    A2PluginJSRuntimeManager *manager = [self sharedManager];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @try {
            [manager startAfterFirstFrame];
        } @catch (NSException *exception) {
            [A2Log log:@"[A2-PLUGIN-JS] Phase B 启动前捕获异常（已隔离）：%@",
             exception.reason ?: exception.name];
        }
    });
}

+ (NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)launchStateSnapshot {
    return [A2PluginLaunchStateStore sharedStore].statesByPluginId;
}

+ (NSDictionary<NSString *, id> *)launchStateForPluginId:(NSString *)pluginId {
    return [[A2PluginLaunchStateStore sharedStore] stateForPluginId:pluginId];
}

+ (A2PluginMergedLaunch *)mergedLaunchStateForEnabledPlugins {
    A2PluginRegistry *registry = [A2PluginContributionHost packageRegistry];
    A2PluginInstaller *installer = [A2PluginContributionHost installer];
    return [[A2PluginLaunchStateStore sharedStore] mergedLaunchWithRegistry:registry
                                                                 installer:installer
                                                                   gameDir:nil
                                                         hostPropertyNames:[NSSet set]
                                                          hostJVMArguments:@[]
                                                         hostGameArguments:@[]
                                                       hostClassPathEntries:@[]];
}

+ (void)clearLaunchStateForPluginId:(NSString *)pluginId {
    [[A2PluginLaunchStateStore sharedStore] removeStateForPluginId:pluginId];
}

+ (void)stopAll {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @try {
            [[self sharedManager] stopAll];
        } @catch (NSException *exception) {
            [A2Log log:@"[A2-PLUGIN-JS] 停止时捕获异常（已隔离）：%@",
             exception.reason ?: exception.name];
        }
    });
}

@end
