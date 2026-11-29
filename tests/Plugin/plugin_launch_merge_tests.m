//
//  plugin_launch_merge_tests.m
//  Air2 —— tests/Plugin：★P3c 插件启动参数合并 / 快照 / 注入顺序★
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  直接链接真实实现：
//    Air2/Core/Plugin/A2PluginLaunchMerge.m
//    Air2/Core/Plugin/A2PluginLaunchStateStore.m
//    Air2/Core/Plugin/A2PluginRegistry.m（资格过滤用）
//    Air2/Core/Plugin/A2PluginManifest.m（registry 依赖的 id / 错误导出）
//

#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>

#import "A2LaunchTapGate.h"
#import "A2PluginLaunchMerge.h"
#import "A2PluginLaunchStateStore.h"
#import "A2PluginLaunchFileResolver.h"
#import "A2PluginManifest.h"
#import "A2PluginRegistry.h"

static int gPass = 0;
static int gFail = 0;

static void ok(BOOL condition, NSString *what) {
    if (condition) {
        gPass++;
        printf("PASS  %s\n", what.UTF8String);
    } else {
        gFail++;
        printf("FAIL  %s\n", what.UTF8String);
    }
}

static void eqInt(NSInteger got, NSInteger want, NSString *what) {
    ok(got == want, [NSString stringWithFormat:@"%@（得到 %ld，期望 %ld）",
                     what, (long)got, (long)want]);
}

static void eqStr(NSString *got, NSString *want, NSString *what) {
    NSString *gotText = got ?: @"(nil)";
    NSString *wantText = want ?: @"(nil)";
    ok([gotText isEqualToString:wantText],
       [NSString stringWithFormat:@"%@（得到 %@，期望 %@）", what, gotText, wantText]);
}

static NSDictionary *State(NSString *pluginId, NSDictionary *properties,
                           NSArray *jvmArgs, NSArray *gameArgs) {
    return @{
        @"schemaVersion": @1,
        @"pluginId": pluginId,
        @"properties": properties ?: @{},
        @"jvmArgs": jvmArgs ?: @[],
        @"gameArgs": gameArgs ?: @[],
        @"env": @{},
    };
}

static BOOL HasRejection(A2PluginMergedLaunch *merged, NSString *code, NSString *pluginId) {
    for (A2PluginLaunchRejection *rejection in merged.rejections) {
        if (![rejection.code isEqualToString:code]) continue;
        if (pluginId != nil && ![rejection.pluginId isEqualToString:pluginId]) continue;
        return YES;
    }
    return NO;
}

static BOOL HasProperty(A2PluginMergedLaunch *merged, NSString *key, NSString *value) {
    for (A2PluginLaunchArgument *item in merged.propertyArguments) {
        if ([item.key isEqualToString:key] && [item.value isEqualToString:value]) return YES;
    }
    return NO;
}

static BOOL HasGame(A2PluginMergedLaunch *merged, NSString *value) {
    for (A2PluginLaunchArgument *item in merged.gameArguments) {
        if ([item.value isEqualToString:value]) return YES;
    }
    return NO;
}

#pragma mark - 合并规则

