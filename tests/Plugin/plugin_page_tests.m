//
//  plugin_page_tests.m
//  Air2 —— tests/Plugin：内置 HTML 页面（Step 8）单测
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  测什么（直接链接真实实现）：
//    A2PluginManifest.m        ← type: html / entry 校验
//    A2PluginNetworkPolicy.m   ← 默认禁网 / 按插件持久化 / 未申请不许开
//    A2PluginPageResource.m    ← air2plugin:// 只读解析 / 路径穿越 / 跨插件 host
//    A2PluginRegistry.m        ← networkAllowed 落盘与旧表缺字段
//
//  这些用例是「默认禁网」的可执行判据：路径穿越、编码后的 `..`、没有申请权限却打开
//  开关，任何一条变绿都说明边界破了。
//

#import <Foundation/Foundation.h>

#import "A2PluginManifest.h"
#import "A2PluginNetworkPolicy.h"
#import "A2PluginPageResource.h"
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

static void eqStr(NSString *got, NSString *want, NSString *what) {
    ok([got isEqualToString:want],
       [NSString stringWithFormat:@"%@（得到 %@，期望 %@）", what, got, want]);
}

static void eqInt(NSInteger got, NSInteger want, NSString *what) {
    ok(got == want, [NSString stringWithFormat:@"%@（得到 %ld，期望 %ld）",
                     what, (long)got, (long)want]);
}

static NSString *ErrorCode(NSError *error) {
    return error.userInfo[A2PluginErrorCodeKey];
}

static NSMutableDictionary *HTMLManifest(void) {
    return [@{
        @"formatVersion": @2,
        @"id": @"top.example.help",
        @"name": @"帮助页面",
        @"version": @"1.0.0",
        @"type": @"html",
        @"air2": @{@"host": @{@"apiVersion": @1}},
        @"platforms": @[@"ios"],
        @"permissions": @[@"network.http"],
        @"entry": @"html/index.html",
        @"files": @[
            @{@"path": @"html/index.html",
              @"sha256": @"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
              @"size": @128},
        ],
    } mutableCopy];
}

static NSError *Validate(NSDictionary *dictionary) {
    NSError *error = nil;
    A2PluginManifest *manifest = [A2PluginManifest manifestWithDictionary:dictionary
                                                                   limits:A2PluginDefaultLimits()
                                                                    error:&error];
    return manifest ? nil : error;
}

static void expectReject(NSString *what, NSDictionary *dictionary, NSString *code) {
    NSError *error = Validate(dictionary);
    if (!error) {
        ok(NO, [NSString stringWithFormat:@"%@（应当拒装，但解析成功了）", what]);
        return;
    }
    ok([ErrorCode(error) isEqualToString:code],
       [NSString stringWithFormat:@"%@（得到 %@，期望 %@；原因：%@）",
        what, ErrorCode(error), code, error.localizedDescription]);
}

#pragma mark - manifest

static void testHTMLManifest(void) {
    NSError *error = nil;
    A2PluginManifest *manifest = [A2PluginManifest manifestWithDictionary:HTMLManifest()
                                                                   limits:A2PluginDefaultLimits()
                                                                    error:&error];
    ok(manifest != nil, @"合法 html manifest 能过校验");
    ok(manifest.type == A2PluginTypeHTML, @"type: html 解析成 A2PluginTypeHTML");
    eqStr(manifest.entry, @"html/index.html", @"html 的 entry 保留原值");

    NSMutableDictionary *nested = HTMLManifest();
    nested[@"entry"] = @"html/docs/page.html";
    ok(Validate(nested) == nil, @"html/ 下嵌套目录的页面入口合法");

    NSMutableDictionary *missing = HTMLManifest();
    [missing removeObjectForKey:@"entry"];
    expectReject(@"html 类型缺 entry", missing, @"E_FIELD");

    NSMutableDictionary *notHTMLDir = HTMLManifest();
    notHTMLDir[@"entry"] = @"index.html";
    expectReject(@"entry 不在 html/ 目录", notHTMLDir, @"E_FIELD");

    NSMutableDictionary *notHTMLSuffix = HTMLManifest();
    notHTMLSuffix[@"entry"] = @"html/page.js";
    expectReject(@"entry 不是 .html 后缀", notHTMLSuffix, @"E_FIELD");

    NSMutableDictionary *traversal = HTMLManifest();
    traversal[@"entry"] = @"html/../manifest.json";
    expectReject(@"entry 含 .. 路径穿越", traversal, @"E_PATH");

    NSMutableDictionary *remote = HTMLManifest();
    remote[@"entry"] = @"https://evil.example/page.html";
    expectReject(@"entry 是远程 URL", remote, @"E_FIELD");

    NSMutableDictionary *doubleSlash = HTMLManifest();
    doubleSlash[@"entry"] = @"html//index.html";
    expectReject(@"entry 含空段", doubleSlash, @"E_FIELD");

    NSMutableDictionary *jsonWithEntry = HTMLManifest();
    jsonWithEntry[@"type"] = @"json";
    jsonWithEntry[@"permissions"] = @[@"ui.contribute"];
    expectReject(@"type=json 仍不允许 entry", jsonWithEntry, @"E_FIELD");

    ok(A2PluginIsValidHTMLEntryPath(@"html/index.html"), @"校验函数接受 html/index.html");
    ok(!A2PluginIsValidHTMLEntryPath(@"html/.hidden.html"), @"校验函数拒绝隐藏页面");
    ok(!A2PluginIsValidHTMLEntryPath(@"html/index.html?x=1"), @"校验函数拒绝带查询串的入口");
    ok(!A2PluginIsValidHTMLEntryPath(nil), @"校验函数拒绝 nil");
}

