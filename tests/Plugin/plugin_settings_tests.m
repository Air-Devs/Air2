//
//  plugin_settings_tests.m
//  Air2 —— tests/Plugin：★settings.section 开关值持久化★
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  直接链接真实实现：
//    Air2/Core/Plugin/A2PluginSettingsStore.m
//    Air2/Core/Plugin/A2PluginRegistry.m（默认 Plugins 目录）
//    Air2/Core/Plugin/A2PluginManifest.m（pluginId / 错误码）
//

#import <Foundation/Foundation.h>

#import "A2PluginSettingsStore.h"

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

static NSString *TempDirectory(void) {
    NSString *directory = [NSTemporaryDirectory()
                           stringByAppendingPathComponent:
                           [NSString stringWithFormat:@"a2plugin_settings_%@",
                            NSUUID.UUID.UUIDString]];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    return directory;
}

static NSString *ErrorCode(NSError *error) {
    if (![error.domain isEqualToString:A2PluginSettingsErrorDomain]) return @"(域不符)";
    switch (error.code) {
        case A2PluginSettingsErrorRead: return @"read";
        case A2PluginSettingsErrorFormat: return @"format";
        case A2PluginSettingsErrorWrite: return @"write";
        case A2PluginSettingsErrorInvalidKey: return @"key";
        default: return @"?";
    }
}

static void testRoundTrip(void) {
    printf("\n--- 开关值：首次为空 / 原子落盘 / 重读保留 ---\n");
    NSString *directory = TempDirectory();
    A2PluginSettingsStore *store =
        [[A2PluginSettingsStore alloc] initWithPluginsDirectory:directory];
    NSError *error = nil;
    ok([store loadWithError:&error], @"没有文件时按空表载入");
    ok(![[NSFileManager defaultManager] fileExistsAtPath:store.settingsPath],
       @"只读不创建文件");
    ok(![store boolForPluginId:@"top.example.one" key:@"debug" defaultValue:NO],
       @"未保存的键返回默认值 NO");

    error = nil;
    ok([store applyBoolValue:YES forPluginId:@"top.example.one" key:@"debug" error:&error],
       @"写入 debug=YES");
    ok([[NSFileManager defaultManager] fileExistsAtPath:store.settingsPath],
       @"写入后创建 plugin-settings.json");
    ok([store boolForPluginId:@"top.example.one" key:@"debug" defaultValue:NO],
       @"同一实例读回 YES");

    A2PluginSettingsStore *reloaded =
        [[A2PluginSettingsStore alloc] initWithPluginsDirectory:directory];
    ok([reloaded loadWithError:&error], @"新实例重读成功");
    ok([reloaded boolForPluginId:@"top.example.one" key:@"debug" defaultValue:NO],
       @"持久化后新实例读到 YES");
    ok(![reloaded boolForPluginId:@"top.example.two" key:@"debug" defaultValue:NO],
       @"按 pluginId 隔离，另一个插件仍是默认值");
}

static void testKeyValidationAndLimit(void) {
    printf("\n--- 键名校验 / 单插件 64 键上限 ---\n");
    NSString *directory = TempDirectory();
    A2PluginSettingsStore *store =
        [[A2PluginSettingsStore alloc] initWithPluginsDirectory:directory];
    NSError *error = nil;
    ok(![store applyBoolValue:YES forPluginId:@"../escape" key:@"debug" error:&error],
       @"非法 pluginId 被拒");
    ok([ErrorCode(error) isEqualToString:@"key"], @"非法 pluginId 报 InvalidKey");

    error = nil;
    ok(![store applyBoolValue:YES forPluginId:@"top.example.one" key:@"" error:&error],
       @"空 key 被拒");
    ok([ErrorCode(error) isEqualToString:@"key"], @"空 key 报 InvalidKey");
    error = nil;
    ok(![store applyBoolValue:YES forPluginId:@"top.example.one" key:@"Bad Key" error:&error],
       @"含空格 / 大写 key 被拒");

    NSInteger written = 0;
    for (NSInteger i = 0; i < (NSInteger)A2PluginSettingsMaxKeysPerPlugin; i++) {
        NSString *key = [NSString stringWithFormat:@"item%ld", (long)i];
        if ([store applyBoolValue:(i % 2 == 0)
                forPluginId:@"top.example.limit"
                        key:key
                      error:NULL]) {
            written++;
        }
    }
    eqInt(written, (NSInteger)A2PluginSettingsMaxKeysPerPlugin, @"前 64 个键全部写入");
    error = nil;
    ok(![store applyBoolValue:YES forPluginId:@"top.example.limit" key:@"item64" error:&error],
       @"第 65 个键被拒");
    ok([ErrorCode(error) isEqualToString:@"key"], @"上限错误码是 InvalidKey");
    eqInt((NSInteger)[store valuesForPluginId:@"top.example.limit"].count, 64,
          @"快照仍是 64 个键");
}