static void testStableOrderAndHostPriority(void) {
    printf("\n--- 稳定排序 / host 优先 / 重复键先到先得 ---\n");
    NSArray *states = @[
        State(@"top.b", @{ @"fabric.b": @"1", @"fabric.shared": @"b" }, @[], @[]),
        State(@"top.a", @{ @"fabric.a": @"1", @"fabric.shared": @"a" }, @[], @[]),
    ];
    A2PluginMergedLaunch *merged =
        [A2PluginLaunchMerge mergeStates:states
                       hostPropertyNames:[NSSet setWithObject:@"fabric.host"]
                        hostJVMArguments:@[ @"-Dfabric.host=host" ]
                       hostGameArguments:@[]];
    eqInt((NSInteger)merged.propertyArguments.count, 3, @"三个互不冲突的属性进入结果");
    eqStr(merged.propertyArguments[0].pluginId, @"top.a", @"pluginId 字典序：top.a 先于 top.b");
    eqStr(merged.propertyArguments[1].pluginId, @"top.a", @"同插件内属性键字典序");
    eqStr(merged.propertyArguments[1].value, @"a", @"同名属性先到先得（top.a 胜出）");
    eqStr(merged.propertyArguments[2].pluginId, @"top.b", @"top.b 的属性在后");
    eqStr(merged.propertyArguments[2].value, @"1", @"top.b 只保留自己的非冲突属性");
    ok(HasRejection(merged, @"E_DUPLICATE_PROPERTY", @"top.b"), @"插件间同名属性被拒");

    A2PluginMergedLaunch *hostDup =
        [A2PluginLaunchMerge mergeStates:@[ State(@"top.a", @{ @"fabric.host": @"plugin" }, @[], @[]) ]
                       hostPropertyNames:[NSSet setWithObject:@"fabric.host"]
                        hostJVMArguments:@[]
                       hostGameArguments:@[]];
    eqInt((NSInteger)hostDup.propertyArguments.count, 0, @"host 已有的属性名不进入结果");
    ok(HasRejection(hostDup, @"E_HOST_DUPLICATE", @"top.a"), @"host 重复属性有稳定拒绝码");

    A2PluginMergedLaunch *jvmDup =
        [A2PluginLaunchMerge mergeStates:@[
            State(@"top.a", @{}, @[ @"-Dfabric.same=1" ], @[]),
            State(@"top.b", @{}, @[ @"-Dfabric.same=2" ], @[]),
        ]
                       hostPropertyNames:[NSSet set]
                        hostJVMArguments:@[]
                       hostGameArguments:@[]];
    eqInt((NSInteger)jvmDup.jvmArguments.count, 1, @"同名 -D 只接受第一条");
    eqStr(jvmDup.jvmArguments.firstObject.pluginId, @"top.a", @"-D 重复键先到先得");
    ok(HasRejection(jvmDup, @"E_DUPLICATE_JVM", @"top.b"), @"后到的 -D 重复键被拒");
}

static void testValidationAndBudgets(void) {
    printf("\n--- 键名 / 受保护参数 / 单条与插件级上限 ---\n");
    NSMutableDictionary *properties = [NSMutableDictionary dictionary];
    properties[@"fabric.ok"] = @"1";
    properties[@"bad key"] = @"1";
    properties[@"fabric.x=y"] = @"1";
    properties[@"fabric.newline"] = @"a\nb";
    properties[@"java.home"] = @"/tmp";
    properties[@"fabric.long"] = [@"" stringByPaddingToLength:2049 withString:@"a" startingAtIndex:0];

    NSMutableArray *jvm = [NSMutableArray array];
    [jvm addObject:@"-Dfabric.jvm=1"];
    [jvm addObject:@"-Xmx4096m"];
    [jvm addObject:@"-javaagent:/tmp/a.jar"];
    [jvm addObject:@"-cp"];
    [jvm addObject:@"-Djava.library.path=/tmp"];
    [jvm addObject:@"-Dfabric.jvmdup=2"];
    [jvm addObject:@"-Dfabric.jvmdup=3"];

    NSMutableArray *game = [NSMutableArray array];
    [game addObject:@"--server localhost"];
    [game addObject:@"--gameDir=/tmp"];
    [game addObject:@"--username Steve"];
    [game addObject:[@"" stringByPaddingToLength:1025 withString:@"g" startingAtIndex:0]];

    A2PluginMergedLaunch *merged =
        [A2PluginLaunchMerge mergeStates:@[ State(@"top.a", properties, jvm, game) ]
                       hostPropertyNames:[NSSet set]
                        hostJVMArguments:@[]
                       hostGameArguments:@[]];
    ok(HasProperty(merged, @"fabric.ok", @"1"), @"合法属性被接受");
    ok(!HasProperty(merged, @"bad key", @"1"), @"含空格属性名被拒");
    ok(HasRejection(merged, @"E_INVALID_PROPERTY", @"top.a"), @"非法属性名有稳定拒绝码");
    ok(HasRejection(merged, @"E_RESERVED_PROPERTY", @"top.a"), @"宿主保留属性名被拒");
    eqInt((NSInteger)merged.jvmArguments.count, 2, @"只接受两条合法 -D，重复键被拒");
    ok(HasRejection(merged, @"E_PROTECTED_MEMORY", @"top.a"), @"-Xmx 被拒");
    ok(HasRejection(merged, @"E_AGENT", @"top.a"), @"-javaagent 被拒");
    ok(HasRejection(merged, @"E_CLASSPATH", @"top.a"), @"-cp 被拒");
    ok(HasRejection(merged, @"E_DUPLICATE_JVM", @"top.a"), @"同插件重复 -D 被拒");
    eqInt((NSInteger)merged.gameArguments.count, 1, @"只接受一条合法游戏参数");
    ok(HasGame(merged, @"--server localhost"), @"--server 可通过");
    ok(HasRejection(merged, @"E_PROTECTED_GAME_ARG", @"top.a"), @"--gameDir / --username 被拒");
    ok(HasRejection(merged, @"E_INVALID_GAME_ARG", @"top.a"), @"超长游戏参数被拒");

    // 插件级：33 条游戏参数只接受 32 条；33 条属性只接受 64 条上限内的全部（属性未超 64）。
    NSMutableArray *manyGame = [NSMutableArray array];
    for (NSInteger i = 0; i < 33; i++) {
        [manyGame addObject:[NSString stringWithFormat:@"--arg%ld", (long)i]];
    }
    A2PluginMergedLaunch *gameBudget =
        [A2PluginLaunchMerge mergeStates:@[ State(@"top.a", @{}, @[], manyGame) ]
                       hostPropertyNames:[NSSet set]
                        hostJVMArguments:@[]
                       hostGameArguments:@[]];
    eqInt((NSInteger)gameBudget.gameArguments.count, 32, @"单插件游戏参数最多 32 条");
    ok(HasRejection(gameBudget, @"E_PLUGIN_BUDGET", @"top.a"), @"超限有插件级拒绝码");
}