#pragma mark - registry / network policy

static NSString *HashChar(char c) {
    NSMutableString *digest = [NSMutableString stringWithCapacity:64];
    for (NSUInteger i = 0; i < 64; i++) [digest appendFormat:@"%c", c];
    return digest;
}

static NSString *TempDirectory(void) {
    NSString *directory = [NSTemporaryDirectory()
                           stringByAppendingPathComponent:
                           [NSString stringWithFormat:@"a2plugin_page_%@", NSUUID.UUID.UUIDString]];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    return directory;
}

static A2PluginRegistryEntry *MakeEntry(NSString *pluginId) {
    A2PluginRegistryEntry *entry = [[A2PluginRegistryEntry alloc] init];
    entry.pluginId = pluginId;
    entry.version = @"1.0.0";
    entry.packageHash = [@"sha256:" stringByAppendingString:HashChar('a')];
    entry.sourceKind = @"local-import";
    entry.sourceDetail = @"help.air2plugin";
    entry.sourceInstalledAt = @"2026-11-28T10:00:00Z";
    entry.permissionSet = @"network.http:medium";
    entry.permissionsGranted = @[@"network.http"];
    entry.enabled = YES;
    entry.installedAt = @"2026-11-28T10:00:00Z";
    entry.updatedAt = @"2026-11-28T10:00:00Z";
    return entry;
}

static A2PluginManifest *HTMLManifestObject(void) {
    NSError *error = nil;
    A2PluginManifest *manifest = [A2PluginManifest manifestWithDictionary:HTMLManifest()
                                                                   limits:A2PluginDefaultLimits()
                                                                    error:&error];
    ok(manifest != nil, @"network policy 用例的 manifest 能构造");
    return manifest;
}

