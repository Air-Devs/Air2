//
//  plugin_runtime_tests.m
//  Air2 —— tests/Plugin：★P3b JSCore 运行时（真中断 / 能力门 / 生命周期 / 写 API / 隔离）★
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  测什么（直接链接真实实现）：
//    Air2/Core/Plugin/A2PluginManifest.m        ← type:js 的 entry 规则
//    Air2/Core/Plugin/A2PluginJSRuntime.m       ← JSContext / air2.* / 禁用面 / 预算 / 异常隔离
//    Air2/Core/Plugin/A2PluginJSRuntimeManager.m← Phase B 调度 / 多插件互不阻塞
//
//  JavaScriptCore 是 Apple 系统框架：macOS 上真跑；Linux 只做类型检查时
//  本文件仍能编译（运行时用例会标 skip，不会冒充 PASS）。
//

#import <Foundation/Foundation.h>
#import <zlib.h>

#import "A2PluginJSRuntime.h"
#import "A2PluginJSRuntimeManager.h"
#import "A2PluginManifest.h"

static int gPass = 0;
static int gFail = 0;
static NSMutableArray<NSString *> *gRuntimeLogLines = nil;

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
    NSString *g = got ?: @"(nil)";
    NSString *w = want ?: @"(nil)";
    ok([g isEqualToString:w],
       [NSString stringWithFormat:@"%@（得到 %@，期望 %@）", what, g, w]);
}

static NSString *ErrorCode(NSError *error) {
    return error.userInfo[A2PluginErrorCodeKey] ?: @"(无码)";
}

static NSString *TempDirectory(void) {
    NSString *directory = [NSTemporaryDirectory()
                           stringByAppendingPathComponent:
                           [NSString stringWithFormat:@"a2plugin_runtime_%@",
                            NSUUID.UUID.UUIDString]];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    return directory;
}

#pragma mark - P4 测试夹具（game dir / 原始 zip）

static void A2TestAppendU16(NSMutableData *out, uint16_t value) {
    uint8_t bytes[2] = {(uint8_t)(value & 0xFF), (uint8_t)((value >> 8) & 0xFF)};
    [out appendBytes:bytes length:2];
}

static void A2TestAppendU32(NSMutableData *out, uint32_t value) {
    uint8_t bytes[4] = {(uint8_t)(value & 0xFF), (uint8_t)((value >> 8) & 0xFF),
                        (uint8_t)((value >> 16) & 0xFF), (uint8_t)((value >> 24) & 0xFF)};
    [out appendBytes:bytes length:4];
}

@interface A2TestZipEntry : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, strong) NSData *payload;
@property (nonatomic, assign) uint16_t flags;
@property (nonatomic, assign) uint32_t externalAttributes;
@end

@implementation A2TestZipEntry
@end

static NSData *A2TestBuildZip(NSArray<A2TestZipEntry *> *entries) {
    NSMutableData *out = [NSMutableData data];
    NSMutableData *central = [NSMutableData data];
    NSMutableArray<NSNumber *> *offsets = [NSMutableArray array];
    for (A2TestZipEntry *entry in entries) {
        NSData *name = [entry.name dataUsingEncoding:NSUTF8StringEncoding];
        uint32_t offset = (uint32_t)out.length;
        [offsets addObject:@(offset)];
        uint32_t crc = (uint32_t)crc32(0, entry.payload.bytes, (uInt)entry.payload.length);

        A2TestAppendU32(out, 0x04034b50);
        A2TestAppendU16(out, 20);
        A2TestAppendU16(out, entry.flags | 0x0800);
        A2TestAppendU16(out, 0);                     // stored
        A2TestAppendU16(out, 0);
        A2TestAppendU16(out, 0);
        A2TestAppendU32(out, crc);
        A2TestAppendU32(out, (uint32_t)entry.payload.length);
        A2TestAppendU32(out, (uint32_t)entry.payload.length);
        A2TestAppendU16(out, (uint16_t)name.length);
        A2TestAppendU16(out, 0);
        [out appendData:name];
        [out appendData:entry.payload];
    }

    uint32_t centralOffset = (uint32_t)out.length;
    for (NSUInteger i = 0; i < entries.count; i++) {
        A2TestZipEntry *entry = entries[i];
        NSData *name = [entry.name dataUsingEncoding:NSUTF8StringEncoding];
        uint32_t crc = (uint32_t)crc32(0, entry.payload.bytes, (uInt)entry.payload.length);
        A2TestAppendU32(central, 0x02014b50);
        A2TestAppendU16(central, (3u << 8) | 20u);   // Unix
        A2TestAppendU16(central, 20);
        A2TestAppendU16(central, entry.flags | 0x0800);
        A2TestAppendU16(central, 0);
        A2TestAppendU16(central, 0);
        A2TestAppendU16(central, 0);
        A2TestAppendU32(central, crc);
        A2TestAppendU32(central, (uint32_t)entry.payload.length);
        A2TestAppendU32(central, (uint32_t)entry.payload.length);
        A2TestAppendU16(central, (uint16_t)name.length);
        A2TestAppendU16(central, 0);
        A2TestAppendU16(central, 0);
        A2TestAppendU16(central, 0);
        A2TestAppendU16(central, 0);
        A2TestAppendU32(central, entry.externalAttributes);
        A2TestAppendU32(central, offsets[i].unsignedIntValue);
        [central appendData:name];
    }
    [out appendData:central];
    A2TestAppendU32(out, 0x06054b50);
    A2TestAppendU16(out, 0);
    A2TestAppendU16(out, 0);
    A2TestAppendU16(out, (uint16_t)entries.count);
    A2TestAppendU16(out, (uint16_t)entries.count);
    A2TestAppendU32(out, (uint32_t)central.length);
    A2TestAppendU32(out, centralOffset);
    A2TestAppendU16(out, 0);
    return out;
}

static A2TestZipEntry *A2TestZipEntryMake(NSString *name, NSString *text) {
    A2TestZipEntry *entry = [A2TestZipEntry new];
    entry.name = name;
    entry.payload = [text dataUsingEncoding:NSUTF8StringEncoding];
    return entry;
}