static void testBatchLimit(void) {
    printf("\n--- 合并后总量 128 条超限：整批拒绝 ---\n");
    NSMutableArray *states = [NSMutableArray array];
    for (NSInteger plugin = 0; plugin < 33; plugin++) {
        NSMutableArray *game = [NSMutableArray array];
        for (NSInteger item = 0; item < 4; item++) {
            [game addObject:[NSString stringWithFormat:@"--p%ld-%ld", (long)plugin, (long)item]];
        }
        [states addObject:State([NSString stringWithFormat:@"top.p%02ld", (long)plugin],
                                @{}, @[], game)];
    }
    A2PluginMergedLaunch *merged =
        [A2PluginLaunchMerge mergeStates:states
                       hostPropertyNames:[NSSet set]
                        hostJVMArguments:@[]
                       hostGameArguments:@[]];
    eqInt((NSInteger)merged.gameArguments.count, 0, @"超 128 条 ⇒ 一条都不注入");
    eqInt((NSInteger)merged.jvmArguments.count, 0, @"整批拒绝同时清空其它类别");
    eqInt((NSInteger)merged.propertyArguments.count, 0, @"整批拒绝同时清空属性");
    ok(HasRejection(merged, @"E_BATCH_LIMIT", nil), @"整批拒绝有稳定码");
}

