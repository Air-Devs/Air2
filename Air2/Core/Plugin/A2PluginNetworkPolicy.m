//
//  A2PluginNetworkPolicy.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2PluginNetworkPolicy.h"

#import "A2Log.h"
#import "A2PluginManifest.h"
#import "A2PluginRegistry.h"

NSString *const A2PluginNetworkPolicyDidChangeNotification =
    @"A2PluginNetworkPolicyDidChangeNotification";
NSString *const A2PluginNetworkPolicyPluginIdKey = @"pluginId";

static NSString *const kA2PluginNetworkPolicyErrorDomain = @"A2PluginNetworkPolicyErrorDomain";

static NSString *A2NetworkPolicyNow(void) {
    NSISO8601DateFormatter *formatter = [[NSISO8601DateFormatter alloc] init];
    formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    return [formatter stringFromDate:[NSDate date]];
}

static NSError *A2NetworkPolicyError(NSString *reason) {
    return [NSError errorWithDomain:kA2PluginNetworkPolicyErrorDomain
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey: reason}];
}

@implementation A2PluginNetworkPolicy

- (instancetype)init {
    // 与头文件的 NS_UNAVAILABLE 对应；必须注入 registry，不能建一个没有事实来源的实例。
    return nil;
}

- (instancetype)initWithRegistry:(A2PluginRegistry *)registry {
    self = [super init];
    if (self) {
        _registry = registry;
    }
    return self;
}

+ (BOOL)manifestRequestsNetwork:(A2PluginManifest *)manifest {
    return manifest.requestsNetworkAccess;
}

- (BOOL)isNetworkAllowedForPluginId:(NSString *)pluginId {
    if (pluginId.length == 0) return NO;
    NSError *loadError = nil;
    if (![self.registry loadWithError:&loadError]) {
        [A2Log log:@"[A2-PLUGIN-PAGE] 读联网开关失败，按禁网处理：%@（%@）",
         pluginId, loadError.localizedDescription ?: @"未知原因"];
        return NO;
    }
    A2PluginRegistryEntry *entry = [self.registry entryForPluginId:pluginId];
    return entry.networkAllowed;
}

- (BOOL)isNetworkAllowedForPluginId:(NSString *)pluginId
                           manifest:(A2PluginManifest *)manifest {
    if (![A2PluginNetworkPolicy manifestRequestsNetwork:manifest]) return NO;
    return [self isNetworkAllowedForPluginId:pluginId];
}

- (BOOL)updateNetworkAllowed:(BOOL)allowed
                 forPluginId:(NSString *)pluginId
                    manifest:(A2PluginManifest *)manifest
                       error:(NSError **)error {
    if (pluginId.length == 0 || ![pluginId isEqualToString:manifest.pluginId]) {
        if (error) *error = A2NetworkPolicyError(@"联网开关需要匹配的插件 id 与 manifest");
        return NO;
    }
    if (allowed && ![A2PluginNetworkPolicy manifestRequestsNetwork:manifest]) {
        if (error) {
            *error = A2NetworkPolicyError(
                @"这个插件没有申请 network.http / ui.web，不能打开联网开关");
        }
        return NO;
    }


    NSError *loadError = nil;
    if (![self.registry loadWithError:&loadError]) {
        if (error) {
            *error = A2NetworkPolicyError([NSString stringWithFormat:@"注册表读不出来：%@",
                                           loadError.localizedDescription ?: @"未知原因"]);
        }
        return NO;
    }
    A2PluginRegistryEntry *entry = [self.registry entryForPluginId:pluginId];
    if (!entry) {
        if (error) *error = A2NetworkPolicyError(@"注册表里没有这个插件");
        return NO;
    }
    if (entry.networkAllowed == allowed) return YES;   // 幂等：不改盘

    // 不原地改注册表里的对象：写盘失败时注册表会回滚到旧对象，原地改过就回滚不干净。
    NSError *cloneError = nil;
    A2PluginRegistryEntry *updated =
        [A2PluginRegistryEntry entryWithDictionary:[entry dictionaryRepresentation]
                                             error:&cloneError];
    if (!updated) {
        if (error) *error = cloneError;
        return NO;
    }
    updated.networkAllowed = allowed;
    updated.updatedAt = A2NetworkPolicyNow();

    NSError *writeError = nil;
    if (![self.registry upsertEntry:updated error:&writeError]) {
        if (error) *error = writeError;
        return NO;
    }

    [A2Log log:@"[A2-PLUGIN-PAGE] 联网开关已%@：%@", allowed ? @"打开" : @"关闭", pluginId];
    [NSNotificationCenter.defaultCenter
        postNotificationName:A2PluginNetworkPolicyDidChangeNotification
                      object:self
                    userInfo:@{A2PluginNetworkPolicyPluginIdKey: pluginId}];
    return YES;
}

@end