static NSString *A2TestMakeGameDirectory(void) {
    NSString *root = TempDirectory();
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:[root stringByAppendingPathComponent:@"config"]
  withIntermediateDirectories:YES attributes:nil error:NULL];
    [fm createDirectoryAtPath:[root stringByAppendingPathComponent:@"mods"]
  withIntermediateDirectories:YES attributes:nil error:NULL];
    [fm createDirectoryAtPath:[root stringByAppendingPathComponent:@"logs"]
  withIntermediateDirectories:YES attributes:nil error:NULL];
    [fm createDirectoryAtPath:[root stringByAppendingPathComponent:@"libraries"]
  withIntermediateDirectories:YES attributes:nil error:NULL];
    [@"fov:70\n" writeToFile:[root stringByAppendingPathComponent:@"options.txt"]
                 atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    [@"key=value\n" writeToFile:[root stringByAppendingPathComponent:@"config/test.cfg"]
                   atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    [@"jar" writeToFile:[root stringByAppendingPathComponent:@"mods/a.jar"]
            atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    [@"secret" writeToFile:[root stringByAppendingPathComponent:@"libraries/hidden.jar"]
               atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    [fm createSymbolicLinkAtPath:[root stringByAppendingPathComponent:@"link"]
             withDestinationPath:@"/etc"
                          error:NULL];
    return root;
}

static A2PluginManifest *ParseManifest(NSDictionary *dictionary, NSError **error) {
    return [A2PluginManifest manifestWithDictionary:dictionary
                                             limits:A2PluginDefaultLimits()
                                              error:error];
}

static NSMutableDictionary *BaseManifest(void) {
    return [@{
        @"formatVersion": @2,
        @"id": @"top.example.runtime",
        @"name": @"运行时测试插件",
        @"version": @"1.0.0",
        @"type": @"js",
        @"air2": @{ @"host": @{ @"apiVersion": @1 } },
        @"platforms": @[ @"ios" ],
        @"entry": @"entry.js",
        @"files": @[],
    } mutableCopy];
}

static A2PluginManifest *ManifestWithPermissions(NSArray<NSString *> *permissions,
                                                 NSString *entry,
                                                 NSString *type) {
    NSMutableDictionary *dictionary = BaseManifest();
    dictionary[@"type"] = type ?: @"js";
    if (entry.length > 0) {
        dictionary[@"entry"] = entry;
    } else {
        [dictionary removeObjectForKey:@"entry"];
    }
    dictionary[@"permissions"] = permissions ?: @[];
    NSError *error = nil;
    A2PluginManifest *manifest = ParseManifest(dictionary, &error);
    if (manifest == nil) {
        printf("[setup] manifest 解析失败：%s\n",
               (error.localizedDescription ?: @"未知原因").UTF8String);
    }
    return manifest;
}

static A2PluginJSRuntime *MakeRuntime(NSString *script,
                                      NSArray<NSString *> *permissions,
                                      NSSet<NSString *> *granted,
                                      id<A2PluginJSRuntimeDataProvider> provider,
                                      NSString **outRoot) {
    NSString *root = TempDirectory();
    [script writeToFile:[root stringByAppendingPathComponent:@"entry.js"]
             atomically:YES
               encoding:NSUTF8StringEncoding
                  error:NULL];
    A2PluginManifest *manifest = ManifestWithPermissions(permissions, @"entry.js", @"js");
    A2PluginJSRuntime *runtime =
        [[A2PluginJSRuntime alloc] initWithPluginId:@"top.example.runtime"
                                      pluginVersion:@"1.0.0"
                                      rootDirectory:root
                                           manifest:manifest
                                 grantedPermissions:granted ?: [NSSet set]
                                           hostInfo:@{
            @"apiVersion": @1,
            @"hostVersion": @"0.1.0",
            @"platform": @"ios",
            @"osVersion": @"18.0",
            @"locale": @"zh-Hans-CN",
            @"nativePluginsSupported": @NO,
            @"uiCapabilities": @{},
        }
                                       dataProvider:provider];
    if (!gRuntimeLogLines) gRuntimeLogLines = [NSMutableArray array];
    runtime.logSink = ^(NSString *line) {
        @synchronized(gRuntimeLogLines) {
            [gRuntimeLogLines addObject:line ?: @""];
        }
    };
    if (outRoot) *outRoot = root;
    return runtime;
}

static A2PluginJSRuntime *MakeNetworkRuntime(NSString *script,
                                            NSArray<NSString *> *permissions,
                                            NSArray<NSString *> *domains,
                                            NSSet<NSString *> *granted,
                                            NSString **outRoot) {
    NSString *root = TempDirectory();
    [script writeToFile:[root stringByAppendingPathComponent:@"entry.js"]
             atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    NSMutableDictionary *dictionary = BaseManifest();
    dictionary[@"permissions"] = permissions ?: @[];
    dictionary[@"network"] = @{ @"domains": domains ?: @[] };
    A2PluginManifest *manifest = ParseManifest(dictionary, NULL);
    A2PluginJSRuntime *runtime =
        [[A2PluginJSRuntime alloc] initWithPluginId:@"top.example.runtime"
                                      pluginVersion:@"1.0.0"
                                      rootDirectory:root
                                           manifest:manifest
                                 grantedPermissions:granted ?: [NSSet set]
                                           hostInfo:@{@"apiVersion": @1, @"hostVersion": @"0.1.0",
                                                      @"platform": @"ios", @"osVersion": @"18.0",
                                                      @"locale": @"zh-Hans-CN",
                                                      @"nativePluginsSupported": @NO,
                                                      @"uiCapabilities": @{}}
                                       dataProvider:nil];
    if (outRoot) *outRoot = root;
    return runtime;
}

static BOOL LogContains(NSString *needle) {
    @synchronized(gRuntimeLogLines) {
        for (NSString *line in gRuntimeLogLines) {
            if ([line containsString:needle]) return YES;
        }
    }
    return NO;
}

/// 在 runtime.queue 上执行并等结果，**同时泵主线程 RunLoop**。
/// JSCore 的执行时限看门狗依赖主 RunLoop 的 timer；单测若用 dispatch_sync 把主线程
/// 完全堵死，偶尔会拖到 ~20s（真机主 RunLoop 一直在跑，不会遇到）。这里保持
/// 「JS 永不进主线程」的边界，只让主线程在等待期间继续跑 RunLoop。
static void RunOnRuntimeQueue(dispatch_queue_t queue, dispatch_block_t block) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(queue, ^{
        @try {
            block();
        } @finally {
            dispatch_semaphore_signal(done);
        }
    });
    while (dispatch_semaphore_wait(done, DISPATCH_TIME_NOW) != 0) {
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode
                               beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
}

static BOOL LoadRuntime(A2PluginJSRuntime *runtime, NSError **error) {
    __block BOOL loaded = NO;
    __block NSError *inner = nil;
    RunOnRuntimeQueue(runtime.queue, ^{
        loaded = [runtime loadWithError:&inner];
    });
    if (error) *error = inner;
    return loaded;
}

static BOOL BootRuntime(A2PluginJSRuntime *runtime, NSError **error) {
    __block BOOL booted = NO;
    __block NSError *inner = nil;
    NSDictionary *info = @{ @"bootId": @"test-boot", @"gameDirToken": NSNull.null,
                            @"versionId": @"1.20.1" };
    RunOnRuntimeQueue(runtime.queue, ^{
        booted = [runtime bootWithInfo:info error:&inner];
    });
    if (error) *error = inner;
    return booted;
}

static id RenderRuntime(A2PluginJSRuntime *runtime, NSError **error) {
    __block id result = nil;
    __block NSError *inner = nil;
    RunOnRuntimeQueue(runtime.queue, ^{
        result = [runtime renderPage:@"test" state:@{} error:&inner];
    });
    if (error) *error = inner;
    return result;
}

static NSDictionary *RenderJSON(A2PluginJSRuntime *runtime, NSError **error) {
    id result = RenderRuntime(runtime, error);
    if (![result isKindOfClass:NSString.class]) return nil;
    NSData *data = [(NSString *)result dataUsingEncoding:NSUTF8StringEncoding];
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    return [json isKindOfClass:NSDictionary.class] ? (NSDictionary *)json : nil;
}

static BOOL WaitUntil(BOOL (^condition)(void), NSTimeInterval timeout) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (!condition() && deadline.timeIntervalSinceNow > 0) {
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode
                               beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    return condition();
}

#pragma mark - 数据源 / 描述符

@interface A2TestRuntimeDataProvider : NSObject <A2PluginJSRuntimeDataProvider>
@end

@implementation A2TestRuntimeDataProvider

- (NSArray<NSDictionary<NSString *, id> *> *)a2_versionList {
    return @[ @{
        @"id": @"1.20.1",
        @"name": @"1.20.1",
        @"versionId": @"1.20.1",
        @"loader": @"Fabric 0.15.0",
        @"lastPlayedAt": NSNull.null,
        @"isCurrent": @YES,
    } ];
}

- (nullable NSDictionary<NSString *, id> *)a2_currentVersion {
    return [self a2_versionList].firstObject;
}

- (NSArray<NSDictionary<NSString *, id> *> *)a2_instanceList {
    return @[ @{
        @"id": @"1.20.1",
        @"name": @"1.20.1",
        @"versionId": @"1.20.1",
        @"loader": @"Fabric 0.15.0",
        @"lastPlayedAt": NSNull.null,
    } ];
}

- (nullable NSDictionary<NSString *, id> *)a2_instanceWithId:(NSString *)instanceId {
    for (NSDictionary *item in [self a2_instanceList]) {
        if ([item[@"id"] isEqualToString:instanceId]) return item;
    }
    return nil;
}

@end

@interface A2TestRuntimeSource : NSObject <A2PluginJSRuntimePluginSource>
@property (nonatomic, copy) NSArray<A2PluginJSRuntimeDescriptor *> *descriptors;
@end

@implementation A2TestRuntimeSource
- (NSArray<A2PluginJSRuntimeDescriptor *> *)descriptorsForEnabledJSPlugins {
    return self.descriptors ?: @[];
}
@end

#pragma mark - ① manifest entry

static void testManifestEntryRules(void) {
    printf("\n--- type:js 的 entry 必须是包内 .js ---\n");
    NSError *error = nil;
    A2PluginManifest *manifest = ManifestWithPermissions(@[], @"entry.js", @"js");
    ok(manifest != nil, @"entry.js 可以通过 manifest 校验");

    manifest = ManifestWithPermissions(@[], @"lib/main.js", @"js");
    ok(manifest != nil, @"子目录 lib/main.js 可以通过（包内相对路径）");

    error = nil;
    manifest = ParseManifest(({
        NSMutableDictionary *d = BaseManifest();
        d[@"entry"] = @"entry.html";
        d;
    }), &error);
    ok(manifest == nil && [ErrorCode(error) isEqualToString:@"E_FIELD"],
       @"type:js 用 entry.html 被拒（E_FIELD）");

    error = nil;
    manifest = ParseManifest(({
        NSMutableDictionary *d = BaseManifest();
        d[@"entry"] = @"../entry.js";
        d;
    }), &error);
    ok(manifest == nil && [ErrorCode(error) isEqualToString:@"E_PATH"],
       @"type:js 的 .. 入口被拒（E_PATH）");

    error = nil;
    manifest = ParseManifest(({
        NSMutableDictionary *d = BaseManifest();
        d[@"entry"] = @"/etc/passwd";
        d;
    }), &error);
    ok(manifest == nil && [ErrorCode(error) isEqualToString:@"E_PATH"],
       @"type:js 的绝对路径入口被拒（E_PATH）");

    error = nil;
    manifest = ParseManifest(({
        NSMutableDictionary *d = BaseManifest();
        d[@"entry"] = @"https://example.com/entry.js";
        d;
    }), &error);
    ok(manifest == nil, @"type:js 的远程 URL 入口被拒");

    error = nil;
    manifest = ParseManifest(({
        NSMutableDictionary *d = BaseManifest();
        d[@"entry"] = @"manifest.json";
        d;
    }), &error);
    ok(manifest == nil && [ErrorCode(error) isEqualToString:@"E_FIELD"],
       @"type:js 不能把 manifest.json 当入口");

    NSMutableDictionary *html = BaseManifest();
    html[@"type"] = @"html";
    html[@"entry"] = @"html/index.html";
    error = nil;
    ok(ParseManifest(html, &error) != nil, @"type:html 的 html/index.html 仍然通过");

    NSMutableDictionary *json = BaseManifest();
    json[@"type"] = @"json";
    [json removeObjectForKey:@"entry"];
    error = nil;
    ok(ParseManifest(json, &error) != nil, @"type:json 无 entry 仍然通过");
}

#pragma mark - ② 能力门

static void testPermissionGates(void) {
    printf("\n--- 未授权能力不存在，授权后才有对应对象 ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 当前工具链没有 JavaScriptCore，跳过运行时能力门\n");
        return;
    }

    NSString *script =
        @"definePlugin({\n"
        @"  render: function () {\n"
        @"    return JSON.stringify({\n"
        @"      host: typeof air2.host, log: typeof air2.log, storage: typeof air2.storage,\n"
        @"      crypto: typeof air2.crypto, paths: typeof air2.paths,\n"
        @"      files: typeof air2.files, instance: typeof air2.instance,\n"
        @"      version: typeof air2.version, launch: typeof air2.launch,\n"
        @"      writeGame: typeof air2.files.writeGame,\n"
        @"      uiRegister: typeof air2.ui.register,\n"
        @"      hostFrozen: Object.isFrozen(air2.host),\n"
        @"      air2Frozen: Object.isFrozen(air2),\n"
        @"      hostWrite: (function () {\n"
        @"        try { (function () { 'use strict'; air2.host.apiVersion = 2; })(); return 'allowed'; }\n"
        @"        catch (e) { return (e instanceof TypeError) ? 'typeerror' : 'other'; }\n"
        @"      })()\n"
        @"    });\n"
        @"  }\n"
        @"});\n";
    A2PluginJSRuntime *runtime = MakeRuntime(script,
                                             @[ @"version.decorate" ],
                                             [NSSet setWithObject:@"version.decorate"],
                                             nil, NULL);
    NSError *error = nil;
    ok(LoadRuntime(runtime, &error), @"无 launch 权限的插件可以载入");
    NSDictionary *json = RenderJSON(runtime, &error);
    ok(json != nil, @"render 返回可解析 JSON");
    ok([json[@"version"] isEqualToString:@"object"], @"version.decorate ⇒ air2.version 是 object");
    ok([json[@"launch"] isEqualToString:@"undefined"], @"无 launch.* ⇒ air2.launch 是 undefined");
    ok([json[@"writeGame"] isEqualToString:@"undefined"], @"air2.files.writeGame 不存在");
    ok([json[@"uiRegister"] isEqualToString:@"undefined"], @"无 ui.contribute ⇒ ui.register 不存在");
    ok([json[@"host"] isEqualToString:@"object"], @"air2.host 始终存在");
    ok([json[@"hostFrozen"] boolValue], @"air2.host 被冻结（只读视图）");
    ok([json[@"air2Frozen"] boolValue], @"air2 被冻结");
    ok([json[@"hostWrite"] isEqualToString:@"typeerror"], @"写 air2.host 抛 TypeError");

    A2PluginJSRuntime *launchRuntime = MakeRuntime(script,
                                                   @[ @"launch.args", @"version.patch" ],
                                                   [NSSet setWithArray:@[ @"launch.args",
                                                                          @"version.patch" ]],
                                                   [[A2TestRuntimeDataProvider alloc] init],
                                                   NULL);
    error = nil;
    ok(LoadRuntime(launchRuntime, &error), @"有 launch.args 的插件可以载入");
    NSDictionary *launchJSON = RenderJSON(launchRuntime, &error);
    ok([launchJSON[@"launch"] isEqualToString:@"object"], @"launch.args ⇒ air2.launch 是 object");
    ok([launchJSON[@"version"] isEqualToString:@"object"], @"version.patch ⇒ air2.version 是 object");
}

static void testReadOnlyMetadata(void) {
    printf("\n--- 启动参数 / 版本 / 实例的最小只读面 ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 没有 JavaScriptCore\n");
        return;
    }

    NSString *script =
        @"definePlugin({\n"
        @"  render: function () {\n"
        @"    return JSON.stringify({\n"
        @"      versions: air2.version.list().length,\n"
        @"      current: air2.version.current().id,\n"
        @"      one: air2.version.get('1.20.1').loader,\n"
        @"      instances: air2.instance.list().length,\n"
        @"      instance: air2.instance.get('1.20.1').name,\n"
        @"      granted: air2.launch.isGranted('launch.args'),\n"
        @"      state: air2.launch.getState(),\n"
        @"      addArg: typeof air2.launch.addArg,\n"
        @"      setProperty: typeof air2.launch.setProperty,\n"
        @"      addGameArg: typeof air2.launch.addGameArg\n"
        @"    });\n"
        @"  }\n"
        @"});\n";
    A2PluginJSRuntime *runtime = MakeRuntime(script,
                                             @[ @"launch.args", @"version.decorate" ],
                                             [NSSet setWithArray:@[ @"launch.args",
                                                                    @"version.decorate" ]],
                                             [[A2TestRuntimeDataProvider alloc] init],
                                             NULL);
    NSError *error = nil;
    ok(LoadRuntime(runtime, &error), @"只读元数据插件载入");
    NSDictionary *json = RenderJSON(runtime, &error);
    ok(json != nil, @"只读元数据 render 返回 JSON");
    eqInt([json[@"versions"] integerValue], 1, @"version.list 返回数据源快照");
    ok([json[@"current"] isEqualToString:@"1.20.1"], @"version.current 返回当前版本");
    ok([json[@"one"] isEqualToString:@"Fabric 0.15.0"], @"version.get 返回加载器信息");
    eqInt([json[@"instances"] integerValue], 1, @"instance.list 返回实例元数据");
    ok([json[@"instance"] isEqualToString:@"1.20.1"], @"instance.get 返回实例");
    ok([json[@"granted"] boolValue], @"launch.isGranted 读的是实际授权集");
    ok([json[@"addArg"] isEqualToString:@"function"],
       @"launch.args ⇒ addArg 按权限注入");
    ok([json[@"setProperty"] isEqualToString:@"undefined"],
       @"没有 launch.properties ⇒ setProperty 不存在");
    ok([json[@"addGameArg"] isEqualToString:@"undefined"],
       @"没有 launch.gameArgs ⇒ addGameArg 不存在");
    NSDictionary *state = json[@"state"];
    ok([state[@"permissions"] containsObject:@"launch.args"], @"launch.state 返回授权只读信息");
    ok(state[@"pending"] != nil, @"launch.state 带 pending 写入口快照");
}

#pragma mark - ③ 禁用面

static void testDisabledGlobals(void) {
    printf("\n--- eval / Function / WebAssembly / fetch / require / DOM 被移除 ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 没有 JavaScriptCore\n");
        return;
    }

    NSString *script =
        @"definePlugin({\n"
        @"  render: function () {\n"
        @"    var out = {\n"
        @"      eval: typeof eval, Function: typeof Function,\n"
        @"      WebAssembly: typeof WebAssembly, fetch: typeof fetch,\n"
        @"      require: typeof require, window: typeof window,\n"
        @"      document: typeof document, process: typeof process,\n"
        @"      XMLHttpRequest: typeof XMLHttpRequest, setTimeout: typeof setTimeout\n"
        @"    };\n"
        @"    try { new (function () {}).constructor('return 1')(); out.ctor = 'allowed'; }\n"
        @"    catch (e) { out.ctor = (e instanceof TypeError) ? 'typeerror' : 'other'; }\n"
        @"    try { ({}).constructor.constructor('return 1')(); out.objectCtor = 'allowed'; }\n"
        @"    catch (e) { out.objectCtor = (e instanceof TypeError) ? 'typeerror' : 'other'; }\n"
        @"    return JSON.stringify(out);\n"
        @"  }\n"
        @"});\n";
    A2PluginJSRuntime *runtime = MakeRuntime(script, @[], [NSSet set], nil, NULL);
    NSError *error = nil;
    ok(LoadRuntime(runtime, &error), @"禁用面插件载入");
    NSDictionary *json = RenderJSON(runtime, &error);
    ok(json != nil, @"禁用面 render 返回 JSON");
    NSArray<NSString *> *names = @[ @"eval", @"Function", @"WebAssembly", @"fetch",
                                    @"require", @"window", @"document", @"process",
                                    @"XMLHttpRequest", @"setTimeout" ];
    for (NSString *name in names) {
        ok([json[name] isEqualToString:@"undefined"],
           [NSString stringWithFormat:@"typeof %@ === undefined", name]);
    }
    ok([json[@"ctor"] isEqualToString:@"typeerror"], @"函数构造器被换成抛 TypeError 的桩");
    ok([json[@"objectCtor"] isEqualToString:@"typeerror"],
       @"经 Object.constructor 也拿不到 Function 构造器");
}

#pragma mark - ④ 生命周期

static void testLifecycleOrder(void) {
    printf("\n--- onLoad → onBoot 顺序 / 串行队列 ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 没有 JavaScriptCore\n");
        return;
    }

    NSString *script =
        @"globalThis.__a2order = [];\n"
        @"definePlugin({\n"
        @"  onLoad: function () { __a2order.push('load'); },\n"
        @"  onBoot: function (boot) { __a2order.push('boot'); __a2order.push(typeof boot.bootId); },\n"
        @"  render: function () { return __a2order.join(','); }\n"
        @"});\n";
    A2PluginJSRuntime *runtime = MakeRuntime(script, @[], [NSSet set], nil, NULL);
    NSError *error = nil;
    ok(LoadRuntime(runtime, &error), @"生命周期插件载入");
    ok(!runtime.isBooted, @"load 只执行 entry，不提前跑 onBoot");
    ok(BootRuntime(runtime, &error), @"onLoad/onBoot 成功");
    ok(runtime.isBooted, @"boot 后 isBooted=YES");
    id order = RenderRuntime(runtime, &error);
    ok([order isEqualToString:@"load,boot,string"], @"顺序为 onLoad → onBoot（bootId 已注入）");

    // 重复 boot 幂等：不会第二次跑 onLoad/onBoot。
    ok(BootRuntime(runtime, &error), @"重复 boot 仍然返回 YES");
    id orderAgain = RenderRuntime(runtime, &error);
    ok([orderAgain isEqualToString:@"load,boot,string"], @"重复 boot 不会重复执行生命周期");
}