static void testInjectionOrderAndFeatureFlag(void) {
    printf("\n--- 开关关闭零改动 / 开启顺序 properties → JVM / game 之后 ---\n");
    A2PluginMergedLaunch *merged =
        [A2PluginLaunchMerge mergeStates:@[ State(@"top.a", @{ @"fabric.x": @"1" },
                                                    @[ @"-Dfabric.y=2" ], @[ @"--server", @"localhost" ]) ]
                       hostPropertyNames:[NSSet set]
                        hostJVMArguments:@[ @"-Xmx1g" ]
                       hostGameArguments:@[ @"--plan", @"/tmp/p.json" ]];

    NSArray *hostJVM = @[ @"-Xmx1g", @"-cp", @"x" ];
    NSArray *off = [A2PluginLaunchMerge jvmArgumentsByInjecting:merged intoHost:hostJVM enabled:NO];
    ok([off isEqualToArray:hostJVM], @"关闭时 JVM 参数逐字不变");
    NSArray *hostProgram = @[ @"--plan", @"/tmp/p.json" ];
    NSArray *offProgram = [A2PluginLaunchMerge programArgumentsByInjecting:merged
                                                                   intoHost:hostProgram
                                                                    enabled:NO];
    ok([offProgram isEqualToArray:hostProgram], @"关闭时程序参数逐字不变");

    NSArray *on = [A2PluginLaunchMerge jvmArgumentsByInjecting:merged intoHost:hostJVM enabled:YES];
    eqInt((NSInteger)on.count, 5, @"开启后追加属性 + JVM 参数");
    eqStr(on[3], @"-Dfabric.x=1", @"properties 先追加");
    eqStr(on[4], @"-Dfabric.y=2", @"JVM 参数后追加、仍在主类之前");
    NSArray *onProgram = [A2PluginLaunchMerge programArgumentsByInjecting:merged
                                                                  intoHost:hostProgram
                                                                   enabled:YES];
    eqInt((NSInteger)onProgram.count, 4, @"游戏参数追加到宿主程序参数之后");
    eqStr(onProgram[2], @"--server", @"第一条游戏参数在 --plan 之后");
    eqStr(onProgram[3], @"localhost", @"第二条游戏参数保持顺序");

    // Feature flag：P3c-4 真机验证通过后默认 ON；显式 YES / NO 才覆盖。
    ok(A2PluginLaunchArgsDefaultEnabled, @"P3c-4：默认值常量必须是 ON");
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults removeObjectForKey:A2PluginLaunchArgsEnabledDefaultsKey];
    ok(A2PluginLaunchArgsFeatureEnabled(), @"A2PluginLaunchArgsEnabled 未设置 = ON");
    [defaults setBool:YES forKey:A2PluginLaunchArgsEnabledDefaultsKey];
    ok(A2PluginLaunchArgsFeatureEnabled(), @"显式 YES = ON");
    [defaults setBool:NO forKey:A2PluginLaunchArgsEnabledDefaultsKey];
    ok(!A2PluginLaunchArgsFeatureEnabled(), @"显式 NO = OFF（覆盖默认值）");
    [defaults removeObjectForKey:A2PluginLaunchArgsEnabledDefaultsKey];
}

#pragma mark - 快照 + 资格过滤

@interface FakeRegistry : A2PluginRegistry
@property (nonatomic, copy) NSDictionary<NSString *, A2PluginRegistryEntry *> *entries;
@end

@implementation FakeRegistry
- (BOOL)loadWithError:(NSError **)error {
    (void)error;
    return YES;
}
- (A2PluginRegistryEntry *)entryForPluginId:(NSString *)pluginId {
    return self.entries[pluginId];
}
@end

static A2PluginRegistryEntry *Entry(NSString *pluginId, BOOL enabled, NSArray *permissions) {
    A2PluginRegistryEntry *entry = [A2PluginRegistryEntry new];
    entry.pluginId = pluginId;
    entry.version = @"1.0.0";
    entry.packageHash = @"sha256:0000000000000000000000000000000000000000000000000000000000000000";
    entry.sourceKind = @"local-import";
    entry.permissionsGranted = permissions ?: @[];
    entry.criticalGrants = @[];
    entry.enabled = enabled;
    return entry;
}

