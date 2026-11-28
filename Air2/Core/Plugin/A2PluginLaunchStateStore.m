//
//  A2PluginLaunchStateStore.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2PluginLaunchStateStore.h"

#import "A2PluginRegistry.h"

@implementation A2PluginLaunchStateStore {
    NSMutableDictionary<NSString *, NSDictionary<NSString *, id> *> *_states;
}

+ (instancetype)sharedStore {
    static A2PluginLaunchStateStore *store = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        store = [A2PluginLaunchStateStore new];
    });
    return store;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _states = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)setState:(NSDictionary<NSString *, id> *)state forPluginId:(NSString *)pluginId {
    if (![state isKindOfClass:NSDictionary.class] ||
        ![pluginId isKindOfClass:NSString.class] || pluginId.length == 0) {
        return;
    }
    @synchronized(self) {
        self->_states[pluginId] = [state copy];
    }
}

- (void)removeStateForPluginId:(NSString *)pluginId {
    if (![pluginId isKindOfClass:NSString.class] || pluginId.length == 0) return;
    @synchronized(self) {
        [self->_states removeObjectForKey:pluginId];
    }
}

- (void)removeAllStates {
    @synchronized(self) {
        [self->_states removeAllObjects];
    }
}

- (nullable NSDictionary<NSString *, id> *)stateForPluginId:(NSString *)pluginId {
    if (![pluginId isKindOfClass:NSString.class] || pluginId.length == 0) return nil;
    @synchronized(self) {
        return [self->_states[pluginId] copy];
    }
}

- (NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)statesByPluginId {
    @synchronized(self) {
        return [self->_states copy];
    }
}

#pragma mark - 资格过滤 + 合并

- (A2PluginMergedLaunch *)mergedLaunchWithRegistry:(A2PluginRegistry *)registry
                                 hostPropertyNames:(NSSet<NSString *> *)hostPropertyNames
                                  hostJVMArguments:(NSArray<NSString *> *)hostJVMArguments
                                 hostGameArguments:(NSArray<NSString *> *)hostGameArguments {
    NSMutableArray<A2PluginLaunchRejection *> *filtered = [NSMutableArray array];
    NSMutableArray<NSDictionary<NSString *, id> *> *eligible = [NSMutableArray array];

    NSError *loadError = nil;
    BOOL loaded = (registry != nil) && [registry loadWithError:&loadError];
    if (!loaded) {
        [filtered addObject:[A2PluginLaunchMerge rejectionWithPluginId:@""
                                                                  kind:A2PluginLaunchArgumentKindProperty
                                                                  code:@"E_REGISTRY"
                                                                 value:@""
                                                                reason:@"插件注册表读不出来，本次不注入任何插件参数"]];
    }

    NSDictionary<NSString *, NSDictionary<NSString *, id> *> *snapshot = self.statesByPluginId;
    NSArray<NSString *> *pluginIds = [snapshot.allKeys sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *pluginId in pluginIds) {
        NSDictionary<NSString *, id> *state = snapshot[pluginId];
        if (!loaded) break;

        A2PluginRegistryEntry *entry = [registry entryForPluginId:pluginId];
        if (entry == nil) {
            [filtered addObject:[A2PluginLaunchMerge rejectionWithPluginId:pluginId
                                                                      kind:A2PluginLaunchArgumentKindProperty
                                                                      code:@"E_PLUGIN_MISSING"
                                                                     value:@""
                                                                    reason:@"插件已卸载，暂存参数不参与合并"]];
            continue;
        }
        if (!entry.isEnabled) {
            [filtered addObject:[A2PluginLaunchMerge rejectionWithPluginId:pluginId
                                                                      kind:A2PluginLaunchArgumentKindProperty
                                                                      code:@"E_PLUGIN_DISABLED"
                                                                     value:@""
                                                                    reason:@"插件已停用，暂存参数不参与合并"]];
            continue;
        }

        NSMutableSet<NSString *> *granted = [NSMutableSet setWithArray:entry.permissionsGranted ?: @[]];
        for (A2PluginCriticalGrant *grant in entry.criticalGrants) {
            if (grant.permissionId.length > 0) [granted addObject:grant.permissionId];
        }

        NSMutableArray<NSString *> *missing = [NSMutableArray array];
        NSDictionary *properties = [state[@"properties"] isKindOfClass:NSDictionary.class]
            ? state[@"properties"] : @{};
        NSArray *jvmArgs = [state[@"jvmArgs"] isKindOfClass:NSArray.class] ? state[@"jvmArgs"] : @[];
        NSArray *gameArgs = [state[@"gameArgs"] isKindOfClass:NSArray.class] ? state[@"gameArgs"] : @[];
        if (properties.count > 0 && ![granted containsObject:@"launch.properties"]) {
            [missing addObject:@"launch.properties"];
        }
        if (jvmArgs.count > 0 && ![granted containsObject:@"launch.args"]) {
            [missing addObject:@"launch.args"];
        }
        if (gameArgs.count > 0 && ![granted containsObject:@"launch.gameArgs"]) {
            [missing addObject:@"launch.gameArgs"];
        }
        if (missing.count > 0) {
            [filtered addObject:[A2PluginLaunchMerge rejectionWithPluginId:pluginId
                                                                      kind:A2PluginLaunchArgumentKindProperty
                                                                      code:@"E_PERMISSION_REVOKED"
                                                                     value:[missing componentsJoinedByString:@","]
                                                                    reason:@"插件权限已被撤销，暂存参数不参与合并"]];
            continue;
        }

        [eligible addObject:state];
    }

    A2PluginMergedLaunch *merged =
        [A2PluginLaunchMerge mergeStates:eligible
                       hostPropertyNames:hostPropertyNames ?: [NSSet set]
                        hostJVMArguments:hostJVMArguments ?: @[]
                       hostGameArguments:hostGameArguments ?: @[]];
    return [merged mergedLaunchByAddingRejections:filtered];
}

@end