#pragma mark - ⑤ 异常 / 超时

static void testExceptionIsolation(void) {
    printf("\n--- 插件异常不拖垮宿主；同一回调连续 3 次才停用 ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 没有 JavaScriptCore\n");
        return;
    }

    NSString *script =
        @"definePlugin({\n"
        @"  onLoad: function () { throw new Error('boom-from-plugin'); },\n"
        @"  render: function () { return 'never'; }\n"
        @"});\n";
    A2PluginJSRuntime *runtime = MakeRuntime(script, @[], [NSSet set], nil, NULL);
    NSError *error = nil;
    ok(LoadRuntime(runtime, &error), @"抛异常的插件仍能完成 entry 载入");
    error = nil;
    ok(!BootRuntime(runtime, &error), @"onLoad 抛异常 ⇒ boot 返回 NO");
    ok([ErrorCode(error) isEqualToString:@"E_PLUGIN_EXCEPTION"],
       @"异常码为 E_PLUGIN_EXCEPTION");
    ok(runtime.isLoaded && !runtime.isBooted, @"异常后实例仍存在，宿主未被拖垮");
    eqInt((NSInteger)runtime.exceptionCount, 1, @"异常计数 +1");
    ok(LogContains(@"plugin=top.example.runtime callback=onLoad"),
       @"诊断日志带 pluginId + callback（崩溃归因最小判据）");

    NSError *again = nil;
    (void)[runtime invokeCallbackNamed:@"onLoad" arguments:@[] result:NULL error:&again];
    (void)[runtime invokeCallbackNamed:@"onLoad" arguments:@[] result:NULL error:&again];
    ok(runtime.isCrashDisabled, @"同一回调连续 3 次异常后停用该实例");
    eqInt((NSInteger)runtime.exceptionCount, 3, @"三次异常都记入诊断");

    NSString *bootThrow =
        @"definePlugin({ onLoad: function () {}, onBoot: function () { throw new Error('boot'); } });\n";
    A2PluginJSRuntime *other = MakeRuntime(bootThrow, @[], [NSSet set], nil, NULL);
    error = nil;
    ok(LoadRuntime(other, &error), @"onBoot 抛异常的插件载入成功");
    ok(!BootRuntime(other, &error), @"onBoot 抛异常 ⇒ boot 返回 NO");
    ok([ErrorCode(error) isEqualToString:@"E_PLUGIN_EXCEPTION"], @"onBoot 异常码正确");
}

static void testTimeoutBudget(void) {
    printf("\n--- 软预算 / 硬超时（不阻塞主线程） ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 没有 JavaScriptCore\n");
        return;
    }

    NSString *slowSoft =
        @"definePlugin({\n"
        @"  onLoad: function () {\n"
        @"    var start = Date.now();\n"
        @"    while (Date.now() - start < 260) {}\n"
        @"  },\n"
        @"  onBoot: function () {}\n"
        @"});\n";
    A2PluginJSRuntime *softRuntime = MakeRuntime(slowSoft, @[], [NSSet set], nil, NULL);
    NSError *error = nil;
    ok(LoadRuntime(softRuntime, &error), @"软预算插件载入");
    ok(BootRuntime(softRuntime, &error), @"260ms < 2s：软预算不阻止 onBoot");
    ok(softRuntime.budgetViolationCount >= 1, @"超过 200ms 记一次 plugin-budget");

    NSString *slowHard =
        @"definePlugin({\n"
        @"  onBoot: function () {\n"
        @"    var start = Date.now();\n"
        @"    while (Date.now() - start < 2300) {}\n"
        @"  }\n"
        @"});\n";
    A2PluginJSRuntime *hardRuntime = MakeRuntime(slowHard, @[], [NSSet set], nil, NULL);
    error = nil;
    ok(LoadRuntime(hardRuntime, &error), @"硬超时插件载入");
    error = nil;
    ok(!BootRuntime(hardRuntime, &error), @"onBoot 超过 2s ⇒ boot 返回 NO");
    ok([ErrorCode(error) isEqualToString:@"E_TIMEOUT"], @"超时码为 E_TIMEOUT");
    ok(hardRuntime.timeoutCount >= 1, @"超时计数 +1");
    ok(hardRuntime.lastDurationMilliseconds >= 2000.0, @"诊断记录真实耗时");
    ok(LogContains(@"plugin-timeout top.example.runtime 回调 onBoot"),
       @"超时日志带 pluginId + callback");
}

static void testTrueInterruptAndRecovery(void) {
    printf("\n--- JSCore 真中断：死循环不会永久占住插件队列 ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 没有 JavaScriptCore\n");
        return;
    }
    ok(A2PluginJSExecutionInterruptAvailable(),
       @"当前 JavaScriptCore 提供执行时限中断 API");

    NSString *script =
        @"definePlugin({\n"
        @"  onLoad: function () { while (true) {} },\n"
        @"  onBoot: function () {},\n"
        @"  render: function () { return 'recovered-after-interrupt'; }\n"
        @"});\n";
    A2PluginJSRuntime *runtime = MakeRuntime(script, @[], [NSSet set], nil, NULL);
    NSError *error = nil;
    ok(LoadRuntime(runtime, &error), @"含死循环 onLoad 的插件仍能完成 entry 载入");

    NSDate *started = [NSDate date];
    error = nil;
    ok(!BootRuntime(runtime, &error), @"死循环 onLoad 被硬超时中断，boot 返回 NO");
    NSTimeInterval elapsed = -[started timeIntervalSinceNow];
    ok([ErrorCode(error) isEqualToString:@"E_TIMEOUT"], @"死循环返回 E_TIMEOUT");
    ok(elapsed >= 1.5 && elapsed < 4.5,
       [NSString stringWithFormat:@"死循环在硬超时附近返回（耗时 %.2fs）", elapsed]);
    ok(runtime.timeoutCount >= 1, @"真中断计入 timeoutCount");

    error = nil;
    id recovered = RenderRuntime(runtime, &error);
    ok([recovered isEqualToString:@"recovered-after-interrupt"],
       @"中断后同一个 JSContext 仍能执行 render（队列没有被永久占住）");

    NSString *entryLoop =
        @"var i = 0;\n"
        @"while (true) { i++; }\n";
    A2PluginJSRuntime *entryRuntime = MakeRuntime(entryLoop, @[], [NSSet set], nil, NULL);
    started = [NSDate date];
    error = nil;
    ok(!LoadRuntime(entryRuntime, &error), @"entry 顶层死循环也被执行时限中断");
    elapsed = -[started timeIntervalSinceNow];
    ok([ErrorCode(error) isEqualToString:@"E_TIMEOUT"], @"entry 死循环返回 E_TIMEOUT");
    ok(elapsed < 4.5, [NSString stringWithFormat:@"entry 死循环未卡死（耗时 %.2fs）", elapsed]);
    ok(!entryRuntime.isLoaded, @"entry 超时后不会留下半初始化实例");
}