static void testStateStoreAndEligibility(void) {
    printf("\n--- 快照存取 / 禁用 / 卸载 / 撤权排除 ---\n");
    A2PluginLaunchStateStore *store = [A2PluginLaunchStateStore new];
    [store setState:State(@"top.a", @{ @"fabric.a": @"1" }, @[], @[]) forPluginId:@"top.a"];
    [store setState:State(@"top.b", @{}, @[], @[]) forPluginId:@"top.b"];
    eqInt((NSInteger)store.statesByPluginId.count, 2, @"按 pluginId 保存两条快照");
    ok([[store stateForPluginId:@"top.a"][@"properties"][@"fabric.a"] isEqual:@"1"],
       @"快照内容可读回");
    [store removeStateForPluginId:@"top.a"];
    eqInt((NSInteger)store.statesByPluginId.count, 1, @"移除单条快照");
    [store removeAllStates];
    eqInt((NSInteger)store.statesByPluginId.count, 0, @"清空全部快照");

    FakeRegistry *registry = [[FakeRegistry alloc] initWithPluginsDirectory:NSTemporaryDirectory()];
    registry.entries = @{
        @"top.enabled": Entry(@"top.enabled", YES,
                              @[ @"launch.properties", @"launch.args", @"launch.gameArgs" ]),
        @"top.disabled": Entry(@"top.disabled", NO,
                               @[ @"launch.properties", @"launch.args", @"launch.gameArgs" ]),
        @"top.revoked": Entry(@"top.revoked", YES, @[ @"launch.properties" ]),
    };
    [store setState:State(@"top.enabled", @{ @"fabric.ok": @"1" }, @[ @"-Dfabric.jvm=1" ],
                          @[ @"--server" ])
       forPluginId:@"top.enabled"];
    [store setState:State(@"top.disabled", @{ @"fabric.no": @"1" }, @[], @[])
       forPluginId:@"top.disabled"];
    [store setState:State(@"top.revoked", @{ @"fabric.p": @"1" }, @[ @"-Dfabric.p=1" ], @[])
       forPluginId:@"top.revoked"];
    [store setState:State(@"top.missing", @{ @"fabric.m": @"1" }, @[], @[])
       forPluginId:@"top.missing"];

    A2PluginMergedLaunch *merged =
        [store mergedLaunchWithRegistry:registry
                      hostPropertyNames:[NSSet set]
                       hostJVMArguments:@[]
                      hostGameArguments:@[]];
    eqInt((NSInteger)merged.propertyArguments.count, 1, @"只有启用且权限完整的插件进入合并");
    eqStr(merged.propertyArguments.firstObject.pluginId, @"top.enabled", @"胜出插件 id");
    ok(HasRejection(merged, @"E_PLUGIN_DISABLED", @"top.disabled"), @"禁用插件被排除");
    ok(HasRejection(merged, @"E_PLUGIN_MISSING", @"top.missing"), @"卸载插件被排除");
    ok(HasRejection(merged, @"E_PERMISSION_REVOKED", @"top.revoked"), @"撤权插件被排除");
    eqInt((NSInteger)merged.jvmArguments.count, 1, @"启用插件的 JVM 参数进入合并");
}

#pragma mark - P3c-3 文件解析 / 高级参数

static NSString *SHA256Hex(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

static NSString *TempDir(NSString *tag) {
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:
                     [NSString stringWithFormat:@"a2p3c_%@_%@", tag, NSUUID.UUID.UUIDString]];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES attributes:nil error:NULL];
    return dir;
}

static void WriteFile(NSString *root, NSString *relative, NSData *data) {
    NSString *path = [root stringByAppendingPathComponent:relative];
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:NULL];
    [data writeToFile:path atomically:YES];
}

static A2PluginManifest *ManifestWithFiles(NSDictionary<NSString *, NSData *> *files) {
    NSMutableArray *entries = [NSMutableArray array];
    for (NSString *path in files) {
        NSData *data = files[path];
        [entries addObject:@{ @"path": path, @"sha256": SHA256Hex(data), @"size": @(data.length) }];
    }
    NSDictionary *dict = @{
        @"formatVersion": @2,
        @"id": @"top.example.files",
        @"name": @"Files",
        @"version": @"1.0.0",
        @"type": @"js",
        @"entry": @"entry.js",
        @"air2": @{ @"host": @{ @"apiVersion": @1, @"minHostVersion": @"0.1.0" } },
        @"platforms": @[ @"ios" ],
        @"permissions": @[],
        @"files": entries,
    };
    NSError *error = nil;
    A2PluginManifest *manifest = [A2PluginManifest manifestWithDictionary:dict
                                                                   limits:A2PluginDefaultLimits()
                                                                    error:&error];
    ok(manifest != nil, [NSString stringWithFormat:@"测试 manifest 可解析（%@）",
                         error.localizedDescription ?: @"无错误"]);
    return manifest;
}

