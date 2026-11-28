//
//  A2PluginLaunchStateStore.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2PluginLaunchStateStore.h"

#import "A2PluginInstaller.h"
#import "A2PluginLaunchFileResolver.h"
#import "A2PluginRegistry.h"

static NSString *A2PluginLaunchFileCode(NSError *error) {
    if (![error.domain isEqualToString:A2PluginLaunchFileErrorDomain]) return @"E_FILE_INVALID";
    switch (error.code) {
        case A2PluginLaunchFileErrorPath: return @"E_PATH_TRAVERSAL";
        case A2PluginLaunchFileErrorManifest: return @"E_NOT_IN_MANIFEST";
        case A2PluginLaunchFileErrorHash: return @"E_HASH_MISMATCH";
        case A2PluginLaunchFileErrorIO: return @"E_FILE_MISSING";
        case A2PluginLaunchFileErrorSize: return @"E_FILE_SIZE";
        case A2PluginLaunchFileErrorExtension: return @"E_FILE_EXTENSION";
        default: return @"E_FILE_INVALID";
    }
}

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
    return [self mergedLaunchWithRegistry:registry
                                 installer:nil
                                   gameDir:nil
                         hostPropertyNames:hostPropertyNames
                          hostJVMArguments:hostJVMArguments
                         hostGameArguments:hostGameArguments
                       hostClassPathEntries:@[]];
}