static void testWriteAPIs(void) {
    printf("\n--- 受权限门控的启动参数写入 / 上限 / 禁止项 ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 没有 JavaScriptCore\n");
        return;
    }

    NSString *script =
        @"definePlugin({\n"
        @"  render: function () {\n"
        @"    function attempt(fn) {\n"
        @"      try { fn(); return 'ok'; }\n"
        @"      catch (e) { return e.code || 'no-code'; }\n"
        @"    }\n"
        @"    var out = {\n"
        @"      setProperty: typeof air2.launch.setProperty,\n"
        @"      addArg: typeof air2.launch.addArg,\n"
        @"      addGameArg: typeof air2.launch.addGameArg\n"
        @"    };\n"
        @"    out.prop = attempt(function () { air2.launch.setProperty('fabric.demo', '1'); });\n"
        @"    out.arg = attempt(function () { air2.launch.addArg('-Ddemo.arg=1'); });\n"
        @"    out.memoryArg = attempt(function () { air2.launch.addArg('-Xmx1G'); });\n"
        @"    out.game = attempt(function () { air2.launch.addGameArg('--server=example.com'); });\n"
        @"    out.badPrefix = attempt(function () { air2.launch.setProperty('java.class.path', 'x'); });\n"
        @"    out.badValue = attempt(function () {\n"
        @"      air2.launch.setProperty('fabric.big', new Array(2100).join('x'));\n"
        @"    });\n"
        @"    out.newlineArg = attempt(function () {\n"
        @"      air2.launch.addArg('-Dfoo=bar\\n--username=steve');\n"
        @"    });\n"
        @"    out.protectedArg = attempt(function () { air2.launch.addArg('--username=steve'); });\n"
        @"    out.mcHost = attempt(function () {\n"
        @"      air2.launch.addArg('-Dminecraft.api.auth.host=evil.example');\n"
        @"    });\n"
        @"    out.tooMany = 'not-run';\n"
        @"    out.tooMany = attempt(function () {\n"
        @"      for (var i = 0; i < 70; i++) air2.launch.addGameArg('--server=s' + i);\n"
        @"    });\n"
        @"    out.state = air2.launch.getState();\n"
        @"    return JSON.stringify(out);\n"
        @"  }\n"
        @"});\n";
    A2PluginJSRuntime *runtime = MakeRuntime(script,
                                             @[ @"launch.properties", @"launch.args", @"launch.gameArgs" ],
                                             [NSSet setWithArray:@[ @"launch.properties",
                                                                    @"launch.args",
                                                                    @"launch.gameArgs" ]],
                                             nil, NULL);
    __block NSUInteger published = 0;
    runtime.launchStateSink = ^(NSDictionary<NSString *, id> *state) {
        if (state[@"properties"] != nil) published++;
    };

    NSError *error = nil;
    ok(LoadRuntime(runtime, &error), @"有启动写入权限的插件载入");
    NSDictionary *json = RenderJSON(runtime, &error);
    ok(json != nil, @"写入测试 render 返回 JSON");
    eqInt([json[@"setProperty"] isEqualToString:@"function"] ? 1 : 0, 1,
          @"launch.properties ⇒ setProperty 注入");
    eqInt([json[@"addArg"] isEqualToString:@"function"] ? 1 : 0, 1,
          @"launch.args ⇒ addArg 注入");
    eqInt([json[@"addGameArg"] isEqualToString:@"function"] ? 1 : 0, 1,
          @"launch.gameArgs ⇒ addGameArg 注入");
    ok([json[@"prop"] isEqualToString:@"ok"], @"合法属性写入成功");
    ok([json[@"arg"] isEqualToString:@"ok"], @"合法 JVM 参数写入成功");
    ok([json[@"memoryArg"] isEqualToString:@"E_FORBIDDEN_ARG"],
       @"普通 addArg 的裸 -Xmx 被拒（高级参数走独立权限）");
    ok([json[@"game"] isEqualToString:@"ok"], @"合法游戏参数写入成功");
    ok([json[@"badPrefix"] isEqualToString:@"E_FORBIDDEN_ARG"],
       @"属性前缀不在白名单 ⇒ E_FORBIDDEN_ARG");
    ok([json[@"badValue"] isEqualToString:@"E_BUDGET"], @"属性值超 2 KB ⇒ E_BUDGET");
    ok([json[@"newlineArg"] isEqualToString:@"E_INVALID_ARG"],
       @"参数含换行 ⇒ E_INVALID_ARG（不能注入第二条命令）");
    ok([json[@"protectedArg"] isEqualToString:@"E_FORBIDDEN_ARG"],
       @"--username 等受保护参数永远拒绝");
    ok([json[@"mcHost"] isEqualToString:@"E_FORBIDDEN_ARG"],
       @"-Dminecraft.api.*.host 永远拒绝");
    ok([json[@"tooMany"] isEqualToString:@"E_BUDGET"], @"游戏参数超过 64 条 ⇒ E_BUDGET");
    eqInt((NSInteger)published, 66,
          @"每次成功写入都通知启动链（3 次 + 游戏参数循环 63 次；失败项不通知）");

    NSDictionary *pending = runtime.pendingLaunchState;
    ok([pending[@"properties"][@"fabric.demo"] isEqualToString:@"1"], @"快照里有合法属性");
    eqInt((NSInteger)[pending[@"jvmArgs"] count], 1, @"快照里只有合法的 1 条 JVM 参数");
    eqInt((NSInteger)[pending[@"gameArgs"] count], 64, @"游戏参数被截在 64 条");

    A2PluginJSRuntime *propOnly = MakeRuntime(
        @"definePlugin({ render: function () { return JSON.stringify({"
        @" setProperty: typeof air2.launch.setProperty, addArg: typeof air2.launch.addArg,"
        @" addGameArg: typeof air2.launch.addGameArg }); } });\n",
        @[ @"launch.properties" ],
        [NSSet setWithObject:@"launch.properties"], nil, NULL);
    error = nil;
    ok(LoadRuntime(propOnly, &error), @"只申请 launch.properties 的插件载入");
    NSDictionary *shape = RenderJSON(propOnly, &error);
    ok([shape[@"setProperty"] isEqualToString:@"function"], @"只有 launch.properties 时 setProperty 存在");
    ok([shape[@"addArg"] isEqualToString:@"undefined"], @"没有 launch.args 时 addArg 不存在");
    ok([shape[@"addGameArg"] isEqualToString:@"undefined"],
       @"没有 launch.gameArgs 时 addGameArg 不存在");
}

static void testAdvancedLaunchAPIs(void) {
    printf("\n--- P3c-3：addAdvancedArg / addAgent / addClassPathEntry 权限与白名单 ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 没有 JavaScriptCore\n");
        return;
    }
    NSString *script =
        @"definePlugin({\n"
        @"  render: function () {\n"
        @"    var out = { adv: typeof air2.launch.addAdvancedArg,\n"
        @"                agentApi: typeof air2.launch.addAgent,\n"
        @"                cpApi: typeof air2.launch.addClassPathEntry };\n"
        @"    try { air2.launch.addAdvancedArg('-ea'); out.ea = 'ok'; }\n"
        @"    catch (e) { out.ea = e.code; }\n"
        @"    try { air2.launch.addAdvancedArg('-Xmx2048m'); out.mx = 'ok'; }\n"
        @"    catch (e) { out.mx = e.code; }\n"
        @"    try { air2.launch.addArg('-ea'); out.plain = 'ok'; }\n"
        @"    catch (e) { out.plain = e.code; }\n"
        @"    try { air2.launch.addAgent('plugin:missing.jar', ''); out.agent = 'ok'; }\n"
        @"    catch (e) { out.agent = e.code; }\n"
        @"    try { air2.launch.addClassPathEntry('game:mods/game.jar'); out.cp = 'ok'; }\n"
        @"    catch (e) { out.cp = e.code; }\n"
        @"    return JSON.stringify(out);\n"
        @"  }\n"
        @"});\n";
    NSSet *granted = [NSSet setWithArray:@[ @"launch.args", @"launch.args.advanced",
                                            @"java.agent", @"launch.classpath" ]];
    A2PluginJSRuntime *runtime = MakeRuntime(script,
                                             @[ @"launch.args", @"launch.args.advanced",
                                                @"java.agent", @"launch.classpath" ],
                                             granted, nil, NULL);
    NSError *error = nil;
    ok(LoadRuntime(runtime, &error), @"高级启动参数插件载入");
    NSDictionary *json = RenderJSON(runtime, &error);
    ok([json[@"adv"] isEqualToString:@"function"], @"双权限 ⇒ addAdvancedArg 注入");
    ok([json[@"agentApi"] isEqualToString:@"function"], @"java.agent ⇒ addAgent 注入");
    ok([json[@"cpApi"] isEqualToString:@"function"], @"launch.classpath ⇒ addClassPathEntry 注入");
    ok([json[@"ea"] isEqualToString:@"ok"], @"白名单高级 flag 写入成功");
    ok([json[@"mx"] isEqualToString:@"E_FORBIDDEN_ARG"], @"-Xmx 在高级参数里仍被拒");
    ok([json[@"plain"] isEqualToString:@"E_FORBIDDEN_ARG"], @"普通 addArg 仍只接受 -D");
    ok(![json[@"agent"] isEqualToString:@"ok"], @"agent 文件缺失 ⇒ 拒绝（不是静默成功）");
    ok([json[@"cp"] isEqualToString:@"ok"], @"game: classpath 条目写入成功");
    NSDictionary *pending = runtime.pendingLaunchState;
    eqInt((NSInteger)[pending[@"advancedArgs"] count], 1, @"快照里有 1 条高级 flag");
    eqInt((NSInteger)[pending[@"classPathEntries"] count], 1, @"快照里有 1 条 game classpath");
}

static void testToastSink(void) {
    printf("\n--- air2.ui.toast 走宿主出口，不碰主线程 ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 没有 JavaScriptCore\n");
        return;
    }
    NSString *script =
        @"definePlugin({\n"
        @"  render: function () {\n"
        @"    var out = {};\n"
        @"    try { air2.ui.toast('你好\\n插件'); out.ok = 'ok'; }\n"
        @"    catch (e) { out.ok = e.code; }\n"
        @"    try { air2.ui.toast(new Array(600).join('x')); out.big = 'ok'; }\n"
        @"    catch (e) { out.big = e.code; }\n"
        @"    return JSON.stringify(out);\n"
        @"  }\n"
        @"});\n";
    A2PluginJSRuntime *runtime = MakeRuntime(script, @[], [NSSet set], nil, NULL);
    __block NSString *toast = nil;
    runtime.toastSink = ^(NSString *message) { toast = [message copy]; };
    NSError *error = nil;
    ok(LoadRuntime(runtime, &error), @"toast 插件载入");
    NSDictionary *json = RenderJSON(runtime, &error);
    ok([json[@"ok"] isEqualToString:@"ok"], @"合法 toast 调用成功");
    ok([json[@"big"] isEqualToString:@"E_BUDGET"], @"超长 toast ⇒ E_BUDGET");
    ok([toast isEqualToString:@"你好 插件"], @"toastSink 收到归一化后的文案");
}

static void testSettingsProvider(void) {
    printf("\n--- air2.settings.get 读宿主保存的 settings.section 开关 ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 没有 JavaScriptCore\n");
        return;
    }
    NSString *script =
        @"definePlugin({\n"
        @"  render: function () {\n"
        @"    return JSON.stringify({\n"
        @"      debug: air2.settings.get('debug'),\n"
        @"      missing: air2.settings.get('missing'),\n"
        @"      bad: (function () { try { air2.settings.get(''); return 'ok'; }\n"
        @"                           catch (e) { return e.code; } })()\n"
        @"    });\n"
        @"  }\n"
        @"});\n";
    A2PluginJSRuntime *runtime = MakeRuntime(script, @[], [NSSet set], nil, NULL);
    __block NSString *seenPluginId = nil;
    runtime.settingsValueProvider = ^id(NSString *pluginId, NSString *key) {
        seenPluginId = [pluginId copy];
        if ([key isEqualToString:@"debug"]) return @YES;
        return nil;
    };
    NSError *error = nil;
    ok(LoadRuntime(runtime, &error), @"settings 插件载入");
    NSDictionary *json = RenderJSON(runtime, &error);
    ok([json[@"debug"] boolValue], @"settings.get 读到宿主保存的 true");
    ok(json[@"missing"] == NSNull.null || [json[@"missing"] isEqual:NSNull.null],
       @"未保存过的键返回 null");
    ok([json[@"bad"] isEqualToString:@"E_INVALID_ARG"], @"空 key ⇒ E_INVALID_ARG");
    ok([seenPluginId isEqualToString:@"top.example.runtime"], @"provider 收到本插件 id（不能跨插件读）");
}

#pragma mark - ⑥ Phase B 调度