static void testLaunchFileResolver(void) {
    printf("\n--- P3c-3：agent / classpath 文件解析（包内 / 游戏目录 / traversal / 哈希） ---\n");
    NSString *root = TempDir(@"plugin");
    NSString *game = TempDir(@"game");
    NSData *entry = [@"definePlugin({});" dataUsingEncoding:NSUTF8StringEncoding];
    NSData *jar = [@"fake-jar-bytes" dataUsingEncoding:NSUTF8StringEncoding];
    NSData *gameJar = [@"fake-game-jar" dataUsingEncoding:NSUTF8StringEncoding];
    WriteFile(root, @"entry.js", entry);
    WriteFile(root, @"libs/agent.jar", jar);
    WriteFile(game, @"mods/game.jar", gameJar);
    A2PluginManifest *manifest = ManifestWithFiles(@{ @"entry.js": entry, @"libs/agent.jar": jar });

    NSError *error = nil;
    NSDictionary *resolved = [A2PluginLaunchFileResolver resolveScopedPath:@"plugin:libs/agent.jar"
                                                               pluginRoot:root
                                                                  gameDir:nil
                                                                 manifest:manifest
                                                           expectedSHA256:SHA256Hex(jar)
                                                             expectedSize:@(jar.length)
                                                       allowedExtensions:@[ @"jar" ]
                                                                maxBytes:32ULL * 1024ULL * 1024ULL
                                                                   error:&error];
    ok(resolved != nil, @"包内 jar + manifest 哈希一致 ⇒ 解析成功");
    eqStr(resolved[@"scope"], @"plugin", @"解析结果 scope=plugin");

    error = nil;
    ok([A2PluginLaunchFileResolver resolveScopedPath:@"plugin:../escape.jar"
                                          pluginRoot:root gameDir:nil manifest:manifest
                                        expectedSHA256:nil expectedSize:nil
                                      allowedExtensions:@[ @"jar" ]
                                               maxBytes:32ULL * 1024ULL * 1024ULL error:&error] == nil,
       @"包内 traversal 被拒");
    error = nil;
    ok([A2PluginLaunchFileResolver resolveScopedPath:@"plugin:/tmp/x.jar"
                                          pluginRoot:root gameDir:nil manifest:manifest
                                        expectedSHA256:nil expectedSize:nil
                                      allowedExtensions:@[ @"jar" ]
                                               maxBytes:32ULL * 1024ULL * 1024ULL error:&error] == nil,
       @"包内绝对路径被拒");
    error = nil;
    ok([A2PluginLaunchFileResolver resolveScopedPath:@"plugin:libs/not-declared.jar"
                                          pluginRoot:root gameDir:nil manifest:manifest
                                        expectedSHA256:nil expectedSize:nil
                                      allowedExtensions:@[ @"jar" ]
                                               maxBytes:32ULL * 1024ULL * 1024ULL error:&error] == nil,
       @"不在 manifest.files 的文件被拒");

    WriteFile(root, @"libs/agent.jar", [@"changed" dataUsingEncoding:NSUTF8StringEncoding]);
    error = nil;
    ok([A2PluginLaunchFileResolver resolveScopedPath:@"plugin:libs/agent.jar"
                                          pluginRoot:root gameDir:nil manifest:manifest
                                        expectedSHA256:SHA256Hex(jar) expectedSize:@(jar.length)
                                      allowedExtensions:@[ @"jar" ]
                                               maxBytes:32ULL * 1024ULL * 1024ULL error:&error] == nil,
       @"文件被改后哈希不符被拒");

    error = nil;
    NSDictionary *gameResolved = [A2PluginLaunchFileResolver resolveScopedPath:@"game:mods/game.jar"
                                                                    pluginRoot:root
                                                                       gameDir:game
                                                                      manifest:nil
                                                                expectedSHA256:nil
                                                                  expectedSize:nil
                                                            allowedExtensions:@[ @"jar" ]
                                                                     maxBytes:32ULL * 1024ULL * 1024ULL
                                                                        error:&error];
    ok(gameResolved != nil, @"游戏目录内 jar 解析成功");
    eqStr(gameResolved[@"scope"], @"game", @"解析结果 scope=game");

    error = nil;
    ok([A2PluginLaunchFileResolver resolveScopedPath:@"game:../outside.jar"
                                          pluginRoot:root gameDir:game manifest:nil
                                        expectedSHA256:nil expectedSize:nil
                                      allowedExtensions:@[ @"jar" ]
                                               maxBytes:32ULL * 1024ULL * 1024ULL error:&error] == nil,
       @"游戏目录 traversal 被拒");
}