static void testPruneAndRemove(void) {
    printf("\n--- 卸载清理 / 删除幂等 ---\n");
    NSString *directory = TempDirectory();
    A2PluginSettingsStore *store =
        [[A2PluginSettingsStore alloc] initWithPluginsDirectory:directory];
    ok([store applyBoolValue:YES forPluginId:@"top.example.keep" key:@"debug" error:NULL],
       @"写入 keep");
    ok([store applyBoolValue:YES forPluginId:@"top.example.drop" key:@"debug" error:NULL],
       @"写入 drop");

    NSError *error = nil;
    ok([store pruneToPluginIds:[NSSet setWithObject:@"top.example.keep"] error:&error],
       @"只保留已安装的 keep");
    eqInt((NSInteger)[store valuesForPluginId:@"top.example.drop"].count, 0,
          @"drop 的值被清掉");
    ok([store boolForPluginId:@"top.example.keep" key:@"debug" defaultValue:NO],
       @"keep 的值还在");

    ok([store removeValuesForPluginId:@"top.example.keep" error:&error],
       @"删除 keep 的值");
    ok([store removeValuesForPluginId:@"top.example.keep" error:&error],
       @"重复删除是幂等的");
    eqInt((NSInteger)[store valuesForPluginId:@"top.example.keep"].count, 0,
          @"删除后没有残留");
}

static void testCorruptFileIsNotOverwritten(void) {
    printf("\n--- 损坏文件：拒读且一个字节都不改 ---\n");
    NSString *directory = TempDirectory();
    NSString *path = [directory stringByAppendingPathComponent:@"plugin-settings.json"];
    NSData *garbage = [@"{not-json" dataUsingEncoding:NSUTF8StringEncoding];
    [garbage writeToFile:path atomically:YES];
    NSData *before = [NSData dataWithContentsOfFile:path];

    A2PluginSettingsStore *store =
        [[A2PluginSettingsStore alloc] initWithPluginsDirectory:directory];
    NSError *error = nil;
    ok(![store loadWithError:&error], @"损坏 JSON 载入失败");
    ok([ErrorCode(error) isEqualToString:@"format"], @"损坏 JSON 报 Format 错误");
    ok([[NSData dataWithContentsOfFile:path] isEqualToData:before],
       @"载入失败不覆写原文件");
    ok(![store applyBoolValue:YES forPluginId:@"top.example.one" key:@"debug" error:&error],
       @"载入失败后写入被拒（不会拿空表覆盖）");
    ok([[NSData dataWithContentsOfFile:path] isEqualToData:before],
       @"写入被拒后原文件仍未改变");

    NSData *badVersion = [@"{\"formatVersion\":9,\"plugins\":{}}"
                          dataUsingEncoding:NSUTF8StringEncoding];
    [badVersion writeToFile:path atomically:YES];
    A2PluginSettingsStore *other =
        [[A2PluginSettingsStore alloc] initWithPluginsDirectory:directory];
    ok(![other loadWithError:&error], @"未来 formatVersion 载入失败");
    ok([ErrorCode(error) isEqualToString:@"format"], @"版本不符报 Format");
}

static void testNonBooleanValueRejected(void) {
    printf("\n--- 非布尔值不冒充开关 ---\n");
    NSString *directory = TempDirectory();
    NSString *path = [directory stringByAppendingPathComponent:@"plugin-settings.json"];
    NSData *json = [@"{\"formatVersion\":1,\"plugins\":{\"top.example.one\":{\"debug\":\"yes\"}}}"
                    dataUsingEncoding:NSUTF8StringEncoding];
    [json writeToFile:path atomically:YES];
    A2PluginSettingsStore *store =
        [[A2PluginSettingsStore alloc] initWithPluginsDirectory:directory];
    NSError *error = nil;
    ok(![store loadWithError:&error], @"字符串值被拒（只接受布尔）");
    ok([[NSData dataWithContentsOfFile:path] isEqualToData:json],
       @"类型错误不覆写原文件");
}

int main(void) {
    @autoreleasepool {
        printf("=== settings.section 持久化测试 ===\n");
        testRoundTrip();
        testKeyValidationAndLimit();
        testPruneAndRemove();
        testCorruptFileIsNotOverwritten();
        testNonBooleanValueRejected();
        printf("\n结果：PASS=%d FAIL=%d\n", gPass, gFail);
        return gFail == 0 ? 0 : 1;
    }
}