static void testManagerPhaseB(void) {
    printf("\n--- Phase B：首帧后统一启动；坏插件不影响好插件 ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 没有 JavaScriptCore\n");
        return;
    }

    NSString *goodScript =
        @"globalThis.__a2order = [];\n"
        @"definePlugin({\n"
        @"  onLoad: function () { __a2order.push('load'); },\n"
        @"  onBoot: function () { __a2order.push('boot'); },\n"
        @"  render: function () { return __a2order.join(','); }\n"
        @"});\n";
    NSString *badScript =
        @"definePlugin({ onLoad: function () { throw new Error('bad-plugin'); } });\n";
    NSString *spinScript =
        @"definePlugin({ onLoad: function () { while (true) {} } });\n";

    NSString *goodRoot = nil;
    NSString *badRoot = nil;
    NSString *spinRoot = nil;
    A2PluginJSRuntimeDescriptor *goodDescriptor = ({
        NSString *root = TempDirectory();
        [goodScript writeToFile:[root stringByAppendingPathComponent:@"entry.js"]
                     atomically:YES
                       encoding:NSUTF8StringEncoding
                          error:NULL];
        goodRoot = root;
        [[A2PluginJSRuntimeDescriptor alloc]
         initWithPluginId:@"top.example.good"
           pluginVersion:@"1.0.0"
           rootDirectory:root
                manifest:ManifestWithPermissions(@[], @"entry.js", @"js")
      grantedPermissions:[NSSet set]];
    });
    A2PluginJSRuntimeDescriptor *badDescriptor = ({
        NSString *root = TempDirectory();
        [badScript writeToFile:[root stringByAppendingPathComponent:@"entry.js"]
                    atomically:YES
                      encoding:NSUTF8StringEncoding
                         error:NULL];
        badRoot = root;
        [[A2PluginJSRuntimeDescriptor alloc]
         initWithPluginId:@"top.example.bad"
           pluginVersion:@"1.0.0"
           rootDirectory:root
                manifest:ManifestWithPermissions(@[], @"entry.js", @"js")
      grantedPermissions:[NSSet set]];
    });
    A2PluginJSRuntimeDescriptor *spinDescriptor = ({
        NSString *root = TempDirectory();
        [spinScript writeToFile:[root stringByAppendingPathComponent:@"entry.js"]
                     atomically:YES
                       encoding:NSUTF8StringEncoding
                          error:NULL];
        spinRoot = root;
        [[A2PluginJSRuntimeDescriptor alloc]
         initWithPluginId:@"top.example.spin"
           pluginVersion:@"1.0.0"
           rootDirectory:root
                manifest:ManifestWithPermissions(@[], @"entry.js", @"js")
      grantedPermissions:[NSSet set]];
    });
    (void)goodRoot;
    (void)badRoot;
    (void)spinRoot;

    A2TestRuntimeSource *source = [A2TestRuntimeSource new];
    source.descriptors = @[ goodDescriptor, badDescriptor, spinDescriptor ];
    A2PluginJSRuntimeManager *manager =
        [[A2PluginJSRuntimeManager alloc] initWithSource:source
                                                hostInfo:@{ @"apiVersion": @1,
                                                            @"hostVersion": @"0.1.0",
                                                            @"platform": @"ios" }
                                            dataProvider:[[A2TestRuntimeDataProvider alloc] init]
                                                 logSink:^(NSString *line) { (void)line; }];
    ok(!manager.hasStarted, @"首帧前 manager 未启动");
    eqInt((NSInteger)[manager runtimes].count, 0, @"首帧前没有 JSCore 实例");

    [manager startAfterFirstFrame];
    ok(manager.hasStarted, @"startAfterFirstFrame 标记已启动");
    BOOL allPresent = WaitUntil(^BOOL {
        return [manager runtimes].count == 3;
    }, 3.0);
    ok(allPresent, @"启动后有三个独立实例");

    A2PluginJSRuntime *good = [manager runtimeForPluginId:@"top.example.good"];
    A2PluginJSRuntime *bad = [manager runtimeForPluginId:@"top.example.bad"];
    A2PluginJSRuntime *spin = [manager runtimeForPluginId:@"top.example.spin"];
    ok(good != nil && bad != nil && spin != nil, @"按 pluginId 能取回实例");
    ok(good.queue != bad.queue && bad.queue != spin.queue,
       @"每个插件一条独立串行队列");
    ok(WaitUntil(^BOOL { return good.isBooted; }, 3.0), @"好插件完成 onLoad/onBoot");
    ok(WaitUntil(^BOOL { return bad.lastErrorCode != nil; }, 3.0), @"坏插件记录异常");
    ok(bad.isLoaded, @"坏插件 entry 本身载入成功，只是 onLoad 失败");
    ok(!bad.isBooted, @"坏插件没有跨过 onBoot");
    ok(WaitUntil(^BOOL {
        return [spin.lastErrorCode isEqualToString:@"E_TIMEOUT"];
    }, 4.0), @"死循环插件被真中断并记 E_TIMEOUT");
    ok(!spin.isBooted, @"死循环插件没有跨过 onBoot");

    NSError *error = nil;
    id order = RenderRuntime(good, &error);
    ok([order isEqualToString:@"load,boot"],
       @"好插件的生命周期顺序不受坏插件 / 死循环插件影响");

    [manager startAfterFirstFrame];            // 幂等：不应重复建实例
    eqInt((NSInteger)[manager runtimes].count, 3, @"重复 start 不会重复建实例");

    [manager stopAll];
}

#pragma mark - ⑦ 基础面（storage / crypto / files token）

static void testBaseSurfaces(void) {
    printf("\n--- storage / crypto / files 的基础面 ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 没有 JavaScriptCore\n");
        return;
    }

    NSString *script =
        @"definePlugin({\n"
        @"  render: function () {\n"
        @"    air2.storage.set('hello', { n: 1 });\n"
        @"    var files = air2.files.list(air2.paths.pluginData);\n"
        @"    return JSON.stringify({\n"
        @"      value: air2.storage.get('hello'),\n"
        @"      keys: air2.storage.keys().length,\n"
        @"      digest: air2.crypto.digest('sha256', 'abc'),\n"
        @"      random: air2.crypto.randomBytes(8).length,\n"
        @"      files: files.length\n"
        @"    });\n"
        @"  }\n"
        @"});\n";
    A2PluginJSRuntime *runtime = MakeRuntime(script, @[], [NSSet set], nil, NULL);
    NSError *error = nil;
    ok(LoadRuntime(runtime, &error), @"基础面插件载入");
    NSDictionary *json = RenderJSON(runtime, &error);
    ok(json != nil, @"基础面 render 返回 JSON");
    ok([json[@"value"][@"n"] integerValue] == 1, @"storage 写入 / 读回 JSON 值");
    eqInt([json[@"keys"] integerValue], 1, @"storage.keys 返回键");
    ok([json[@"digest"] isEqualToString:
        @"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"],
       @"crypto.digest('sha256','abc') 哈希正确");
    ok([json[@"random"] integerValue] == 12, @"crypto.randomBytes(8) 返回 8 字节 base64");
    ok([json[@"files"] integerValue] == 1,
       @"files.list(pluginData) 能看到刚写下的 storage.json");
}

#pragma mark - ⑧ P4 paths / files / archive

static void testPathCapabilityInjection(void) {
    printf("\n--- air2.paths 能力注入 / game token ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 没有 JavaScriptCore\n");
        return;
    }
    NSString *game = A2TestMakeGameDirectory();
    NSString *bigPath = [game stringByAppendingPathComponent:@"config/big.bin"];
    [[NSFileManager defaultManager] createFileAtPath:bigPath contents:[NSData data] attributes:nil];
    NSFileHandle *bigHandle = [NSFileHandle fileHandleForWritingAtPath:bigPath];
    [bigHandle truncateFileAtOffset:8 * 1024 * 1024 + 1];
    [bigHandle closeFile];
    NSString *instance = TempDirectory();
    [@"instance" writeToFile:[instance stringByAppendingPathComponent:@"instance.marker"]
                 atomically:YES encoding:NSUTF8StringEncoding error:NULL];

    NSString *script =
        @"definePlugin({\n"
        @"  render: function () {\n"
        @"    var out = {\n"
        @"      gameRead: typeof air2.paths.gameRead,\n"
        @"      gameConfig: typeof air2.paths.gameConfig,\n"
        @"      gameContent: typeof air2.paths.gameContent,\n"
        @"      gameDir: typeof air2.paths.gameDir,\n"
        @"      instanceDir: typeof air2.paths.instanceDir,\n"
        @"      writeGame: typeof air2.files.writeGame,\n"
        @"      exportFile: typeof air2.files.export,\n"
        @"      archive: typeof air2.archive,\n"
        @"      pluginDataType: typeof air2.paths.pluginData,\n"
        @"      baseToken: String(air2.paths.pluginData),\n"
        @"      baseList: air2.files.list(air2.paths.pluginData).length\n"
        @"    };\n"
        @"    try { air2.files.read('tok:forged'); } catch (e) { out.forged = e.code; }\n"
        @"    return JSON.stringify(out);\n"
        @"  }\n"
        @"});\n";
    A2PluginJSRuntime *none = MakeRuntime(script, @[], [NSSet set], nil, NULL);
    none.gameDirectory = game;
    NSError *error = nil;
    ok(LoadRuntime(none, &error), @"无权限插件载入");
    NSDictionary *json = RenderJSON(none, &error);
    ok(json != nil, @"无权限 shape 返回 JSON");
    eqStr(json[@"gameRead"], @"undefined", @"无 files.game.read ⇒ gameRead 不存在");
    eqStr(json[@"gameConfig"], @"undefined", @"无 config 写 ⇒ gameConfig 不存在");
    eqStr(json[@"gameContent"], @"undefined", @"无 content 写 ⇒ gameContent 不存在");
    eqStr(json[@"gameDir"], @"undefined", @"无游戏权限 ⇒ gameDir 不存在");
    eqStr(json[@"instanceDir"], @"undefined", @"无游戏权限 ⇒ instanceDir 不存在");
    eqStr(json[@"writeGame"], @"undefined", @"无写权限 ⇒ files.writeGame 不存在");
    eqStr(json[@"exportFile"], @"undefined", @"无 files.export ⇒ files.export 不存在");
    eqStr(json[@"archive"], @"object", @"air2.archive 始终存在");
    eqStr(json[@"pluginDataType"], @"function", @"pluginData 可调用，也兼容旧 token 用法");
    ok([json[@"baseToken"] hasPrefix:@"tok:"], @"pluginData token 是不透明 tok:");
    ok([json[@"baseToken"] rangeOfString:game].location == NSNotFound,
       @"token 不含游戏绝对路径");
    eqInt([json[@"baseList"] integerValue], 0, @"pluginData 基础 token 可 list");
    eqStr(json[@"forged"], @"E_INVALID_ARG", @"伪造 token 被拒（不跨插件/不猜）");

    NSString *readScript =
        @"definePlugin({\n"
        @"  render: function () {\n"
        @"    var out = {\n"
        @"      gameRead: typeof air2.paths.gameRead,\n"
        @"      gameConfig: typeof air2.paths.gameConfig,\n"
        @"      gameContent: typeof air2.paths.gameContent,\n"
        @"      writeGame: typeof air2.files.writeGame,\n"
        @"      text: air2.files.read(air2.paths.gameRead('options.txt')),\n"
        @"      b64: air2.files.read(air2.paths.gameRead('options.txt'), { encoding: 'base64' }),\n"
        @"      list: air2.files.list(air2.paths.gameRead('config')).length,\n"
        @"      stat: air2.files.stat(air2.paths.gameRead('mods/a.jar')).size,\n"
        @"      dirList: air2.files.list(air2.paths.gameDir()).length,\n"
        @"      instanceList: air2.files.list(air2.paths.instanceDir('inst1')).length\n"
        @"    };\n"
        @"    try { air2.paths.gameRead('../evil'); } catch (e) { out.escape = e.code; }\n"
        @"    try { air2.files.read(air2.paths.gameRead('link/passwd')); } catch (e) { out.symlink = e.code; }\n"
        @"    try { air2.files.read(air2.paths.gameRead('libraries/hidden.jar')); } catch (e) { out.library = e.code; }\n"
        @"    try { air2.files.read(air2.paths.gameRead('options.txt'), { encoding: 'hex' }); } catch (e) { out.encoding = e.code; }\n"
        @"    try { air2.files.read(air2.paths.gameRead('config/big.bin')); } catch (e) { out.big = e.code; }\n"
        @"    try { air2.files.remove(air2.paths.gameRead('options.txt')); } catch (e) { out.remove = e.code; }\n"
        @"    return JSON.stringify(out);\n"
        @"  }\n"
        @"});\n";
    A2PluginJSRuntime *reader = MakeRuntime(readScript, @[@"files.game.read"],
                                            [NSSet setWithObject:@"files.game.read"], nil, NULL);
    reader.gameDirectory = game;
    reader.instanceDirectoryResolver = ^NSString *(NSString *instanceId) {
        return [instanceId isEqualToString:@"inst1"] ? instance : nil;
    };
    ok(LoadRuntime(reader, &error), @"只读游戏插件载入");
    json = RenderJSON(reader, &error);
    ok(json != nil, @"只读游戏 shape 返回 JSON");
    eqStr(json[@"gameRead"], @"function", @"有 files.game.read ⇒ gameRead 存在");
    eqStr(json[@"writeGame"], @"undefined", @"只读 ⇒ writeGame 仍不存在");
    eqStr(json[@"gameConfig"], @"undefined", @"只读 ⇒ gameConfig 不存在");
    eqStr(json[@"gameContent"], @"undefined", @"只读 ⇒ gameContent 不存在");
    ok([json[@"text"] isEqualToString:@"fov:70\n"], @"gameRead 读 options.txt（utf8）");
    ok([json[@"b64"] length] > 0, @"gameRead 支持 base64");
    eqInt([json[@"list"] integerValue], 2, @"gameRead(config) 可列目录（test.cfg + big.bin）");
    eqInt([json[@"stat"] integerValue], 3, @"gameRead(mods/a.jar) 可 stat");
    ok([json[@"dirList"] integerValue] >= 4, @"gameDir 根 token 可列目录");
    eqInt([json[@"instanceList"] integerValue], 1, @"instanceDir token 可列实例目录");
    eqStr(json[@"escape"], @"E_FORBIDDEN_ARG", @"gameRead('..') ⇒ E_FORBIDDEN_ARG");
    eqStr(json[@"symlink"], @"E_FORBIDDEN_ARG", @"符号链接逃逸 ⇒ E_FORBIDDEN_ARG");
    eqStr(json[@"library"], @"E_FORBIDDEN_ARG", @"libraries/ 不在 read token 白名单");
    eqStr(json[@"encoding"], @"E_INVALID_ARG", @"只认 utf8 / base64");
    eqStr(json[@"big"], @"E_BUDGET", @"单次读取超过 8 MB ⇒ E_BUDGET");
    eqStr(json[@"remove"], @"E_FORBIDDEN_ARG", @"游戏只读 token 不能 remove");
}