static void testAdvancedAndFileMerge(void) {
    printf("\n--- P3c-3：高级 flag / agent / classpath 合并顺序与 host 优先 ---\n");
    NSMutableDictionary *state = [State(@"top.adv", @{}, @[ @"-Dfabric.x=1" ], @[]) mutableCopy];
    state[@"advancedArgs"] = @[ @"-ea", @"-Xmx2048m", @"-verbose:gc", @"-ea" ];
    state[@"agents"] = @[ @{
        @"path": @"libs/agent.jar", @"scope": @"plugin", @"sha256": @"", @"size": @1,
        @"options": @"debug=1", @"resolvedPath": @"/tmp/plugin-agent.jar",
    } ];
    state[@"classPathEntries"] = @[ @{
        @"path": @"libs/cp.jar", @"scope": @"plugin", @"sha256": @"", @"size": @1,
        @"resolvedPath": @"/tmp/plugin-cp.jar",
    } ];
    A2PluginMergedLaunch *merged =
        [A2PluginLaunchMerge mergeStates:@[ state ]
                       hostPropertyNames:[NSSet set]
                        hostJVMArguments:@[ @"-javaagent:/tmp/host-agent.jar" ]
                       hostGameArguments:@[]
                     hostClassPathEntries:@[ @"/tmp/host-cp.jar" ]];
    eqInt((NSInteger)merged.advancedJVMArguments.count, 2, @"只接受白名单高级 flag 且去重");
    eqInt((NSInteger)merged.agentArguments.count, 1, @"agent 进入合并");
    eqInt((NSInteger)merged.classPathEntries.count, 1, @"classpath 进入合并");
    ok(HasRejection(merged, @"E_FORBIDDEN_ARG", @"top.adv"), @"-Xmx 在高级参数里仍被拒");
    ok(HasRejection(merged, @"E_DUPLICATE_ADVANCED_ARG", @"top.adv"), @"高级 flag 重复被拒");

    NSArray *jvm = [A2PluginLaunchMerge jvmArgumentsByInjecting:merged
                                                       intoHost:@[ @"-Xmx1g" ]
                                                        enabled:YES];
    eqInt((NSInteger)jvm.count, 5, @"host + -D + 高级 + agent 均在主类之前");
    eqStr(jvm[0], @"-Xmx1g", @"host 参数保持最前");
    eqStr(jvm[1], @"-Dfabric.x=1", @"properties / JVM 先于高级参数");
    eqStr(jvm[2], @"-ea", @"高级参数在 JVM 参数之后");
    eqStr(jvm[4], @"-javaagent:/tmp/plugin-agent.jar=debug=1", @"agent 最后追加");
    NSArray *classpath = [A2PluginLaunchMerge classPathEntriesByInjecting:merged
                                                                 intoHost:@[ @"/tmp/host-cp.jar" ]
                                                                  enabled:YES];
    eqInt((NSInteger)classpath.count, 2, @"classpath host 在前、插件在后");
    eqStr(classpath[1], @"/tmp/plugin-cp.jar", @"classpath 只追加");
    NSArray *off = [A2PluginLaunchMerge jvmArgumentsByInjecting:merged
                                                       intoHost:@[ @"-Xmx1g" ]
                                                        enabled:NO];
    ok([off isEqualToArray:@[ @"-Xmx1g" ]], @"关闭时 JVM argv 逐字不变");

    // host 已有同名 agent / classpath ⇒ 插件条目被拒（host 优先）。
    A2PluginMergedLaunch *dup =
        [A2PluginLaunchMerge mergeStates:@[ @{
            @"pluginId": @"top.dup",
            @"properties": @{},
            @"jvmArgs": @[],
            @"gameArgs": @[],
            @"advancedArgs": @[],
            @"agents": @[ @{ @"path": @"libs/a.jar", @"scope": @"plugin",
                             @"resolvedPath": @"/tmp/host-agent.jar", @"options": @"" } ],
            @"classPathEntries": @[ @{ @"path": @"libs/a.jar", @"scope": @"plugin",
                                      @"resolvedPath": @"/tmp/host-cp.jar" } ],
        } ]
                       hostPropertyNames:[NSSet set]
                        hostJVMArguments:@[ @"-javaagent:/tmp/host-agent.jar" ]
                       hostGameArguments:@[]
                     hostClassPathEntries:@[ @"/tmp/host-cp.jar" ]];
    eqInt((NSInteger)dup.agentArguments.count, 0, @"host agent 同名 ⇒ 插件 agent 被拒");
    eqInt((NSInteger)dup.classPathEntries.count, 0, @"host classpath 同名 ⇒ 插件条目被拒");
}