- (A2PluginMergedLaunch *)mergedLaunchWithRegistry:(A2PluginRegistry *)registry
                                          installer:(A2PluginInstaller *)installer
                                            gameDir:(NSString *)gameDir
                                  hostPropertyNames:(NSSet<NSString *> *)hostPropertyNames
                                   hostJVMArguments:(NSArray<NSString *> *)hostJVMArguments
                                  hostGameArguments:(NSArray<NSString *> *)hostGameArguments
                                hostClassPathEntries:(NSArray<NSString *> *)hostClassPathEntries {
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
        NSArray *advancedArgs = [state[@"advancedArgs"] isKindOfClass:NSArray.class]
            ? state[@"advancedArgs"] : @[];
        NSArray *agents = [state[@"agents"] isKindOfClass:NSArray.class] ? state[@"agents"] : @[];
        NSArray *classPath = [state[@"classPathEntries"] isKindOfClass:NSArray.class]
            ? state[@"classPathEntries"] : @[];
        NSArray *gameArgs = [state[@"gameArgs"] isKindOfClass:NSArray.class] ? state[@"gameArgs"] : @[];
        if (properties.count > 0 && ![granted containsObject:@"launch.properties"]) {
            [missing addObject:@"launch.properties"];
        }
        if (jvmArgs.count > 0 && ![granted containsObject:@"launch.args"]) {
            [missing addObject:@"launch.args"];
        }
        if (advancedArgs.count > 0) {
            if (![granted containsObject:@"launch.args"]) [missing addObject:@"launch.args"];
            if (![granted containsObject:@"launch.args.advanced"]) {
                [missing addObject:@"launch.args.advanced"];
            }
        }
        if (agents.count > 0 && ![granted containsObject:@"java.agent"]) {
            [missing addObject:@"java.agent"];
        }
        if (classPath.count > 0 && ![granted containsObject:@"launch.classpath"]) {
            [missing addObject:@"launch.classpath"];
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

        // P3c-3：agent / classpath 在启动时重新解析并复核（TOCTOU：文件可能已变）。
        NSMutableDictionary<NSString *, id> *resolvedState = [state mutableCopy];
        resolvedState[@"agents"] = agents;
        resolvedState[@"classPathEntries"] = classPath;
        NSString *root = nil;
        A2PluginManifest *manifest = nil;
        if (installer != nil && (agents.count > 0 || classPath.count > 0)) {
            root = [installer installedDirectoryForPluginId:pluginId error:NULL];
            manifest = [installer installedManifestForPluginId:pluginId error:NULL];
        }

        if (agents.count > 0) {
            NSMutableArray<NSDictionary<NSString *, id> *> *resolvedAgents = [NSMutableArray array];
            for (NSDictionary *agent in agents) {
                NSString *scope = agent[@"scope"] ?: @"plugin";
                NSString *relative = agent[@"path"] ?: @"";
                NSString *scoped = [NSString stringWithFormat:@"%@:%@", scope, relative];
                NSError *fileError = nil;
                NSDictionary *resolved =
                    [A2PluginLaunchFileResolver resolveScopedPath:scoped
                                                       pluginRoot:root
                                                          gameDir:nil
                                                         manifest:manifest
                                                   expectedSHA256:agent[@"sha256"]
                                                     expectedSize:agent[@"size"]
                                               allowedExtensions:@[ @"jar" ]
                                                        maxBytes:32ULL * 1024ULL * 1024ULL
                                                           error:&fileError];
                if (resolved == nil) {
                    [filtered addObject:[A2PluginLaunchMerge rejectionWithPluginId:pluginId
                                                                              kind:A2PluginLaunchArgumentKindAgent
                                                                              code:A2PluginLaunchFileCode(fileError)
                                                                             value:relative
                                                                            reason:fileError.localizedDescription ?: @"agent 文件复核失败"]];
                    continue;
                }
                NSMutableDictionary *copy = [agent mutableCopy];
                copy[@"resolvedPath"] = resolved[@"resolvedPath"];
                copy[@"path"] = resolved[@"path"];
                copy[@"scope"] = resolved[@"scope"];
                copy[@"sha256"] = resolved[@"sha256"];
                copy[@"size"] = resolved[@"size"];
                [resolvedAgents addObject:copy];
            }
            resolvedState[@"agents"] = resolvedAgents;
        }

        if (classPath.count > 0) {
            NSMutableArray<NSDictionary<NSString *, id> *> *resolvedClassPath = [NSMutableArray array];
            for (NSDictionary *entry in classPath) {
                NSString *scope = entry[@"scope"] ?: @"plugin";
                NSString *relative = entry[@"path"] ?: @"";
                NSString *scoped = [NSString stringWithFormat:@"%@:%@", scope, relative];
                NSError *fileError = nil;
                NSDictionary *resolved =
                    [A2PluginLaunchFileResolver resolveScopedPath:scoped
                                                       pluginRoot:root
                                                          gameDir:gameDir
                                                         manifest:manifest
                                                   expectedSHA256:entry[@"sha256"]
                                                     expectedSize:entry[@"size"]
                                               allowedExtensions:@[ @"jar" ]
                                                        maxBytes:32ULL * 1024ULL * 1024ULL
                                                           error:&fileError];
                if (resolved == nil) {
                    [filtered addObject:[A2PluginLaunchMerge rejectionWithPluginId:pluginId
                                                                              kind:A2PluginLaunchArgumentKindClassPath
                                                                              code:A2PluginLaunchFileCode(fileError)
                                                                             value:relative
                                                                            reason:fileError.localizedDescription ?: @"classpath 文件复核失败"]];
                    continue;
                }
                NSMutableDictionary *copy = [entry mutableCopy];
                copy[@"resolvedPath"] = resolved[@"resolvedPath"];
                copy[@"path"] = resolved[@"path"];
                copy[@"scope"] = resolved[@"scope"];
                copy[@"sha256"] = resolved[@"sha256"];
                copy[@"size"] = resolved[@"size"];
                [resolvedClassPath addObject:copy];
            }
            resolvedState[@"classPathEntries"] = resolvedClassPath;
        }

        [eligible addObject:resolvedState];
    }

    A2PluginMergedLaunch *merged =
        [A2PluginLaunchMerge mergeStates:eligible
                       hostPropertyNames:hostPropertyNames ?: [NSSet set]
                        hostJVMArguments:hostJVMArguments ?: @[]
                       hostGameArguments:hostGameArguments ?: @[]
                     hostClassPathEntries:hostClassPathEntries ?: @[]];
    return [merged mergedLaunchByAddingRejections:filtered];
}

@end