static void testCrossPluginTokenAndWrite(void) {
    printf("\n--- 跨插件 token / 写权限分离 ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 没有 JavaScriptCore\n");
        return;
    }
    NSString *game = A2TestMakeGameDirectory();

    NSString *tokenScript =
        @"definePlugin({ render: function () {\n"
        @"  var t = air2.paths.pluginData('secret.txt');\n"
        @"  return JSON.stringify({ token: String(t), type: typeof t });\n"
        @"}});\n";
    NSString *rootA = nil;
    A2PluginJSRuntime *a = MakeRuntime(tokenScript, @[], [NSSet set], nil, &rootA);
    [[NSFileManager defaultManager] createDirectoryAtPath:
        [rootA stringByAppendingPathComponent:@"data"]
                            withIntermediateDirectories:YES attributes:nil error:NULL];
    [@"from-a" writeToFile:[[rootA stringByAppendingPathComponent:@"data"]
                             stringByAppendingPathComponent:@"secret.txt"]
                atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    NSError *error = nil;
    ok(LoadRuntime(a, &error), @"插件 A 载入");
    NSDictionary *aJSON = RenderJSON(a, &error);
    NSString *foreignToken = aJSON[@"token"];
    ok([foreignToken hasPrefix:@"tok:"], @"插件 A 生成 token");

    NSString *readForeign =
        [NSString stringWithFormat:
         @"definePlugin({ render: function () {\n"
         @"  var out = {};\n"
         @"  try { out.value = air2.files.read('%@'); } catch (e) { out.code = e.code; }\n"
         @"  return JSON.stringify(out);\n"
         @"}});\n", foreignToken];
    A2PluginJSRuntime *b = MakeRuntime(readForeign, @[], [NSSet set], nil, NULL);
    ok(LoadRuntime(b, &error), @"插件 B 载入");
    NSDictionary *bJSON = RenderJSON(b, &error);
    eqStr(bJSON[@"code"], @"E_INVALID_ARG", @"跨插件 token 在 B 中无效");

    NSString *configScript =
        @"definePlugin({ render: function () {\n"
        @"  var out = { writeGame: typeof air2.files.writeGame,\n"
        @"              gameConfig: typeof air2.paths.gameConfig,\n"
        @"              gameContent: typeof air2.paths.gameContent };\n"
        @"  var t = air2.paths.gameConfig('config/plugin.cfg');\n"
        @"  air2.files.writeGame(t, 'written', { encoding: 'utf8' });\n"
        @"  try { air2.files.writeGame(air2.paths.gameConfig('mods/a.jar'), 'x'); }\n"
        @"  catch (e) { out.badConfig = e.code; }\n"
        @"  try { air2.files.writeGame(air2.paths.pluginData('x.txt'), 'x'); }\n"
        @"  catch (e) { out.pluginWrite = e.code; }\n"
        @"  try { air2.files.writeGame(air2.paths.gameConfig('config/huge.cfg'),\n"
        @"        new Array(4 * 1024 * 1024 + 2).join('a')); }\n"
        @"  catch (e) { out.huge = e.code; }\n"
        @"  return JSON.stringify(out);\n"
        @"}});\n";
    A2PluginJSRuntime *cfg = MakeRuntime(configScript, @[@"files.game.write.config"],
                                         [NSSet setWithObject:@"files.game.write.config"],
                                         nil, NULL);
    cfg.gameDirectory = game;
    ok(LoadRuntime(cfg, &error), @"config 写插件载入");
    NSDictionary *cfgJSON = RenderJSON(cfg, &error);
    eqStr(cfgJSON[@"writeGame"], @"function", @"config 写 ⇒ writeGame 存在");
    eqStr(cfgJSON[@"gameConfig"], @"function", @"config 写 ⇒ gameConfig 存在");
    eqStr(cfgJSON[@"gameContent"], @"undefined", @"config 写 ⇒ gameContent 不存在");
    eqStr([NSString stringWithContentsOfFile:
           [game stringByAppendingPathComponent:@"config/plugin.cfg"]
                                  encoding:NSUTF8StringEncoding error:NULL],
          @"written", @"writeGame 写配置落盘");
    eqStr(cfgJSON[@"badConfig"], @"E_FORBIDDEN_ARG", @"config token 不能写 mods/*.jar");
    eqStr(cfgJSON[@"pluginWrite"], @"E_FORBIDDEN_ARG", @"writeGame 不接受插件自有 token");
    eqStr(cfgJSON[@"huge"], @"E_BUDGET", @"config 单次写 4 MB 上限");

    NSString *contentScript =
        @"definePlugin({ render: function () {\n"
        @"  var out = { writeGame: typeof air2.files.writeGame,\n"
        @"              gameConfig: typeof air2.paths.gameConfig,\n"
        @"              gameContent: typeof air2.paths.gameContent };\n"
        @"  air2.files.writeGame(air2.paths.gameContent('mods/new.jar'), 'amFy', { encoding: 'base64' });\n"
        @"  try { air2.paths.gameContent('libraries/x.jar'); }\n"
        @"  catch (e) { out.library = e.code; }\n"
        @"  return JSON.stringify(out);\n"
        @"}});\n";
    A2PluginJSRuntime *content = MakeRuntime(contentScript, @[@"files.game.write.content"],
                                             [NSSet setWithObject:@"files.game.write.content"],
                                             nil, NULL);
    content.gameDirectory = game;
    ok(LoadRuntime(content, &error), @"content 写插件载入");
    NSDictionary *contentJSON = RenderJSON(content, &error);
    eqStr(contentJSON[@"writeGame"], @"function", @"content 写 ⇒ writeGame 存在");
    eqStr(contentJSON[@"gameContent"], @"function", @"content 写 ⇒ gameContent 存在");
    eqStr(contentJSON[@"gameConfig"], @"undefined", @"content 写 ⇒ gameConfig 不存在");
    eqStr([NSString stringWithContentsOfFile:
           [game stringByAppendingPathComponent:@"mods/new.jar"]
                                  encoding:NSUTF8StringEncoding error:NULL],
          @"jar", @"content base64 写入落盘");
    eqStr(contentJSON[@"library"], @"E_FORBIDDEN_ARG", @"content token 不能碰 libraries/");
}