static void testNetworkPolicy(void) {
    NSString *directory = TempDirectory();
    A2PluginRegistry *registry = [[A2PluginRegistry alloc] initWithPluginsDirectory:directory];
    A2PluginRegistryEntry *helpEntry = MakeEntry(@"top.example.help");
    A2PluginRegistryEntry *otherEntry = MakeEntry(@"top.example.other");
    NSError *upsertError = nil;
    ok([registry upsertEntry:helpEntry error:&upsertError], @"写入 help 条目");
    ok([registry upsertEntry:otherEntry error:&upsertError], @"写入 other 条目");

    A2PluginNetworkPolicy *policy = [[A2PluginNetworkPolicy alloc] initWithRegistry:registry];
    A2PluginManifest *manifest = HTMLManifestObject();

    ok([A2PluginNetworkPolicy manifestRequestsNetwork:manifest],
       @"申请了 network.http 的 manifest 被识别为需要联网");
    ok(![policy isNetworkAllowedForPluginId:@"top.example.help" manifest:manifest],
       @"联网开关默认关（即使 manifest 申请了权限）");

    __block NSInteger notificationCount = 0;
    id observer = [NSNotificationCenter.defaultCenter
        addObserverForName:A2PluginNetworkPolicyDidChangeNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
        NSString *pluginId = note.userInfo[A2PluginNetworkPolicyPluginIdKey];
        if ([pluginId isEqualToString:@"top.example.help"]) notificationCount += 1;
    }];

    NSError *setError = nil;
    ok([policy updateNetworkAllowed:YES
                    forPluginId:@"top.example.help"
                       manifest:manifest
                          error:&setError],
       @"用户可以把申请过权限的插件联网打开");
    eqInt(notificationCount, 1, @"打开联网会发一条变更通知");
    ok(![policy isNetworkAllowedForPluginId:@"top.example.other" manifest:manifest],
       @"联网开关按插件独立：另一个插件仍是关");
    ok([policy isNetworkAllowedForPluginId:@"top.example.help" manifest:manifest],
       @"同一个 policy 读回已打开状态");

    A2PluginRegistry *reloaded = [[A2PluginRegistry alloc] initWithPluginsDirectory:directory];
    NSError *loadError = nil;
    ok([reloaded loadWithError:&loadError], @"重读注册表成功");
    A2PluginNetworkPolicy *reloadedPolicy =
        [[A2PluginNetworkPolicy alloc] initWithRegistry:reloaded];
    ok([reloadedPolicy isNetworkAllowedForPluginId:@"top.example.help" manifest:manifest],
       @"联网开关持久化：新建 registry 读回仍是打开");
    ok(![reloadedPolicy isNetworkAllowedForPluginId:@"top.example.other" manifest:manifest],
       @"持久化后另一个插件仍是默认关");

    NSError *offError = nil;
    ok([reloadedPolicy updateNetworkAllowed:NO
                            forPluginId:@"top.example.help"
                               manifest:manifest
                                  error:&offError],
       @"用户可以关闭联网");
    A2PluginRegistry *reloadedAgain =
        [[A2PluginRegistry alloc] initWithPluginsDirectory:directory];
    [reloadedAgain loadWithError:NULL];
    ok(![[[A2PluginNetworkPolicy alloc] initWithRegistry:reloadedAgain]
            isNetworkAllowedForPluginId:@"top.example.help" manifest:manifest],
       @"关闭后立即落盘：重读仍是关");

    // 先把条目恢复成「曾经打开过」，再证明「manifest 不再申请 ⇒ 页面按禁网处理」。
    NSError *reopenError = nil;
    ok([reloadedPolicy updateNetworkAllowed:YES
                            forPluginId:@"top.example.help"
                               manifest:manifest
                                  error:&reopenError],
       @"重新打开联网以验证权限门优先");

    NSMutableDictionary *noNetwork = HTMLManifest();
    noNetwork[@"permissions"] = @[];
    NSError *noNetworkError = nil;
    A2PluginManifest *noNetworkManifest =
        [A2PluginManifest manifestWithDictionary:noNetwork
                                          limits:A2PluginDefaultLimits()
                                           error:&noNetworkError];
    ok(noNetworkManifest != nil, @"未申请联网的 html manifest 本身能通过校验");
    NSError *forbiddenError = nil;
    ok(![reloadedPolicy updateNetworkAllowed:YES
                             forPluginId:@"top.example.help"
                                manifest:noNetworkManifest
                                   error:&forbiddenError],
       @"manifest 没申请 network.http / ui.web 时不能打开联网开关");
    ok(forbiddenError != nil, @"拒绝打开联网开关时给出错误原因");
    ok(![reloadedPolicy isNetworkAllowedForPluginId:@"top.example.help"
                                          manifest:noNetworkManifest],
       @"未申请联网的插件即使条目里曾有 true 也按禁网处理");

    // ui.web 也是合法的声明（critical 权限词表原样保留）：页面联网仍由页面开关同意。
    A2PluginRegistryEntry *webEntry = MakeEntry(@"top.example.web");
    webEntry.permissionsGranted = @[];
    webEntry.permissionSet = @"ui.web:critical";
    webEntry.criticalGrants = @[];
    ok([registry upsertEntry:webEntry error:NULL], @"写入只申请 ui.web 的条目");
    NSMutableDictionary *webDict = HTMLManifest();
    webDict[@"id"] = @"top.example.web";
    webDict[@"permissions"] = @[@"ui.web"];
    NSError *webError = nil;
    A2PluginManifest *webManifest = [A2PluginManifest manifestWithDictionary:webDict
                                                                      limits:A2PluginDefaultLimits()
                                                                       error:&webError];
    ok(webManifest != nil, @"ui.web 的 html manifest 能构造");
    NSError *webSetError = nil;
    ok([reloadedPolicy updateNetworkAllowed:YES
                                forPluginId:@"top.example.web"
                                   manifest:webManifest
                                      error:&webSetError],
       @"ui.web 声明也能打开页面联网（实际同意是页面开关）");
    ok([reloadedPolicy isNetworkAllowedForPluginId:@"top.example.web"
                                          manifest:webManifest],
       @"ui.web 打开后按联网处理");

    A2PluginRegistryEntry *legacy =
        [A2PluginRegistryEntry entryWithDictionary:@{
            @"id": @"top.example.legacy",
            @"version": @"1.0.0",
            @"packageHash": [@"sha256:" stringByAppendingString:HashChar('b')],
            @"source": @{@"kind": @"local-import", @"installedAt": @"2026-11-28T10:00:00Z"},
            @"installedAt": @"2026-11-28T10:00:00Z",
            @"updatedAt": @"2026-11-28T10:00:00Z",
        } error:NULL];
    ok(legacy != nil && !legacy.networkAllowed,
       @"旧 registry 缺 networkAllowed 字段时读成默认关");

    [NSNotificationCenter.defaultCenter removeObserver:observer];
}