static void testAdvancedPermissionEligibility(void) {
    printf("\n--- P3c-3：高级 JVM 权限门（必须同时有 launch.args + launch.args.advanced） ---\n");
    A2PluginLaunchStateStore *store = [A2PluginLaunchStateStore new];
    NSMutableDictionary *state = [State(@"top.adv", @{}, @[], @[]) mutableCopy];
    state[@"advancedArgs"] = @[ @"-ea" ];
    [store setState:state forPluginId:@"top.adv"];

    FakeRegistry *okRegistry = [[FakeRegistry alloc] initWithPluginsDirectory:NSTemporaryDirectory()];
    okRegistry.entries = @{ @"top.adv": Entry(@"top.adv", YES,
                                              @[ @"launch.args", @"launch.args.advanced" ]) };
    A2PluginMergedLaunch *okMerged =
        [store mergedLaunchWithRegistry:okRegistry
                      hostPropertyNames:[NSSet set]
                       hostJVMArguments:@[]
                      hostGameArguments:@[]];
    eqInt((NSInteger)okMerged.advancedJVMArguments.count, 1, @"双权限齐备 ⇒ 高级参数生效");

    FakeRegistry *onlyArgs = [[FakeRegistry alloc] initWithPluginsDirectory:NSTemporaryDirectory()];
    onlyArgs.entries = @{ @"top.adv": Entry(@"top.adv", YES, @[ @"launch.args" ]) };
    A2PluginMergedLaunch *denied =
        [store mergedLaunchWithRegistry:onlyArgs
                      hostPropertyNames:[NSSet set]
                       hostJVMArguments:@[]
                      hostGameArguments:@[]];
    eqInt((NSInteger)denied.advancedJVMArguments.count, 0, @"缺 advanced ⇒ 不生效");
    ok(HasRejection(denied, @"E_PERMISSION_REVOKED", @"top.adv"), @"缺 advanced 有权限拒绝记录");
}

#pragma mark - main

/// 回归：guard 回调同步等待时会泵主 RunLoop，用户连点必须只触发一次评估。
/// 放行后到启动链返回前也只允许一次启动。这里只测状态机，不碰 UIKit / VM。
static void testLaunchTapGate(void) {
    printf("\n--- 启动 tap 串行化：3 连点只评估一次 / 放行后只启动一次 ---\n");
    A2LaunchTapGate *gate = [A2LaunchTapGate new];

    NSInteger guardEvaluations = 0;
    for (NSInteger i = 0; i < 3; i++) {
        if ([gate beginGuard]) guardEvaluations++;
    }
    eqInt(guardEvaluations, 1, @"连续 3 次 tap 只产生一次 guard 评估");
    ok(gate.guardInFlight, @"guard 评估期间 guardInFlight=YES");
    ok(![gate beginLaunch], @"guard 评估期间不能开始启动");

    [gate finishGuard];
    ok(!gate.guardInFlight, @"guard 返回后清除 guardInFlight");
    ok([gate beginLaunch], @"allow 后第一次启动被放行");
    ok(gate.launchInFlight, @"启动期间 launchInFlight=YES");
    ok(![gate beginLaunch], @"启动期间第二次启动被忽略");
    ok(![gate beginGuard], @"启动期间 guard 也被忽略");

    [gate finishLaunch];
    ok(!gate.launchInFlight, @"启动链返回后清除 launchInFlight");

    ok([gate beginGuard], @"deny 路径：开始一次 guard");
    [gate finishGuard];
    ok(!gate.guardInFlight && !gate.launchInFlight,
       @"deny 后回到空闲，不会进入启动状态");
}

int main(void) {
    @autoreleasepool {
        printf("=== P3c 插件启动参数：合并 / 快照 / 注入顺序 ===\n");
        testStableOrderAndHostPriority();
        testValidationAndBudgets();
        testBatchLimit();
        testInjectionOrderAndFeatureFlag();
        testStateStoreAndEligibility();
        testLaunchFileResolver();
        testAdvancedAndFileMerge();
        testAdvancedPermissionEligibility();
        testLaunchTapGate();
        printf("\n[plugin_launch_merge_tests] PASS=%d FAIL=%d\n", gPass, gFail);
        return gFail == 0 ? 0 : 1;
    }
}