static void testExportAndArchive(void) {
    printf("\n--- export / archive zip / mrpack ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 没有 JavaScriptCore\n");
        return;
    }
    NSString *root = nil;
    NSString *script =
        @"definePlugin({ render: function () {\n"
        @"  var out = { archive: typeof air2.archive, exportFile: typeof air2.files.export,\n"
        @"              exportPath: typeof air2.paths.export };\n"
        @"  var a = air2.paths.pluginData('a.txt');\n"
        @"  var zip = air2.archive.create({ format: 'zip', entries: [{ token: a, name: 'a.txt' }] });\n"
        @"  out.list = air2.archive.list(zip).map(function (e) { return e.name; });\n"
        @"  air2.archive.extract(zip, 'a.txt', air2.paths.pluginData('out.txt'));\n"
        @"  out.content = air2.files.read(air2.paths.pluginData('out.txt'));\n"
        @"  try { air2.archive.extract(zip, 'a.txt', air2.paths.pluginData('out.txt')); }\n"
        @"  catch (e) { out.overwrite = e.code; }\n"
        @"  var mp = air2.archive.create({ format: 'mrpack', manifest: { name: 'Test', files: [] }, entries: [] });\n"
        @"  air2.archive.extract(mp, 'modrinth.index.json', air2.paths.pluginData('index.json'));\n"
        @"  out.index = air2.files.read(air2.paths.pluginData('index.json'));\n"
        @"  try { air2.archive.create({ format: 'zip', entries: [{ token: a, name: '../evil' }] }); }\n"
        @"  catch (e) { out.escape = e.code; }\n"
        @"  try { air2.archive.create({ format: 'rar', entries: [] }); }\n"
        @"  catch (e) { out.format = e.code; }\n"
        @"  air2.files.export(zip, { suggestedName: 'pack.zip', mime: 'application/zip', path: '/tmp/evil' });\n"
        @"  return JSON.stringify(out);\n"
        @"}});\n";
    A2PluginJSRuntime *runtime = MakeRuntime(script, @[@"files.export"],
                                             [NSSet setWithObject:@"files.export"], nil, &root);
    [[NSFileManager defaultManager] createDirectoryAtPath:
        [root stringByAppendingPathComponent:@"data"]
                            withIntermediateDirectories:YES attributes:nil error:NULL];
    [@"A" writeToFile:[[root stringByAppendingPathComponent:@"data"]
                       stringByAppendingPathComponent:@"a.txt"]
           atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    __block NSString *exportPath = nil;
    __block NSString *exportName = nil;
    __block NSString *exportMime = nil;
    runtime.exportSink = ^(NSString *filePath, NSString *suggestedName, NSString *mimeType) {
        exportPath = [filePath copy];
        exportName = [suggestedName copy];
        exportMime = [mimeType copy];
    };
    NSError *error = nil;
    ok(LoadRuntime(runtime, &error), @"export/archive 插件载入");
    NSDictionary *json = RenderJSON(runtime, &error);
    ok(json != nil, @"export/archive 返回 JSON");
    eqStr(json[@"archive"], @"object", @"archive 基础对象存在");
    eqStr(json[@"exportFile"], @"function", @"files.export 有权限时存在");
    eqStr(json[@"exportPath"], @"function", @"paths.export 有权限时存在");
    ok([json[@"list"] containsObject:@"a.txt"], @"archive.list 列出条目");
    eqStr(json[@"content"], @"A", @"archive.extract 解出内容");
    ok(json[@"overwrite"] != nil, @"重复解压不 overwrite 时报错");
    ok([json[@"index"] containsString:@"\"name\""], @"mrpack 写入 modrinth.index.json");
    eqStr(json[@"escape"], @"E_FORBIDDEN_ARG", @"archive.create 拒绝 ../ 条目名");
    eqStr(json[@"format"], @"E_INVALID_ARG", @"archive.create 拒绝未知 format");
    ok(exportPath.length > 0, @"files.export 调用宿主出口");
    eqStr(exportName, @"pack.zip", @"export 传 suggestedName");
    eqStr(exportMime, @"application/zip", @"export 传 mime");
    ok(![exportPath isEqualToString:@"/tmp/evil"], @"export 忽略插件指定的 path");

    // 原始恶意 zip：路径逃逸 / 符号链接 / 加密
    NSString *evilRoot = nil;
    NSString *evilScript =
        @"definePlugin({ render: function () {\n"
        @"  var out = {};\n"
        @"  var z = air2.paths.pluginData('evil.zip');\n"
        @"  try { air2.archive.list(z); } catch (e) { out.list = e.code; }\n"
        @"  try { air2.archive.extract(z, '../evil.txt', air2.paths.pluginData('x')); }\n"
        @"  catch (e) { out.escape = e.code; }\n"
        @"  try { air2.archive.extract(z, 'link', air2.paths.pluginData('y')); }\n"
        @"  catch (e) { out.link = e.code; }\n"
        @"  try { air2.archive.list(air2.paths.pluginData('enc.zip')); }\n"
        @"  catch (e) { out.encrypted = e.code; }\n"
        @"  return JSON.stringify(out);\n"
        @"}});\n";
    A2PluginJSRuntime *evil = MakeRuntime(evilScript, @[], [NSSet set], nil, &evilRoot);
    NSString *evilData = [evilRoot stringByAppendingPathComponent:@"data"];
    [[NSFileManager defaultManager] createDirectoryAtPath:evilData
                            withIntermediateDirectories:YES attributes:nil error:NULL];
    A2TestZipEntry *traversal = A2TestZipEntryMake(@"../evil.txt", @"bad");
    A2TestZipEntry *link = A2TestZipEntryMake(@"link", @"/etc/passwd");
    link.externalAttributes = (0120777u << 16);
    [A2TestBuildZip(@[traversal, link]) writeToFile:
        [evilData stringByAppendingPathComponent:@"evil.zip"] atomically:YES];
    A2TestZipEntry *encrypted = A2TestZipEntryMake(@"secret.txt", @"x");
    encrypted.flags = 0x0001;   // encrypted
    [A2TestBuildZip(@[encrypted]) writeToFile:
        [evilData stringByAppendingPathComponent:@"enc.zip"] atomically:YES];
    ok(LoadRuntime(evil, &error), @"恶意 zip 插件载入");
    NSDictionary *evilJSON = RenderJSON(evil, &error);
    eqStr(evilJSON[@"escape"], @"E_FORBIDDEN_ARG", @"archive.extract 拒绝 ../ 条目");
    eqStr(evilJSON[@"link"], @"E_FORBIDDEN_ARG", @"archive.extract 拒绝符号链接条目");
    eqStr(evilJSON[@"encrypted"], @"E_NOT_SUPPORTED", @"archive.list 拒绝加密 zip");
}

static void testNetworkSurface(void) {
    printf("\n--- air2.net / network.http ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 没有 JavaScriptCore\n");
        return;
    }
    NSString *script =
        @"definePlugin({ render: function () {\n"
        @"  var out = { net: typeof air2.net, get: typeof air2.net.get, post: typeof air2.net.post };\n"
        @"  var r = air2.net.get('https://api.example.com/v1/ping',\n"
        @"      { headers: { 'X-Test': 'yes' } });\n"
        @"  out.status = r.status; out.body = r.body; out.header = r.headers['X-Reply'];\n"
        @"  var p = air2.net.post('https://api.example.com/v1/post', 'amFy',\n"
        @"      { encoding: 'base64', responseEncoding: 'utf8' });\n"
        @"  out.postBody = p.body;\n"
        @"  try { air2.net.get('https://evil.example.net/x'); }\n"
        @"  catch (e) { out.domain = e.code; }\n"
        @"  try { air2.net.get('http://127.0.0.1/x'); }\n"
        @"  catch (e) { out.private = e.code; }\n"
        @"  try { air2.net.get('https://api.example.com/big'); }\n"
        @"  catch (e) { out.big = e.code; }\n"
        @"  return JSON.stringify(out);\n"
        @"}});\n";
    __block NSURLRequest *lastRequest = nil;
    __block NSURLRequest *lastPostRequest = nil;
    __block NSData *lastBody = nil;
    A2PluginJSRuntime *runtime = MakeNetworkRuntime(
        script,
        @[ @"network.http" ],
        @[ @"api.example.com" ],
        [NSSet setWithObject:@"network.http"],
        NULL);
    runtime.networkRequester = ^(NSURLRequest *request, NSArray<NSString *> *allowedDomains,
                                 void (^completion)(NSData *, NSURLResponse *, NSError *)) {
        (void)allowedDomains;
        lastRequest = [request copy];
        if ([request.HTTPMethod isEqualToString:@"POST"]) {
            lastPostRequest = [request copy];
            lastBody = [request.HTTPBody copy];
        }
        NSString *path = request.URL.path ?: @"";
        NSInteger status = 200;
        NSData *data = [@"pong" dataUsingEncoding:NSUTF8StringEncoding];
        if ([path hasSuffix:@"/big"]) {
            data = [NSMutableData dataWithLength:8 * 1024 * 1024 + 1];
        }
        NSHTTPURLResponse *response =
            [[NSHTTPURLResponse alloc] initWithURL:request.URL
                                       statusCode:status
                                      HTTPVersion:@"HTTP/1.1"
                                     headerFields:@{ @"X-Reply": @"hi" }];
        completion(data, response, nil);
    };
    NSError *error = nil;
    ok(LoadRuntime(runtime, &error), @"network 插件载入");
    NSDictionary *json = RenderJSON(runtime, &error);
    ok(json != nil, @"network 返回 JSON");
    eqStr(json[@"net"], @"object", @"有 network.http + domains ⇒ air2.net 存在");
    eqInt([json[@"status"] integerValue], 200, @"GET 返回状态码");
    eqStr(json[@"body"], @"pong", @"GET 返回 body");
    eqStr(json[@"header"], @"hi", @"GET 返回响应头");
    eqStr(json[@"postBody"], @"pong", @"POST 返回 body");
    ok([lastPostRequest.HTTPMethod isEqualToString:@"POST"], @"POST 方法落到请求");
    ok([lastBody isEqualToData:[@"jar" dataUsingEncoding:NSUTF8StringEncoding]],
       @"POST base64 body 解码正确");
    eqStr(json[@"domain"], @"E_FORBIDDEN_ARG", @"未声明域名 ⇒ E_FORBIDDEN_ARG");
    eqStr(json[@"private"], @"E_FORBIDDEN_ARG", @"IP/内网地址 ⇒ E_FORBIDDEN_ARG");
    eqStr(json[@"big"], @"E_BUDGET", @"响应超过 8 MB ⇒ E_BUDGET");

    NSString *shape =
        @"definePlugin({ render: function () { return JSON.stringify({\n"
        @"  net: typeof air2.net, domain: air2.host.platform }); } });\n";
    A2PluginJSRuntime *noDomains = MakeNetworkRuntime(shape, @[ @"network.http" ], @[],
                                                      [NSSet setWithObject:@"network.http"], NULL);
    ok(LoadRuntime(noDomains, &error), @"无 domains 插件载入");
    NSDictionary *shapeJSON = RenderJSON(noDomains, &error);
    eqStr(shapeJSON[@"net"], @"undefined", @"申请了 network.http 但未声明域名 ⇒ air2.net 不存在");

    A2PluginJSRuntime *noPermission = MakeNetworkRuntime(shape, @[], @[ @"api.example.com" ],
                                                         [NSSet set], NULL);
    ok(LoadRuntime(noPermission, &error), @"无 network.http 插件载入");
    shapeJSON = RenderJSON(noPermission, &error);
    eqStr(shapeJSON[@"net"], @"undefined", @"无 network.http ⇒ air2.net 不存在");
}