#pragma mark - page resource

static NSString *MakePluginRoot(void) {
    NSString *root = TempDirectory();
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:[root stringByAppendingPathComponent:@"html/css"]
  withIntermediateDirectories:YES
                   attributes:nil
                        error:NULL];
    [@"<html>ok</html>" writeToFile:[root stringByAppendingPathComponent:@"html/index.html"]
                         atomically:YES
                           encoding:NSUTF8StringEncoding
                              error:NULL];
    [@"body{}" writeToFile:[root stringByAppendingPathComponent:@"html/css/app.css"]
                atomically:YES
                  encoding:NSUTF8StringEncoding
                     error:NULL];
    [@"secret" writeToFile:[root stringByAppendingPathComponent:@"secret.txt"]
                atomically:YES
                  encoding:NSUTF8StringEncoding
                     error:NULL];
    return root;
}

static void testPageResource(void) {
    NSString *root = MakePluginRoot();
    A2PluginPageResourceResolver *resolver =
        [[A2PluginPageResourceResolver alloc] initWithPluginRootDirectory:root];

    NSError *error = nil;
    NSURL *index = [resolver fileURLForRelativePath:@"html/index.html" error:&error];
    ok(index != nil, @"html/index.html 能解析成文件 URL");
    ok([index.path hasSuffix:@"/html/index.html"], @"解析结果落在 html/ 下");

    NSURL *css = [resolver fileURLForRelativePath:@"html/css/app.css" error:&error];
    ok(css != nil, @"html/ 子目录里的样式能解析");

    ok([resolver fileURLForRelativePath:@"html/../secret.txt" error:&error] == nil,
       @"html/../ 穿越被拒绝");
    ok([resolver fileURLForRelativePath:@"/html/index.html" error:&error] == nil,
       @"绝对路径被拒绝");
    ok([resolver fileURLForRelativePath:@"html/./index.html" error:&error] == nil,
       @"隐藏段 / . 段被拒绝");
    ok([resolver fileURLForRelativePath:@"manifest.json" error:&error] == nil,
       @"html/ 之外的文件被拒绝");
    ok([resolver fileURLForRelativePath:@"html/missing.html" error:&error] == nil,
       @"不存在的文件被拒绝");
    ok([resolver fileURLForRelativePath:@"html\\index.html" error:&error] == nil,
       @"反斜杠路径被拒绝");

    NSURL *pageURL = [NSURL URLWithString:@"air2plugin://top.example.help/html/index.html"];
    NSURL *file = [resolver fileURLForRequestURL:pageURL
                                        pluginId:@"top.example.help"
                                           error:&error];
    ok(file != nil, @"air2plugin://<id>/html/... 能解析");

    NSURL *wrongHost = [NSURL URLWithString:@"air2plugin://top.example.evil/html/index.html"];
    ok([resolver fileURLForRequestURL:wrongHost
                             pluginId:@"top.example.help"
                                error:&error] == nil,
       @"跨插件 host 被拒绝");

    NSURL *encodedTraversal =
        [NSURL URLWithString:@"air2plugin://top.example.help/html/%2e%2e/secret.txt"];
    ok([resolver fileURLForRequestURL:encodedTraversal
                             pluginId:@"top.example.help"
                                error:&error] == nil,
       @"编码后的 %2e%2e 穿越被拒绝");

    NSURL *encodedSlash =
        [NSURL URLWithString:@"air2plugin://top.example.help/html/..%2fsecret.txt"];
    ok([resolver fileURLForRequestURL:encodedSlash
                             pluginId:@"top.example.help"
                                error:&error] == nil,
       @"编码后的 ..%2f 穿越被拒绝");

    NSURL *wrongScheme = [NSURL URLWithString:@"https://example.com/html/index.html"];
    ok([resolver fileURLForRequestURL:wrongScheme
                             pluginId:@"top.example.help"
                                error:&error] == nil,
       @"非 air2plugin scheme 被拒绝");

    eqStr([A2PluginPageResourceResolver mimeTypeForPathExtension:@"html"],
          @"text/html; charset=utf-8", @"html MIME");
    eqStr([A2PluginPageResourceResolver mimeTypeForPathExtension:@"CSS"],
          @"text/css; charset=utf-8", @"css MIME 大小写不敏感");
    eqStr([A2PluginPageResourceResolver mimeTypeForPathExtension:@"bin"],
          @"application/octet-stream", @"未知扩展名回落到 octet-stream");
}

#pragma mark - main

int main(void) {
    @autoreleasepool {
        testHTMLManifest();
        testNetworkPolicy();
        testPageResource();
        printf("\n[plugin_page_tests] PASS=%d FAIL=%d\n", gPass, gFail);
    }
    return gFail == 0 ? 0 : 1;
}