static void testDownloadSurface(void) {
    printf("\n--- air2.download / download.source / fetch ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 没有 JavaScriptCore\n");
        return;
    }

    NSString *sourceScript =
        @"definePlugin({ render: function () {\n"
        @"  var out = { source: typeof air2.download, add: typeof air2.download.addSource,\n"
        @"              fetch: typeof air2.download.fetchToFile };\n"
        @"  try { out.added = air2.download.addSource({ name: 'Mirror',\n"
        @"      urlTemplate: 'https://cdn.example.com/{path}', priority: 10 }); }\n"
        @"  catch (e) { out.error = e.code; }\n"
        @"  return JSON.stringify(out);\n"
        @"}});\n";
    A2PluginJSRuntime *sourceRuntime = MakeNetworkRuntime(
        sourceScript, @[ @"download.source" ], @[], [NSSet setWithObject:@"download.source"], NULL);
    NSError *error = nil;
    ok(LoadRuntime(sourceRuntime, &error), @"download.source 插件载入");
    NSDictionary *sourceJSON = RenderJSON(sourceRuntime, &error);
    eqStr(sourceJSON[@"source"], @"object", @"download.source ⇒ air2.download 存在");
    eqStr(sourceJSON[@"add"], @"function", @"download.source ⇒ addSource 存在");
    eqStr(sourceJSON[@"fetch"], @"undefined", @"无 download.fetch ⇒ fetchToFile 不存在");
    ok([sourceJSON[@"added"][@"name"] isEqualToString:@"Mirror"], @"addSource 返回描述符");
    eqInt((NSInteger)sourceRuntime.pendingDownloadSources.count, 1, @"候选源已追加");

    NSString *fetchScript =
        @"var events = [];\n"
        @"definePlugin({\n"
        @"  onDownloadProgress: function (id, received, total) {\n"
        @"    events.push({ kind: 'progress', id: id, received: received, total: total });\n"
        @"  },\n"
        @"  onDownloadComplete: function (id, result) {\n"
        @"    events.push({ kind: 'complete', id: id, ok: result.ok, size: result.size });\n"
        @"  },\n"
        @"  render: function () {\n"
        @"    var out = { fetch: typeof air2.download.fetchToFile,\n"
        @"                source: typeof air2.download.addSource,\n"
        @"                jobs0: air2.download.listJobs().length };\n"
        @"    try { air2.download.fetchToFile({ url: 'https://evil.example.net/x',\n"
        @"        destToken: air2.paths.pluginCache('bad.bin') }); }\n"
        @"    catch (e) { out.domain = e.code; }\n"
        @"    try { air2.download.fetchToFile({ url: 'https://api.example.com/x',\n"
        @"        destToken: air2.paths.pluginCache('bad.bin'), sha256: 'xyz' }); }\n"
        @"    catch (e) { out.sha = e.code; }\n"
        @"    out.job = air2.download.fetchToFile({ url: 'https://api.example.com/file.bin',\n"
        @"        destToken: air2.paths.pluginCache('file.bin'),\n"
        @"        sha256: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',\n"
        @"        maxBytes: 12345 });\n"
        @"    out.events = events;\n"
        @"    return JSON.stringify(out);\n"
        @"  }\n"
        @"});\n";
    A2PluginJSRuntime *fetchRuntime = MakeNetworkRuntime(
        fetchScript,
        @[ @"download.fetch", @"network.http" ],
        @[ @"api.example.com" ],
        [NSSet setWithArray:@[ @"download.fetch", @"network.http" ]],
        NULL);
    __block NSString *lastDest = nil;
    __block NSString *lastSHA = nil;
    __block unsigned long long lastMax = 0;
    __block NSUInteger progressCalls = 0;
    __block BOOL cancelled = NO;
    __block BOOL fetchCompleted = NO;
    fetchRuntime.downloadScheduler = ^A2PluginJSDownloadCancel(
        NSURL *url, NSArray<NSString *> *domains, NSString *destinationPath,
        NSString *sha256, unsigned long long maxBytes,
        A2PluginJSDownloadProgress progress, A2PluginJSDownloadCompletion completion) {
        (void)url;
        (void)domains;
        lastDest = [destinationPath copy];
        lastSHA = [sha256 copy];
        lastMax = maxBytes;
        progress(5, 10);
        progress(5, 10);
        [@"download" writeToFile:destinationPath atomically:YES
                        encoding:NSUTF8StringEncoding error:NULL];
        fetchCompleted = YES;
        completion(YES, nil);
        return (A2PluginJSDownloadCancel)^{ cancelled = YES; };
    };
    error = nil;
    ok(LoadRuntime(fetchRuntime, &error), @"download.fetch 插件载入");
    NSDictionary *fetchJSON = RenderJSON(fetchRuntime, &error);
    eqStr(fetchJSON[@"fetch"], @"function", @"download.fetch ⇒ fetchToFile 存在");
    eqStr(fetchJSON[@"source"], @"undefined", @"无 download.source ⇒ addSource 不存在");
    eqStr(fetchJSON[@"domain"], @"E_FORBIDDEN_ARG", @"下载域名未声明 ⇒ E_FORBIDDEN_ARG");
    eqStr(fetchJSON[@"sha"], @"E_INVALID_ARG", @"非法 sha256 ⇒ E_INVALID_ARG");
    ok([fetchJSON[@"job"] length] > 0, @"fetchToFile 立即返回 jobId");
    ok(lastDest.length > 0 && [lastDest hasSuffix:@"file.bin"], @"destToken 解析为缓存文件");
    eqStr(lastSHA, @"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          @"sha256 传给调度器");
    eqInt((NSInteger)lastMax, 12345, @"maxBytes 传给调度器");
    ok(WaitUntil(^BOOL { return fetchCompleted; }, 2.0), @"下载调度器已完成");
    NSDictionary *events = RenderJSON(fetchRuntime, &error);
    ok([events[@"events"] isKindOfClass:NSArray.class], @"事件数组存在");
    NSUInteger complete = 0, progress = 0;
    for (NSDictionary *event in events[@"events"] ?: @[]) {
        if ([event[@"kind"] isEqualToString:@"complete"]) complete++;
        if ([event[@"kind"] isEqualToString:@"progress"]) progress++;
    }
    ok(progress >= 1, @"onDownloadProgress 被调用");
    eqInt((NSInteger)complete, 1, @"onDownloadComplete 被调用一次");
    (void)progressCalls;
    (void)cancelled;

    // cancel：调度器保持未完成，返回的 cancel block 必须被调用。
    __block A2PluginJSDownloadCompletion heldCompletion = nil;
    fetchRuntime.downloadScheduler = ^A2PluginJSDownloadCancel(
        NSURL *url, NSArray<NSString *> *domains, NSString *destinationPath,
        NSString *sha256, unsigned long long maxBytes,
        A2PluginJSDownloadProgress progress, A2PluginJSDownloadCompletion completion) {
        (void)url; (void)domains; (void)destinationPath; (void)sha256; (void)maxBytes;
        (void)progress;
        heldCompletion = [completion copy];
        return (A2PluginJSDownloadCancel)^{ cancelled = YES; };
    };
    NSString *cancelScript =
        @"definePlugin({ render: function () {\n"
        @"  var out = {};\n"
        @"  var id = air2.download.fetchToFile({ url: 'https://api.example.com/slow.bin',\n"
        @"      destToken: air2.paths.pluginCache('slow.bin') });\n"
        @"  air2.download.cancel(id);\n"
        @"  out.jobs = air2.download.listJobs().length;\n"
        @"  return JSON.stringify(out);\n"
        @"}});\n";
    A2PluginJSRuntime *cancelRuntime = MakeNetworkRuntime(
        cancelScript,
        @[ @"download.fetch", @"network.http" ],
        @[ @"api.example.com" ],
        [NSSet setWithArray:@[ @"download.fetch", @"network.http" ]],
        NULL);
    cancelRuntime.downloadScheduler = fetchRuntime.downloadScheduler;
    ok(LoadRuntime(cancelRuntime, &error), @"cancel 插件载入");
    NSDictionary *cancelJSON = RenderJSON(cancelRuntime, &error);
    eqInt([cancelJSON[@"jobs"] integerValue], 1, @"cancel 后任务保留到完成回调（状态 cancelled）");
    ok(cancelled, @"cancel 调用了调度器返回的取消 block");
    (void)heldCompletion;
}

static void testInstanceGuard(void) {
    printf("\n--- instance.guard onBeforeOpen / onBeforeEdit ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 没有 JavaScriptCore\n");
        return;
    }
    NSString *script =
        @"definePlugin({\n"
        @"  onBeforeOpen: function (instance) {\n"
        @"    return { allow: instance.id !== 'blocked', message: 'blocked by test' };\n"
        @"  },\n"
        @"  onBeforeEdit: function (instance, changes) {\n"
        @"    return { allow: changes.safe === true };\n"
        @"  },\n"
        @"  render: function () { return 'ok'; }\n"
        @"});\n";
    A2PluginJSRuntime *runtime = MakeRuntime(script, @[ @"instance.guard" ],
                                             [NSSet setWithObject:@"instance.guard"], nil, NULL);
    NSError *error = nil;
    ok(LoadRuntime(runtime, &error), @"instance.guard 插件载入");
    __block BOOL allow = YES;
    __block NSString *message = nil;
    RunOnRuntimeQueue(runtime.queue, ^{
        [runtime evaluateInstanceGuardEvent:@"onBeforeOpen"
                                   instance:@{ @"id": @"blocked" }
                                    changes:nil
                                      allow:&allow
                                    message:&message
                                      error:NULL];
    });
    ok(!allow, @"onBeforeOpen 可以 deny");
    eqStr(message, @"blocked by test", @"deny 原因回传");
    allow = NO;
    RunOnRuntimeQueue(runtime.queue, ^{
        [runtime evaluateInstanceGuardEvent:@"onBeforeOpen"
                                   instance:@{ @"id": @"ok" }
                                    changes:nil
                                      allow:&allow
                                    message:&message
                                      error:NULL];
    });
    ok(allow, @"onBeforeOpen 可以 allow");
    allow = NO;
    RunOnRuntimeQueue(runtime.queue, ^{
        [runtime evaluateInstanceGuardEvent:@"onBeforeEdit"
                                   instance:@{ @"id": @"ok" }
                                    changes:@{ @"safe": @YES }
                                      allow:&allow
                                    message:&message
                                      error:NULL];
    });
    ok(allow, @"onBeforeEdit 收到 changes 并可 allow");

    A2PluginJSRuntime *noPermission = MakeRuntime(script, @[], [NSSet set], nil, NULL);
    ok(LoadRuntime(noPermission, &error), @"无 instance.guard 插件载入");
    allow = NO;
    RunOnRuntimeQueue(noPermission.queue, ^{
        [noPermission evaluateInstanceGuardEvent:@"onBeforeOpen"
                                         instance:@{ @"id": @"blocked" }
                                          changes:nil
                                            allow:&allow
                                          message:&message
                                            error:NULL];
    });
    ok(allow, @"未授权 instance.guard ⇒ 默认 allow");
}

/// 回归：主页启动现在走 manager 的 onBeforeOpen。这里用真实 manager + 真实 JSCore
/// 覆盖「26.2 拒绝 / 其它版本允许」和实例字典字段，防止 UI 接线后才发现回调没执行。
static void testManagerLaunchGuard(void) {
    printf("\n--- launch guard：manager allow / deny ---\n");
    if (!A2PluginJSCoreAvailable()) {
        printf("[skip] 没有 JavaScriptCore\n");
        return;
    }
    NSString *root = TempDirectory();
    NSString *script =
        @"definePlugin({\n"
        @"  onBeforeOpen: function (instance) {\n"
        @"    if (instance.id === '26.2') {\n"
        @"      return { allow: false, message: 'blocked launch' };\n"
        @"    }\n"
        @"    return { allow: true };\n"
        @"  }\n"
        @"});\n";
    [script writeToFile:[root stringByAppendingPathComponent:@"entry.js"]
             atomically:YES
               encoding:NSUTF8StringEncoding
                  error:NULL];
    A2PluginJSRuntimeDescriptor *descriptor =
        [[A2PluginJSRuntimeDescriptor alloc]
         initWithPluginId:@"top.example.launchguard"
           pluginVersion:@"1.0.0"
           rootDirectory:root
                manifest:ManifestWithPermissions(@[ @"instance.guard" ], @"entry.js", @"js")
      grantedPermissions:[NSSet setWithObject:@"instance.guard"]];
    A2TestRuntimeSource *source = [A2TestRuntimeSource new];
    source.descriptors = @[ descriptor ];
    A2PluginJSRuntimeManager *manager =
        [[A2PluginJSRuntimeManager alloc] initWithSource:source
                                                hostInfo:@{ @"apiVersion": @1,
                                                            @"hostVersion": @"0.1.0",
                                                            @"platform": @"ios" }
                                            dataProvider:[[A2TestRuntimeDataProvider alloc] init]
                                                 logSink:^(NSString *line) { (void)line; }];
    [manager startAfterFirstFrame];
    ok(WaitUntil(^BOOL {
        return manager.runtimes.count == 1 && manager.runtimes.firstObject.isBooted;
    }, 3.0), @"launch guard 插件已启动");

    NSDictionary *info =
        [A2PluginJSRuntimeManager instanceGuardInfoWithId:@"26.2"
                                                     name:@"26.2"
                                                versionId:@"26.2"
                                                   loader:@"Fabric"
                                                isCurrent:YES];
    eqStr(info[@"id"], @"26.2", @"实例字典 id");
    eqStr(info[@"name"], @"26.2", @"实例字典 name");
    eqStr(info[@"versionId"], @"26.2", @"实例字典 versionId");
    eqStr(info[@"loader"], @"Fabric", @"实例字典 loader");
    ok([info[@"isCurrent"] boolValue], @"实例字典 isCurrent");

    BOOL allow = YES;
    NSString *message = nil;
    BOOL evaluated = [manager evaluateInstanceGuardEvent:@"onBeforeOpen"
                                                instance:info
                                                 changes:@{}
                                                   allow:&allow
                                                 message:&message];
    ok(!evaluated, @"launch guard 拒绝时整体返回 NO");
    ok(!allow, @"launch guard 26.2 被拒绝");
    eqStr(message, @"blocked launch", @"launch guard 拒绝原因回传");

    NSDictionary *other =
        [A2PluginJSRuntimeManager instanceGuardInfoWithId:@"26.3"
                                                     name:@"26.3"
                                                versionId:@"26.3"
                                                   loader:@"Fabric"
                                                isCurrent:NO];
    allow = NO;
    message = nil;
    evaluated = [manager evaluateInstanceGuardEvent:@"onBeforeOpen"
                                           instance:other
                                            changes:@{}
                                              allow:&allow
                                            message:&message];
    ok(evaluated && allow, @"launch guard 其它版本允许继续启动");
    [manager stopAll];
}

#pragma mark - main

int main(void) {
    @autoreleasepool {
        printf("=== P3a JSCore runtime tests（JavaScriptCore %s）===\n",
               A2PluginJSCoreAvailable() ? "可用" : "不可用");
        testManifestEntryRules();
        testPermissionGates();
        testReadOnlyMetadata();
        testDisabledGlobals();
        testLifecycleOrder();
        testExceptionIsolation();
        testTimeoutBudget();
        testTrueInterruptAndRecovery();
        testWriteAPIs();
        testAdvancedLaunchAPIs();
        testToastSink();
        testSettingsProvider();
        testManagerPhaseB();
        testBaseSurfaces();
        testPathCapabilityInjection();
        testCrossPluginTokenAndWrite();
        testExportAndArchive();
        testNetworkSurface();
        testDownloadSurface();
        testInstanceGuard();
        testManagerLaunchGuard();
        printf("\n结果：PASS=%d FAIL=%d\n", gPass, gFail);
        return gFail == 0 ? 0 : 1;
    }
}
