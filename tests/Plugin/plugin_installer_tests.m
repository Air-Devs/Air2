//
//  plugin_installer_tests.m
//  Air2 —— tests/Plugin：★插件安装器单测（原子安装 / 卸载 / 回退 / zip 安全）★
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  测什么（直接链接真实实现，不是文本镜像）：
//    Air2/Core/Plugin/A2PluginInstaller.m          ← 安装 / 卸载 / 回退 / 版本规则
//    Air2/Core/Plugin/A2PluginPackageExtractor.m   ← 中央目录预检 / 解压 / 完整性 / 摘要
//    Air2/Core/Addons/A2ZipReader.m                ← 条目元数据 / 流式解压 / 本地头核对
//
//  为什么要有它：
//    「拒装」的每一条理由都必须是可执行的绿或红。zip 炸弹、穿越条目、符号链接、
//    同版本换包、降级，这些不是文档里的修辞 —— 下面每一条都用真实 zip 字节喂一遍。
//    能构造出来的攻击包必须真的被拒，且磁盘上不留痕迹。
//
//  运行：python3 tests/Plugin/run_plugin_tests.py   （需 macOS + clang；Windows 无 clang 属预期）
//

#import <Foundation/Foundation.h>

#import <CommonCrypto/CommonDigest.h>
#import <zlib.h>

#import "A2PluginInstaller.h"
#import "A2PluginLaunchChainRisk.h"
#import "A2PluginManifest.h"
#import "A2PluginPermissionStore.h"
#import "A2PluginRegistry.h"
#import "A2PluginUpdateService.h"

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
    return error.userInfo[A2PluginErrorCodeKey] ?: @"(无码)";
}

/// 反例：期望被拒，且错误码对得上。
static void expectReject(NSString *what, NSError *error, NSString *expectedCode) {
    if (!error) {
        ok(NO, [NSString stringWithFormat:@"%@（应当拒装，但安装成功了）", what]);
        return;
    }
    ok([ErrorCode(error) isEqualToString:expectedCode],
       [NSString stringWithFormat:@"%@（得到 %@，期望 %@；原因：%@）",
        what, ErrorCode(error), expectedCode, error.localizedDescription]);
}

#pragma mark - 摘要工具

static NSString *SHA256Hex(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

#pragma mark - zip 构造器

/// 一条待写入的测试条目。
/// 故意保留「随便什么名字 + 随便什么外部属性」的能力 —— 攻击包就是这么造出来的。
@interface TestZipEntry : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, strong) NSData *payload;
@property (nonatomic, assign) uint32_t externalAttributes;
@property (nonatomic, assign) uint16_t versionMadeBy;
@end

@implementation TestZipEntry
@end

static void AppendU16(NSMutableData *out, uint16_t value) {
    uint8_t bytes[2] = {(uint8_t)(value & 0xFF), (uint8_t)((value >> 8) & 0xFF)};
    [out appendBytes:bytes length:2];
}

static void AppendU32(NSMutableData *out, uint32_t value) {
    uint8_t bytes[4] = {(uint8_t)(value & 0xFF), (uint8_t)((value >> 8) & 0xFF),
                        (uint8_t)((value >> 16) & 0xFF), (uint8_t)((value >> 24) & 0xFF)};
    [out appendBytes:bytes length:4];
}

/// 构造 zip（只用 stored）。
/// 不压缩是刻意的：这些用例要证明的是「校验与路径规则挡住了什么」，
/// 压缩流是否正确由 tests/Core/test_zip_reader.py 另测。
static NSData *BuildZip(NSArray<TestZipEntry *> *entries) {
    NSMutableData *out = [NSMutableData data];
    NSMutableData *central = [NSMutableData data];
    NSMutableArray<NSNumber *> *offsets = [NSMutableArray array];

    for (TestZipEntry *entry in entries) {
        NSData *name = [entry.name dataUsingEncoding:NSUTF8StringEncoding];
        uint32_t offset = (uint32_t)out.length;
        [offsets addObject:@(offset)];
        uint32_t crc = (uint32_t)crc32(0, entry.payload.bytes, (uInt)entry.payload.length);

        AppendU32(out, 0x04034b50);              // 本地文件头签名
        AppendU16(out, 20);                      // 解压所需版本
        AppendU16(out, 0x0800);                  // 标志位：UTF-8 文件名
        AppendU16(out, 0);                       // 方法：stored
        AppendU16(out, 0);                       // 修改时间
        AppendU16(out, 0);                       // 修改日期
        AppendU32(out, crc);
        AppendU32(out, (uint32_t)entry.payload.length);
        AppendU32(out, (uint32_t)entry.payload.length);
        AppendU16(out, (uint16_t)name.length);
        AppendU16(out, 0);
        [out appendData:name];
        [out appendData:entry.payload];
    }

    uint32_t centralOffset = (uint32_t)out.length;
    for (NSUInteger i = 0; i < entries.count; i++) {
        TestZipEntry *entry = entries[i];
        NSData *name = [entry.name dataUsingEncoding:NSUTF8StringEncoding];
        uint32_t crc = (uint32_t)crc32(0, entry.payload.bytes, (uInt)entry.payload.length);

        AppendU32(central, 0x02014b50);          // 中央目录签名
        AppendU16(central, entry.versionMadeBy); // 生成主机（高字节 3 = Unix）
        AppendU16(central, 20);
        AppendU16(central, 0x0800);
        AppendU16(central, 0);
        AppendU16(central, 0);
        AppendU16(central, 0);
        AppendU32(central, crc);
        AppendU32(central, (uint32_t)entry.payload.length);
        AppendU32(central, (uint32_t)entry.payload.length);
        AppendU16(central, (uint16_t)name.length);
        AppendU16(central, 0);                   // extra
        AppendU16(central, 0);                   // comment
        AppendU16(central, 0);                   // 起始磁盘
        AppendU16(central, 0);                   // 内部属性
        AppendU32(central, entry.externalAttributes);
        AppendU32(central, offsets[i].unsignedIntValue);
        [central appendData:name];
    }

    [out appendData:central];
    AppendU32(out, 0x06054b50);                  // EOCD
    AppendU16(out, 0);
    AppendU16(out, 0);
    AppendU16(out, (uint16_t)entries.count);
    AppendU16(out, (uint16_t)entries.count);
    AppendU32(out, (uint32_t)central.length);
    AppendU32(out, centralOffset);
    AppendU16(out, 0);
    return out;
}

/// Unix 常规文件（0100644）与符号链接（0120777）的外部属性。
static const uint32_t kUnixRegularFileMode = 0100644u << 16;
static const uint32_t kUnixSymlinkMode = 0120777u << 16;
/// versionMadeBy 高字节 3 = Unix
static const uint16_t kMadeByUnix = 3u << 8 | 20u;

static TestZipEntry *ZipEntry(NSString *name, NSData *payload) {
    TestZipEntry *entry = [TestZipEntry new];
    entry.name = name;
    entry.payload = payload ?: [NSData data];
    entry.externalAttributes = kUnixRegularFileMode;
    entry.versionMadeBy = kMadeByUnix;
    return entry;
}

static NSData *UTF8(NSString *string) {
    return [string dataUsingEncoding:NSUTF8StringEncoding];
}

#pragma mark - manifest / 包 构造器

/// 一份最小 manifest（type: json），files 由正文生成。
static NSMutableDictionary *PluginManifest(NSString *pluginId, NSString *version) {
    return [@{
        @"formatVersion": @2,
        @"id": pluginId,
        @"name": @"测试插件",
        @"version": version,
        @"type": @"json",
        @"air2": @{@"host": @{@"apiVersion": @1}},
        @"platforms": @[@"ios"],
        @"files": @[],
    } mutableCopy];
}

/// 把「包内路径 → 内容」写进 manifest.files（真实哈希与字节数）。
static void DeclareFiles(NSMutableDictionary *manifest, NSDictionary<NSString *, NSData *> *files) {
    NSArray<NSString *> *paths = [[files allKeys] sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray<NSDictionary *> *declared = [NSMutableArray array];
    for (NSString *path in paths) {
        NSData *data = files[path];
        [declared addObject:@{@"path": path,
                              @"sha256": SHA256Hex(data),
                              @"size": @(data.length)}];
    }
    manifest[@"files"] = declared;
}

static NSData *ManifestData(NSDictionary *manifest) {
    return [NSJSONSerialization dataWithJSONObject:manifest options:0 error:NULL];
}

/// 拼一个完整包：manifest.json + 声明的文件。
static NSData *Package(NSDictionary *manifest, NSDictionary<NSString *, NSData *> *files) {
    NSMutableArray<TestZipEntry *> *entries = [NSMutableArray array];
    [entries addObject:ZipEntry(@"manifest.json", ManifestData(manifest))];
    NSArray<NSString *> *paths = [[files allKeys] sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *path in paths) {
        [entries addObject:ZipEntry(path, files[path])];
    }
    return BuildZip(entries);
}

#pragma mark - 环境

static NSString *TempDirectory(void) {
    NSString *directory = [NSTemporaryDirectory()
                           stringByAppendingPathComponent:
                           [NSString stringWithFormat:@"a2plugin_install_%@", NSUUID.UUID.UUIDString]];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    return directory;
}

/// 日志收集器：安装器的每个关键步骤都该有一行，且都带统一前缀。
static NSMutableArray<NSString *> *gLogLines = nil;

static A2PluginInstaller *MakeInstaller(NSString *pluginsDirectory,
                                        A2PluginRegistry **outRegistry) {
    A2PluginRegistry *registry =
        [[A2PluginRegistry alloc] initWithPluginsDirectory:pluginsDirectory];
    [registry loadWithError:NULL];

    A2PluginInstaller *installer = [[A2PluginInstaller alloc] initWithRegistry:registry];
    if (outRegistry) *outRegistry = registry;

    if (!gLogLines) gLogLines = [NSMutableArray array];
    installer.logSink = ^(NSString *line) {
        [gLogLines addObject:line];
    };
    return installer;
}

static A2PluginInstallSource *LocalSource(void) {
    return [A2PluginInstallSource sourceWithKind:@"local-import"
                                         detail:@"hello.air2plugin"
                                    installedAt:@"2026-10-31T10:00:00Z"];
}

/// 把包写成临时文件并返回 file URL。
static NSURL *WritePackage(NSData *packageData, NSString *fileName) {
    NSString *directory = TempDirectory();
    NSString *path = [directory stringByAppendingPathComponent:fileName];
    [packageData writeToFile:path atomically:YES];
    return [NSURL fileURLWithPath:path];
}

static BOOL FileExists(NSString *path) {
    return [[NSFileManager defaultManager] fileExistsAtPath:path];
}

/// 目录里除了给定名字之外还有没有别的东西（用来断言「失败时磁盘无残留」）。
static BOOL DirectoryContainsOnly(NSString *directory, NSSet<NSString *> *allowed) {
    NSArray<NSString *> *names = [[NSFileManager defaultManager]
                                  contentsOfDirectoryAtPath:directory error:NULL];
    for (NSString *name in names) {
        if (![allowed containsObject:name]) return NO;
    }
    return YES;
}

#pragma mark - 用例：安装成功

static void testInstallSuccess(void) {
    NSString *plugins = TempDirectory();
    A2PluginRegistry *registry = nil;
    A2PluginInstaller *installer = MakeInstaller(plugins, &registry);
    [gLogLines removeAllObjects];

    NSDictionary<NSString *, NSData *> *files = @{
        @"ui/home.json": UTF8(@"{\"slot\":\"home.toolbar.action\"}"),
        @"locales/zh-Hans.json": UTF8(@"{\"hello\":\"你好\"}"),
    };
    NSMutableDictionary *manifest = PluginManifest(@"top.example.hello", @"1.0.0");
    DeclareFiles(manifest, files);
    NSURL *url = WritePackage(Package(manifest, files), @"hello.air2plugin");

    NSError *error = nil;
    A2PluginInstallResult *result = [installer installPackageAtURL:url source:LocalSource() error:&error];
    ok(result != nil, [NSString stringWithFormat:@"好包安装成功（错误：%@）",
                       error.localizedDescription ?: @"无"]);
    ok(!result.reusedExisting, @"首次安装不是幂等重装");
    eqInt((NSInteger)result.contentHash.length, 64, @"内容摘要是 64 位 hex");

    NSString *activeDirectory = [[plugins stringByAppendingPathComponent:@"top.example.hello"]
                                 stringByAppendingPathComponent:@"1.0.0"];
    ok(FileExists([activeDirectory stringByAppendingPathComponent:@"manifest.json"]),
       @"插件目录落在 <Plugins>/<id>/<version>/，manifest.json 在里面");
    ok(FileExists([activeDirectory stringByAppendingPathComponent:@"ui/home.json"]),
       @"声明的文件都解压出来了");

    A2PluginRegistryEntry *entry = [registry entryForPluginId:@"top.example.hello"];
    ok(entry != nil, @"注册表里有条目");
    eqStr(entry.version, @"1.0.0", @"注册表版本正确");
    eqStr(entry.sourceKind, @"local-import", @"来源种类落盘");
    eqStr(entry.sourceDetail, @"hello.air2plugin", @"来源细节落盘");
    eqStr(entry.sourceInstalledAt, @"2026-10-31T10:00:00Z", @"来源安装时间落盘");
    eqStr(entry.packageHash,
          [@"sha256:" stringByAppendingString:result.contentHash],
          @"注册表哈希是 sha256:<内容摘要>");
    ok(entry.installedAt.length > 0, @"首次安装时间已写");

    ok(DirectoryContainsOnly([plugins stringByAppendingPathComponent:@".staging"], [NSSet set]),
       @"安装成功后 .staging 里没有残留");

    BOOL sawPrefix = YES;
    BOOL sawInstallStart = NO;
    for (NSString *line in gLogLines) {
        if (![line hasPrefix:@"[A2-PLUGIN] "]) sawPrefix = NO;
        if ([line rangeOfString:@"安装开始"].location != NSNotFound) sawInstallStart = YES;
    }
    ok(gLogLines.count >= 4, @"关键步骤各写了一行日志（开始 / 校验 / 换目录 / 注册表）");
    ok(sawPrefix, @"日志行统一带 [A2-PLUGIN] 前缀");
    ok(sawInstallStart, @"安装开始有一行日志");
}

#pragma mark - 用例：幂等 / 同版本换包 / 降级

static void testVersionRules(void) {
    NSString *plugins = TempDirectory();
    A2PluginRegistry *registry = nil;
    A2PluginInstaller *installer = MakeInstaller(plugins, &registry);

    NSDictionary<NSString *, NSData *> *files = @{@"ui/a.json": UTF8(@"{\"a\":1}")};
    NSMutableDictionary *manifest = PluginManifest(@"top.example.rules", @"1.0.0");
    DeclareFiles(manifest, files);
    NSData *v1Package = Package(manifest, files);
    NSURL *v1 = WritePackage(v1Package, @"v1.air2plugin");

    NSError *error = nil;
    ok([installer installPackageAtURL:v1 source:LocalSource() error:&error] != nil,
       @"1.0.0 安装成功");

    // 同 id 同版本同内容 → 幂等
    A2PluginInstallResult *reused = [installer installPackageAtURL:v1 source:LocalSource() error:&error];
    ok(reused != nil && reused.reusedExisting,
       @"同版本同内容重装视为幂等成功（不重新弹授权、不动磁盘）");

    // 同 id 同版本不同内容 → 拒装
    NSDictionary<NSString *, NSData *> *tampered = @{@"ui/a.json": UTF8(@"{\"a\":2}")};
    NSMutableDictionary *tamperedManifest = PluginManifest(@"top.example.rules", @"1.0.0");
    DeclareFiles(tamperedManifest, tampered);
    NSURL *tamperedURL = WritePackage(Package(tamperedManifest, tampered), @"v1-b.air2plugin");
    error = nil;
    A2PluginInstallResult *tamperedResult =
        [installer installPackageAtURL:tamperedURL source:LocalSource() error:&error];
    ok(tamperedResult == nil, @"同版本不同内容被拒");
    expectReject(@"同版本不同内容给 E_SAME_VERSION_DIFFERENT_CONTENT",
                 error, @"E_SAME_VERSION_DIFFERENT_CONTENT");

    // 升级到 2.0.0
    NSMutableDictionary *manifest2 = PluginManifest(@"top.example.rules", @"2.0.0");
    DeclareFiles(manifest2, files);
    NSURL *v2 = WritePackage(Package(manifest2, files), @"v2.air2plugin");
    error = nil;
    ok([installer installPackageAtURL:v2 source:LocalSource() error:&error] != nil,
       @"2.0.0 升级安装成功");

    // 降级 → 拒装
    NSMutableDictionary *manifest3 = PluginManifest(@"top.example.rules", @"1.5.0");
    DeclareFiles(manifest3, files);
    NSURL *v15 = WritePackage(Package(manifest3, files), @"v15.air2plugin");
    error = nil;
    ok([installer installPackageAtURL:v15 source:LocalSource() error:&error] == nil,
       @"降级安装被拒");
    expectReject(@"降级给 E_DOWNGRADE", error, @"E_DOWNGRADE");

    // 开发者模式放行
    installer.allowsDowngrade = YES;
    error = nil;
    A2PluginInstallResult *downgraded =
        [installer installPackageAtURL:v15 source:LocalSource() error:&error];
    ok(downgraded != nil, [NSString stringWithFormat:@"开发者模式允许降级安装（错误：%@）",
                           error.localizedDescription ?: @"无"]);
    eqStr([registry entryForPluginId:@"top.example.rules"].version, @"1.5.0",
          @"降级后注册表指向 1.5.0");
    installer.allowsDowngrade = NO;

    // 语义化版本比较：1.10.0 > 1.9.0（字符串比大小会判反）
    ok(A2PluginCompareVersions(@"1.10.0", @"1.9.0") > 0, @"1.10.0 比 1.9.0 新（按数值比，不是按字符串）");
    ok(A2PluginCompareVersions(@"1.0.0-beta", @"1.0.0") < 0, @"预发布版小于正式版");
    ok(A2PluginCompareVersions(@"1.0.0", @"1.0.0") == 0, @"同版本比较为 0");
}

#pragma mark - 用例：卸载

static void testUninstall(void) {
    NSString *plugins = TempDirectory();
    A2PluginRegistry *registry = nil;
    A2PluginInstaller *installer = MakeInstaller(plugins, &registry);

    NSDictionary<NSString *, NSData *> *files = @{@"ui/a.json": UTF8(@"{\"a\":1}")};
    NSMutableDictionary *manifest = PluginManifest(@"top.example.bye", @"1.0.0");
    DeclareFiles(manifest, files);
    NSURL *url = WritePackage(Package(manifest, files), @"bye.air2plugin");

    NSError *error = nil;
    ok([installer installPackageAtURL:url source:LocalSource() error:&error] != nil, @"装上去");
    NSString *pluginDirectory = [plugins stringByAppendingPathComponent:@"top.example.bye"];
    ok(FileExists(pluginDirectory), @"插件目录存在");

    ok([installer uninstallPluginId:@"top.example.bye" error:&error], @"卸载成功");
    ok(!FileExists(pluginDirectory), @"卸载后目录不在了");
    ok([registry entryForPluginId:@"top.example.bye"] == nil, @"卸载后注册表条目也没了");

    ok([installer uninstallPluginId:@"top.example.bye" error:&error], @"重复卸载是幂等的");

    // 内置插件不可卸
    ok([installer installPackageAtURL:url source:LocalSource() error:&error] != nil, @"再装一次");
    installer.builtinPluginIds = [NSSet setWithObject:@"top.example.bye"];
    error = nil;
    ok(![installer uninstallPluginId:@"top.example.bye" error:&error], @"内置插件卸载被拒");
    expectReject(@"内置插件给 E_BUILTIN", error, @"E_BUILTIN");
    ok(FileExists(pluginDirectory), @"被拒后目录还在");
    installer.builtinPluginIds = [NSSet set];
}

#pragma mark - 用例：回退

static void testRollback(void) {
    NSString *plugins = TempDirectory();
    A2PluginRegistry *registry = nil;
    A2PluginInstaller *installer = MakeInstaller(plugins, &registry);
    [gLogLines removeAllObjects];

    NSDictionary<NSString *, NSData *> *files = @{@"ui/a.json": UTF8(@"{\"a\":1}")};
    NSMutableDictionary *manifest1 = PluginManifest(@"top.example.roll", @"1.0.0");
    DeclareFiles(manifest1, files);
    NSURL *v1 = WritePackage(Package(manifest1, files), @"roll-v1.air2plugin");

    NSMutableDictionary *manifest2 = PluginManifest(@"top.example.roll", @"2.0.0");
    DeclareFiles(manifest2, files);
    NSURL *v2 = WritePackage(Package(manifest2, files), @"roll-v2.air2plugin");

    NSError *error = nil;
    ok([installer installPackageAtURL:v1 source:LocalSource() error:&error] != nil, @"装 1.0.0");
    ok([installer installPackageAtURL:v2 source:LocalSource() error:&error] != nil, @"升到 2.0.0");

    NSString *packages = [plugins stringByAppendingPathComponent:@"packages"];
    NSArray<NSString *> *retained = [[NSFileManager defaultManager]
                                     contentsOfDirectoryAtPath:packages error:NULL];
    ok(retained.count >= 1, @"升级后上一版被保留到 packages/");
    if (retained.count >= 1) {
        ok([retained.firstObject hasPrefix:@"top.example.roll@"],
           @"保留版目录名是 <id>@<hash>");
    }

    ok([installer rollbackPluginId:@"top.example.roll" error:&error],
       [NSString stringWithFormat:@"回退成功（错误：%@）", error.localizedDescription ?: @"无"]);
    eqStr([registry entryForPluginId:@"top.example.roll"].version, @"1.0.0",
          @"回退后注册表版本变回上一版");
    ok(FileExists([[plugins stringByAppendingPathComponent:@"top.example.roll"]
                   stringByAppendingPathComponent:@"1.0.0"]),
       @"回退后 1.0.0 目录就位");
    ok(!FileExists([[plugins stringByAppendingPathComponent:@"top.example.roll"]
                    stringByAppendingPathComponent:@"2.0.0"]),
       @"回退后 2.0.0 目录已收走（同一时刻只有一个激活版本）");

    // 回退一次之后，保留版里放的是刚被换下来的 2.0.0 —— 再回退就是 2.0.0
    ok([installer rollbackPluginId:@"top.example.roll" error:&error],
       @"可以再回退一次（保留版里是 2.0.0）");
    eqStr([registry entryForPluginId:@"top.example.roll"].version, @"2.0.0",
          @"第二次回退回到 2.0.0");

    // 没装过的插件回退
    error = nil;
    ok(![installer rollbackPluginId:@"top.example.nothing" error:&error], @"未安装的插件回退被拒");
    expectReject(@"没有上一版给 E_NO_PREVIOUS", error, @"E_NO_PREVIOUS");

    BOOL sawRollback = NO;
    for (NSString *line in gLogLines) {
        if ([line rangeOfString:@"回退完成"].location != NSNotFound) sawRollback = YES;
    }
    ok(sawRollback, @"回退完成有一行日志");
}

#pragma mark - 用例：zip 安全

static void testZipSafety(void) {
    NSString *plugins = TempDirectory();
    A2PluginInstaller *installer = MakeInstaller(plugins, NULL);

    NSDictionary<NSString *, NSData *> *files = @{@"ui/a.json": UTF8(@"{\"a\":1}")};
    NSMutableDictionary *manifest = PluginManifest(@"top.example.safe", @"1.0.0");
    DeclareFiles(manifest, files);

    // zip-slip：条目名往上跑
    NSMutableArray<TestZipEntry *> *slipEntries = [NSMutableArray array];
    [slipEntries addObject:ZipEntry(@"manifest.json", ManifestData(manifest))];
    [slipEntries addObject:ZipEntry(@"../evil.txt", UTF8(@"escaped"))];
    NSURL *slipURL = WritePackage(BuildZip(slipEntries), @"slip.air2plugin");

    NSError *error = nil;
    ok([installer installPackageAtURL:slipURL source:LocalSource() error:&error] == nil,
       @"zip-slip 包被拒");
    expectReject(@"zip-slip 给 E_PATH_ESCAPE", error, @"E_PATH_ESCAPE");
    ok(!FileExists([plugins.stringByDeletingLastPathComponent
                    stringByAppendingPathComponent:@"evil.txt"]),
       @"被拒的包没有在包目录之外写出文件");
    ok(!FileExists([plugins stringByAppendingPathComponent:@"top.example.safe"]),
       @"被拒的包没有留下插件目录");

    // 符号链接：外部属性标成 S_IFLNK
    NSMutableArray<TestZipEntry *> *linkEntries = [NSMutableArray array];
    [linkEntries addObject:ZipEntry(@"manifest.json", ManifestData(manifest))];
    TestZipEntry *link = ZipEntry(@"ui/link", UTF8(@"/etc/passwd"));
    link.externalAttributes = kUnixSymlinkMode;
    [linkEntries addObject:link];
    NSURL *linkURL = WritePackage(BuildZip(linkEntries), @"link.air2plugin");

    error = nil;
    ok([installer installPackageAtURL:linkURL source:LocalSource() error:&error] == nil,
       @"符号链接包被拒");
    expectReject(@"符号链接给 E_LINK", error, @"E_LINK");

    // 文件数超上限（默认 4096）
    NSMutableArray<TestZipEntry *> *manyEntries = [NSMutableArray array];
    [manyEntries addObject:ZipEntry(@"manifest.json", ManifestData(manifest))];
    for (NSUInteger i = 0; i < 4097; i++) {
        [manyEntries addObject:ZipEntry([NSString stringWithFormat:@"assets/f%04lu.txt",
                                         (unsigned long)i], UTF8(@"x"))];
    }
    NSURL *manyURL = WritePackage(BuildZip(manyEntries), @"many.air2plugin");
    error = nil;
    ok([installer installPackageAtURL:manyURL source:LocalSource() error:&error] == nil,
       @"文件数超过 4096 被拒");
    expectReject(@"超文件数给 E_SIZE", error, @"E_SIZE");
    ok(!FileExists([plugins stringByAppendingPathComponent:@"top.example.safe"]),
       @"超文件数的包一个字节都没落地");

    // 包体超上限：把上限调到 1 KB 来跑同一条规则（64 MB 的包没必要真造一个）
    A2PluginInstaller *smallLimitInstaller = MakeInstaller(plugins, NULL);
    A2PluginLimits limits = A2PluginDefaultLimits();
    limits.maxPackageBytes = 1024;
    smallLimitInstaller.limits = limits;
    NSMutableData *bigPayload = [NSMutableData dataWithLength:4096];
    NSDictionary<NSString *, NSData *> *bigFiles = @{@"ui/big.bin": bigPayload};
    NSMutableDictionary *bigManifest = PluginManifest(@"top.example.big", @"1.0.0");
    DeclareFiles(bigManifest, bigFiles);
    NSURL *bigURL = WritePackage(Package(bigManifest, bigFiles), @"big.air2plugin");

    error = nil;
    ok([smallLimitInstaller installPackageAtURL:bigURL source:LocalSource() error:&error] == nil,
       @"包体超过上限被拒");
    expectReject(@"超包体给 E_SIZE", error, @"E_SIZE");

    // 单文件超上限：同样用调小的上限验证规则本身
    A2PluginInstaller *singleLimitInstaller = MakeInstaller(plugins, NULL);
    A2PluginLimits singleLimits = A2PluginDefaultLimits();
    singleLimits.maxSingleFileBytes = 512;
    singleLimitInstaller.limits = singleLimits;
    NSDictionary<NSString *, NSData *> *fatFiles = @{@"ui/fat.bin": [NSMutableData dataWithLength:2048]};
    NSMutableDictionary *fatManifest = PluginManifest(@"top.example.fat", @"1.0.0");
    DeclareFiles(fatManifest, fatFiles);
    NSURL *fatURL = WritePackage(Package(fatManifest, fatFiles), @"fat.air2plugin");

    error = nil;
    ok([singleLimitInstaller installPackageAtURL:fatURL source:LocalSource() error:&error] == nil,
       @"单文件解压后超过上限被拒");
    expectReject(@"超单文件给 E_SIZE", error, @"E_SIZE");
}

#pragma mark - 用例：完整性与宿主能力门

static void testIntegrityAndHostGate(void) {
    NSString *plugins = TempDirectory();
    A2PluginInstaller *installer = MakeInstaller(plugins, NULL);

    // 清单写的哈希与实际内容不符
    NSDictionary<NSString *, NSData *> *files = @{@"ui/a.json": UTF8(@"{\"a\":1}")};
    NSMutableDictionary *manifest = PluginManifest(@"top.example.hash", @"1.0.0");
    manifest[@"files"] = @[@{@"path": @"ui/a.json",
                             @"sha256": SHA256Hex(UTF8(@"{\"a\":2}")),
                             @"size": @(files[@"ui/a.json"].length)}];
    NSURL *tampered = WritePackage(Package(manifest, files), @"tampered.air2plugin");

    NSError *error = nil;
    ok([installer installPackageAtURL:tampered source:LocalSource() error:&error] == nil,
       @"内容与清单哈希不符的包被拒");
    expectReject(@"哈希不符给 E_HASH_MISMATCH", error, @"E_HASH_MISMATCH");

    // 有文件没写进清单
    NSDictionary<NSString *, NSData *> *extraFiles =
        @{@"ui/a.json": UTF8(@"{\"a\":1}"), @"assets/hidden.bin": UTF8(@"payload")};
    NSMutableDictionary *undeclaredManifest = PluginManifest(@"top.example.undeclared", @"1.0.0");
    DeclareFiles(undeclaredManifest, @{@"ui/a.json": UTF8(@"{\"a\":1}")});
    NSURL *undeclared = WritePackage(Package(undeclaredManifest, extraFiles), @"undeclared.air2plugin");

    error = nil;
    ok([installer installPackageAtURL:undeclared source:LocalSource() error:&error] == nil,
       @"assets/ 下有文件没写进 manifest.files 的包被拒");
    expectReject(@"清单缺项给 E_FILE_SET_MISMATCH", error, @"E_FILE_SET_MISMATCH");

    // JS 插件：P1/P2 宿主不支持
    NSDictionary<NSString *, NSData *> *jsFiles = @{@"entry.js": UTF8(@"export default {};")};
    NSMutableDictionary *jsManifest = PluginManifest(@"top.example.js", @"1.0.0");
    jsManifest[@"type"] = @"js";
    jsManifest[@"entry"] = @"entry.js";
    DeclareFiles(jsManifest, jsFiles);
    NSURL *jsURL = WritePackage(Package(jsManifest, jsFiles), @"js.air2plugin");

    error = nil;
    ok([installer installPackageAtURL:jsURL source:LocalSource() error:&error] == nil,
       @"P1 阶段装 JS 插件被拒（宿主能力门）");
    expectReject(@"JS 插件给 E_TYPE_UNSUPPORTED", error, @"E_TYPE_UNSUPPORTED");

    installer.allowsJSPlugins = YES;
    error = nil;
    ok([installer installPackageAtURL:jsURL source:LocalSource() error:&error] != nil,
       @"打开 allowsJSPlugins 后 JS 插件可以装");
}

#pragma mark - 用例：完整性的双向严格相等（真机验收回归）

/// 真机验收暴露的两类「坏包能装进去」，这里逐条钉住：
///   · bad-hash：内容与 manifest.files 的 sha256 不符 → E_HASH_MISMATCH（原因里有文件名与两个哈希）
///   · bad-fileset：包里有文件不在清单里（★包根也算★，以前只查 ui/pages/assets/locales/schematics）
///   · bad-fileset：清单声明了包里没有的文件 → E_FILE_SET_MISMATCH（原因里点名那个路径）
///   · bad-empty：`files: []` 是合法包（schema 的 minItems = 0），必须装得上
///   · 没有 manifest.json → E_MANIFEST_MISSING（文档码就是机器码）
/// 每条失败都要求：暂存目录清空、没有插件目录、registry 里没有条目。
static void testIntegrityTwoWayStrictness(void) {
    NSString *plugins = TempDirectory();
    A2PluginRegistry *registry = NULL;
    A2PluginInstaller *installer = MakeInstaller(plugins, &registry);
    NSString *stagingDirectory = [plugins stringByAppendingPathComponent:@".staging"];
    NSFileManager *fileManager = NSFileManager.defaultManager;

    // ① bad-hash：清单里的 sha256 来自「另一份内容」
    NSData *declaredBytes = UTF8(@"{\"a\":1}");
    NSData *actualBytes = UTF8(@"{\"a\":2}");
    NSMutableDictionary *hashManifest = PluginManifest(@"top.example.badhash", @"1.0.0");
    hashManifest[@"files"] = @[@{@"path": @"ui/a.json",
                                 @"sha256": SHA256Hex(declaredBytes),
                                 @"size": @(declaredBytes.length)}];
    NSURL *hashURL = WritePackage(Package(hashManifest, @{@"ui/a.json": actualBytes}),
                                  @"bad-hash.air2plugin");

    NSError *error = nil;
    ok([installer installPackageAtURL:hashURL source:LocalSource() error:&error] == nil,
       @"★bad-hash：内容与清单哈希不符 ⇒ 拒装★");
    expectReject(@"bad-hash 给 E_HASH_MISMATCH", error, @"E_HASH_MISMATCH");
    ok(error != nil
       && [error.localizedDescription rangeOfString:@"ui/a.json"].location != NSNotFound,
       @"bad-hash 的原因里点名了那个文件");
    ok(error != nil
       && [error.localizedDescription rangeOfString:SHA256Hex(declaredBytes)].location != NSNotFound,
       @"bad-hash 的原因里带上了清单期望的哈希");
    ok(!FileExists([plugins stringByAppendingPathComponent:@"top.example.badhash"]),
       @"bad-hash：没有留下插件目录");
    ok([registry entryForPluginId:@"top.example.badhash"] == nil, @"bad-hash：没写 registry");
    ok(([fileManager contentsOfDirectoryAtPath:stagingDirectory error:NULL] ?: @[]).count == 0,
       @"bad-hash：暂存目录已清空");

    // ② bad-fileset（包里多文件）：多出来的那个在**包根**，不在五个目录之下
    NSDictionary<NSString *, NSData *> *declaredFiles = @{@"ui/a.json": declaredBytes};
    NSMutableDictionary *extraManifest = PluginManifest(@"top.example.badset", @"1.0.0");
    DeclareFiles(extraManifest, declaredFiles);
    NSMutableArray<TestZipEntry *> *extraEntries = [NSMutableArray array];
    [extraEntries addObject:ZipEntry(@"manifest.json", ManifestData(extraManifest))];
    [extraEntries addObject:ZipEntry(@"ui/a.json", declaredBytes)];
    [extraEntries addObject:ZipEntry(@"evil.js", UTF8(@"// 没写进清单的夹带"))];
    NSURL *extraURL = WritePackage(BuildZip(extraEntries), @"bad-fileset.air2plugin");

    error = nil;
    ok([installer installPackageAtURL:extraURL source:LocalSource() error:&error] == nil,
       @"★bad-fileset：包里有文件不在 manifest.files 里 ⇒ 拒装（包根也算）★");
    expectReject(@"包内多文件给 E_FILE_SET_MISMATCH", error, @"E_FILE_SET_MISMATCH");
    ok(error != nil
       && [error.localizedDescription rangeOfString:@"evil.js"].location != NSNotFound,
       @"bad-fileset 的原因里点名了那个多余文件");
    ok(!FileExists([plugins stringByAppendingPathComponent:@"top.example.badset"]),
       @"bad-fileset：没有留下插件目录");
    ok([registry entryForPluginId:@"top.example.badset"] == nil, @"bad-fileset：没写 registry");
    ok(([fileManager contentsOfDirectoryAtPath:stagingDirectory error:NULL] ?: @[]).count == 0,
       @"bad-fileset：暂存目录已清空");

    // ③ bad-fileset（清单多文件）：声明了 ui/ghost.json，包里没有
    NSMutableDictionary *ghostManifest = PluginManifest(@"top.example.ghost", @"1.0.0");
    DeclareFiles(ghostManifest, @{@"ui/a.json": declaredBytes,
                                  @"ui/ghost.json": UTF8(@"{\"ghost\":true}")});
    NSURL *ghostURL = WritePackage(Package(ghostManifest, declaredFiles),
                                   @"bad-fileset-ghost.air2plugin");

    error = nil;
    ok([installer installPackageAtURL:ghostURL source:LocalSource() error:&error] == nil,
       @"清单声明了包里不存在的文件 ⇒ 拒装");
    expectReject(@"清单多文件给 E_FILE_SET_MISMATCH", error, @"E_FILE_SET_MISMATCH");
    ok(error != nil
       && [error.localizedDescription rangeOfString:@"ui/ghost.json"].location != NSNotFound,
       @"清单多文件的原因里点名了那个不存在的路径");
    ok([registry entryForPluginId:@"top.example.ghost"] == nil, @"清单多文件：没写 registry");

    // ④ bad-empty：files 为空数组是**合法包**（plugin.schema.json 的 minItems = 0）
    NSMutableDictionary *emptyManifest = PluginManifest(@"top.example.empty", @"1.0.0");
    NSURL *emptyURL = WritePackage(Package(emptyManifest, @{}), @"empty.air2plugin");

    error = nil;
    A2PluginInstallResult *emptyInstalled =
        [installer installPackageAtURL:emptyURL source:LocalSource() error:&error];
    ok(emptyInstalled != nil,
       [NSString stringWithFormat:@"★0 文件包是合法的，必须装得上（错误：%@）★",
        error.localizedDescription ?: @"无"]);
    eqInt((NSInteger)[(NSArray *)emptyManifest[@"files"] count], 0, @"夹具的 files 确实是空数组");

    // ⑤ 包根没有 manifest.json → E_MANIFEST_MISSING（文档码 = 机器码）
    NSMutableArray<TestZipEntry *> *noManifestEntries = [NSMutableArray array];
    [noManifestEntries addObject:ZipEntry(@"ui/a.json", declaredBytes)];
    NSURL *noManifestURL = WritePackage(BuildZip(noManifestEntries), @"no-manifest.air2plugin");

    error = nil;
    ok([installer installPackageAtURL:noManifestURL source:LocalSource() error:&error] == nil,
       @"没有 manifest.json 的包被拒");
    expectReject(@"缺 manifest 给 E_MANIFEST_MISSING", error, @"E_MANIFEST_MISSING");
}

#pragma mark - 用例：安装会改启动链的插件（10 次免责确认闸门）

/// 判据集合 + 闸门三态（没闸门 / 取消 / 通过）+ 「不改启动链的插件根本不进闸门」。
/// ★闸门只给 YES/NO，10 次弹窗是 UI 的事★：这里钉的是「安装器不许在没确认时落盘」。
static void testLaunchChainConfirmGate(void) {
    NSString *plugins = TempDirectory();
    A2PluginRegistry *registry = nil;
    A2PluginInstaller *installer = MakeInstaller(plugins, &registry);
    installer.allowsJSPlugins = YES;      // 只有 JS 插件能申请启动类权限（json 型会被 E_JSON_PERM 拒）
    NSString *stagingDirectory = [plugins stringByAppendingPathComponent:@".staging"];

    NSDictionary<NSString *, NSData *> *files = @{@"entry.js": UTF8(@"export default {};")};
    NSMutableDictionary *manifest = PluginManifest(@"top.example.launch", @"1.0.0");
    manifest[@"type"] = @"js";
    manifest[@"entry"] = @"entry.js";
    // 故意打乱顺序 + 混一项不影响启动链的：验证「命中集合与顺序由判据集合决定」
    manifest[@"permissions"] = @[@"launch.gameArgs", @"launch.args", @"ui.contribute"];
    DeclareFiles(manifest, files);
    NSURL *url = WritePackage(Package(manifest, files), @"launch.air2plugin");

    // ① 判据集合本身（6 项；改名 / 漏改会被这行钉住）
    NSSet<NSString *> *ids = A2PluginLaunchChainPermissionIds();
    eqInt((NSInteger)ids.count, 6, @"启动链判据集合 = 6 项");
    ok([ids containsObject:@"native.code"], @"native.code 在判据集合里（目录未登记也要命中）");
    ok(A2PluginLaunchChainPermissionNames(@[@"launch.args", @"native.code"]).length > 0,
       @"人话名单非空（目录外的 id 回退为 id 本身）");

    // ② 没有闸门 ⇒ 拒装（少传一个 block 不等于「已同意」）
    NSError *error = nil;
    ok([installer installPackageAtURL:url source:LocalSource() error:&error] == nil,
       @"会改启动链的插件：没有确认闸门时被拒装");
    expectReject(@"没有闸门给 E_LAUNCH_CHAIN_UNCONFIRMED", error, @"E_LAUNCH_CHAIN_UNCONFIRMED");
    ok([registry entryForPluginId:@"top.example.launch"] == nil, @"被拒的安装没有写 registry");
    ok(!FileExists([plugins stringByAppendingPathComponent:@"top.example.launch"]),
       @"被拒的安装没有留下插件目录");
    ok(([[NSFileManager defaultManager] contentsOfDirectoryAtPath:stagingDirectory
                                                           error:NULL] ?: @[]).count == 0,
       @"被拒的安装把暂存目录清空了");

    // ③ 闸门返回「取消」⇒ 安装终止、磁盘干净
    __block NSInteger gateCalls = 0;
    __block NSArray<NSString *> *gatePermissions = nil;
    error = nil;
    A2PluginInstallResult *cancelled = [installer
        installPackageAtURL:url
                     source:LocalSource()
            launchChainGate:^BOOL(A2PluginManifest *gateManifest,
                                  NSArray<NSString *> *permissions) {
        gateCalls++;
        gatePermissions = permissions;
        ok(gateManifest == nil || [gateManifest.pluginId isEqualToString:@"top.example.launch"],
           @"闸门拿到的是本次安装的 manifest");
        return NO;
    }
                      error:&error];
    ok(cancelled == nil, @"★取消 ⇒ 安装终止（不换目录、不写 registry）★");
    expectReject(@"取消给 E_USER_CANCELLED", error, @"E_USER_CANCELLED");
    eqInt(gateCalls, 1, @"闸门只调一次");
    eqStr([gatePermissions componentsJoinedByString:@","], @"launch.args,launch.gameArgs",
          @"★命中集合 = 判据集合顺序（不跟 manifest 的书写顺序），ui.contribute 不算★");
    ok([registry entryForPluginId:@"top.example.launch"] == nil, @"取消后 registry 里没有这个插件");
    ok(!FileExists([plugins stringByAppendingPathComponent:@"top.example.launch"]),
       @"取消后没有留下插件目录");
    ok(([[NSFileManager defaultManager] contentsOfDirectoryAtPath:stagingDirectory
                                                           error:NULL] ?: @[]).count == 0,
       @"取消后暂存目录已清空");

    // ④ 闸门通过 ⇒ 正常落盘
    gateCalls = 0;
    error = nil;
    A2PluginInstallResult *installed = [installer
        installPackageAtURL:url
                     source:LocalSource()
            launchChainGate:^BOOL(A2PluginManifest *gateManifest,
                                  NSArray<NSString *> *permissions) {
        gateCalls++;
        return YES;
    }
                      error:&error];
    ok(installed != nil, [NSString stringWithFormat:@"确认通过后安装成功（错误：%@）",
                          error.localizedDescription ?: @"无"]);
    eqInt(gateCalls, 1, @"确认通过时闸门也只调一次");
    ok([registry entryForPluginId:@"top.example.launch"] != nil, @"确认通过后写进了 registry");

    // ⑤ 不改启动链的插件：闸门根本不该被调用
    NSDictionary<NSString *, NSData *> *plainFiles = @{@"ui/a.json": UTF8(@"{\"a\":1}")};
    NSMutableDictionary *plainManifest = PluginManifest(@"top.example.plain", @"1.0.0");
    DeclareFiles(plainManifest, plainFiles);
    NSURL *plainURL = WritePackage(Package(plainManifest, plainFiles), @"plain.air2plugin");

    __block NSInteger plainGateCalls = 0;
    error = nil;
    A2PluginInstallResult *plain = [installer
        installPackageAtURL:plainURL
                     source:LocalSource()
            launchChainGate:^BOOL(A2PluginManifest *gateManifest,
                                  NSArray<NSString *> *permissions) {
        plainGateCalls++;
        return NO;      // 即使返回 NO，这个插件也不该进闸门
    }
                      error:&error];
    ok(plain != nil, @"不申请启动类权限的插件照常安装");
    eqInt(plainGateCalls, 0, @"★不改启动链的插件不进闸门（不打扰用户）★");
}

#pragma mark - 用例：来源校验

static void testSourceValidation(void) {
    NSError *error = nil;
    ok([A2PluginInstallSource sourceWithKind:@"airdrop" detail:nil error:&error] == nil,
       @"未知来源种类被拒");
    expectReject(@"未知来源给 E_FIELD", error, @"E_FIELD");

    A2PluginInstallSource *source =
        [A2PluginInstallSource sourceWithKind:@"url" detail:@"example.com" error:NULL];
    eqStr(source.kind, @"url", @"合法来源种类保留原值");
    eqStr(source.detail, @"example.com", @"来源细节保留");
    ok(source.installedAt.length > 0, @"来源带上了安装时间");
}

#pragma mark - 用例：内置 HTML 页面（Step 8）

static void testHTMLPagePackage(void) {
    NSString *pluginsDirectory = TempDirectory();
    A2PluginRegistry *registry = nil;
    A2PluginInstaller *installer = MakeInstaller(pluginsDirectory, &registry);

    NSDictionary<NSString *, NSData *> *files =
        @{@"html/index.html": UTF8(@"<html><body>帮助</body></html>")};
    NSMutableDictionary *manifest = PluginManifest(@"top.example.htmlpage", @"1.0.0");
    manifest[@"type"] = @"html";
    manifest[@"entry"] = @"html/index.html";
    manifest[@"permissions"] = @[@"network.http"];
    DeclareFiles(manifest, files);
    NSURL *url = WritePackage(Package(manifest, files), @"htmlpage.air2plugin");

    NSError *error = nil;
    A2PluginInstallResult *installed = [installer installPackageAtURL:url
                                                               source:LocalSource()
                                                                error:&error];
    ok(installed != nil, [NSString stringWithFormat:@"type=html 的包能安装（错误：%@）",
                          error.localizedDescription ?: @"无"]);
    A2PluginRegistryEntry *entry = [registry entryForPluginId:@"top.example.htmlpage"];
    ok(entry.networkAllowed == NO, @"新装 HTML 插件默认禁止联网");
    ok([installer installedDirectoryForPluginId:@"top.example.htmlpage" error:NULL] != nil,
       @"安装器能给出页面宿主需要的插件根目录");

    // 用户打开联网后再升级到「不再申请 network.http」的版本：旧同意必须自动回落到关。
    A2PluginRegistryEntry *updated =
        [A2PluginRegistryEntry entryWithDictionary:[entry dictionaryRepresentation] error:NULL];
    updated.networkAllowed = YES;
    ok([registry upsertEntry:updated error:NULL], @"把联网开关写成开启（模拟用户同意）");

    NSMutableDictionary *next = PluginManifest(@"top.example.htmlpage", @"2.0.0");
    next[@"type"] = @"html";
    next[@"entry"] = @"html/index.html";
    DeclareFiles(next, files);
    NSURL *nextURL = WritePackage(Package(next, files), @"htmlpage2.air2plugin");
    error = nil;
    ok([installer installPackageAtURL:nextURL source:LocalSource() error:&error] != nil,
       @"HTML 插件可以升级");
    A2PluginRegistryEntry *upgraded = [registry entryForPluginId:@"top.example.htmlpage"];
    ok(upgraded.networkAllowed == NO,
       @"新版本不再申请联网权限时，旧的联网同意自动回落为关");

    // entry 声明了但包里没有：完整性校验必须拒装（不是等到打开页面才 404）。
    NSMutableDictionary *ghost = PluginManifest(@"top.example.htmlghost", @"1.0.0");
    ghost[@"type"] = @"html";
    ghost[@"entry"] = @"html/ghost.html";
    ghost[@"files"] = @[];
    NSURL *ghostURL = WritePackage(Package(ghost, @{}), @"htmlghost.air2plugin");
    error = nil;
    A2PluginInstallResult *ghostResult = [installer installPackageAtURL:ghostURL
                                                                 source:LocalSource()
                                                                  error:&error];
    ok(ghostResult == nil, @"入口页面不在包里的 html 插件被拒装");
    expectReject(@"html 入口缺失给 E_FILE_SET_MISMATCH", error, @"E_FILE_SET_MISMATCH");
}

#pragma mark - 用例：v3 静态页面（P3b 最小版）

static void testV3StaticPagePackage(void) {
    printf("\n--- v3 包：P3b 主机接受静态页面 / P3a 拒收 ---\n");
    NSString *directory = TempDirectory();
    A2PluginRegistry *registry = nil;
    A2PluginInstaller *installer = MakeInstaller(directory, &registry);

    NSMutableDictionary *manifest = PluginManifest(@"top.example.v3page", @"1.0.0");
    manifest[@"formatVersion"] = @3;
    manifest[@"permissions"] = @[ @"ui.contribute" ];
    manifest[@"ui"] = @{
        @"pages": @[
            @{
                @"id": @"about",
                @"slot": @"home.page",
                @"title": @{ @"text": @"关于" },
                @"mode": @"static",
                @"root": @{
                    @"component": @"column",
                    @"children": @[
                        @{ @"component": @"text.heading", @"label": @{ @"text": @"标题" } },
                        @{ @"component": @"divider" },
                    ],
                },
            },
        ],
    };
    NSURL *url = WritePackage(Package(manifest, @{}), @"v3page.air2plugin");

    // 默认仍是 P3a 里程碑：v3 包必须拒装。
    NSError *error = nil;
    A2PluginInstallResult *result = [installer installPackageAtURL:url
                                                            source:LocalSource()
                                                             error:&error];
    ok(result == nil, @"未打开 allowsV3Pages 时 v3 包被拒");
    expectReject(@"v3 包在 P3a 拒装", error, @"E_FORMAT_VERSION");

    installer.allowsV3Pages = YES;
    error = nil;
    result = [installer installPackageAtURL:url source:LocalSource() error:&error];
    ok(result != nil, [NSString stringWithFormat:@"P3b 打开后 v3 静态页面可安装（%@）",
                       error.localizedDescription ?: @"无错误"]);
    NSArray<A2PluginPageDescriptor *> *pages =
        [installer.contributionRegistry pagesForPlugin:@"top.example.v3page"];
    eqInt((NSInteger)pages.count, 1, @"安装器接入了 1 个 v3 页面");
    eqStr(pages.firstObject.pageId, @"about", @"安装器保留页面 id");
}

#pragma mark - 用例：更新源（P3b 最小可用）

static NSURL *UpdateSourceURL(void) {
    return [NSURL URLWithString:@"https://updates.example.com/plugins/updates.json"];
}

static NSData *UpdateCatalogData(NSArray<NSDictionary *> *plugins) {
    return [NSJSONSerialization dataWithJSONObject:@{
        @"schemaVersion": @1,
        @"plugins": plugins ?: @[],
    } options:NSJSONWritingSortedKeys error:NULL];
}

static NSDictionary *UpdateCatalogItem(NSString *pluginId,
                                        NSString *version,
                                        NSData *package,
                                        NSString *hashOverride,
                                        NSNumber *sizeOverride) {
    return @{
        @"id": pluginId,
        @"version": version,
        @"downloadURL": [NSString stringWithFormat:@"https://updates.example.com/plugins/%@-%@.air2plugin",
                         pluginId, version],
        @"sha256": hashOverride ?: SHA256Hex(package),
        @"size": sizeOverride ?: @(package.length),
        @"notes": @"测试更新",
    };
}

static A2PluginInstaller *UpdateInstaller(NSString *pluginsDirectory,
                                          A2PluginRegistry **outRegistry) {
    return MakeInstaller(pluginsDirectory, outRegistry);
}

static void testUpdateCatalogValidation(void) {
    printf("\n--- 更新清单：HTTPS / 同 host / 哈希 / 大小 / 重复 id ---\n");
    NSData *package = UTF8(@"not-a-real-package");
    NSDictionary *validItem = UpdateCatalogItem(@"top.example.update", @"1.1.0", package, nil, nil);
    NSError *error = nil;
    A2PluginUpdateCatalog *catalog =
        [A2PluginUpdateCatalog catalogWithData:UpdateCatalogData(@[validItem])
                                     sourceURL:UpdateSourceURL()
                                         error:&error];
    ok(catalog != nil, @"合法更新清单可以解析");
    eqInt((NSInteger)catalog.items.count, 1, @"清单条目数正确");
    ok([catalog.items.firstObject.pluginId isEqualToString:@"top.example.update"],
       @"条目 id 保留");

    error = nil;
    NSURL *httpSource = [NSURL URLWithString:@"http://updates.example.com/plugins/updates.json"];
    catalog = [A2PluginUpdateCatalog catalogWithData:UpdateCatalogData(@[validItem])
                                           sourceURL:httpSource
                                               error:&error];
    ok(catalog == nil, @"HTTP 更新源被拒");

    NSMutableDictionary *badHost = [validItem mutableCopy];
    badHost[@"downloadURL"] = @"https://evil.example.net/p.air2plugin";
    error = nil;
    catalog = [A2PluginUpdateCatalog catalogWithData:UpdateCatalogData(@[badHost])
                                           sourceURL:UpdateSourceURL()
                                               error:&error];
    ok(catalog == nil, @"下载 URL 跨 host 被拒");

    NSMutableDictionary *badHash = [validItem mutableCopy];
    badHash[@"sha256"] = @"deadbeef";
    error = nil;
    catalog = [A2PluginUpdateCatalog catalogWithData:UpdateCatalogData(@[badHash])
                                           sourceURL:UpdateSourceURL()
                                               error:&error];
    ok(catalog == nil, @"短 SHA-256 被拒");

    NSMutableDictionary *badSize = [validItem mutableCopy];
    badSize[@"size"] = @0;
    error = nil;
    catalog = [A2PluginUpdateCatalog catalogWithData:UpdateCatalogData(@[badSize])
                                           sourceURL:UpdateSourceURL()
                                               error:&error];
    ok(catalog == nil, @"size = 0 被拒");

    error = nil;
    catalog = [A2PluginUpdateCatalog catalogWithData:UpdateCatalogData(@[validItem, validItem])
                                           sourceURL:UpdateSourceURL()
                                               error:&error];
    ok(catalog == nil, @"重复 id 整份拒收");

    error = nil;
    NSURL *source = [A2PluginUpdateService validatedSourceURLFromString:
                     @"https://updates.example.com/plugins/updates.json" error:&error];
    ok(source != nil, @"带路径的 HTTPS 更新源通过");
    error = nil;
    ok([A2PluginUpdateService validatedSourceURLFromString:@"http://x/y.json" error:&error] == nil,
       @"HTTP 更新源输入被拒");
    error = nil;
    ok([A2PluginUpdateService validatedSourceURLFromString:@"https://updates.example.com"
                                                     error:&error] == nil,
       @"没有路径的 HTTPS 更新源被拒");
}

static void testUpdateNetworkDefaultOff(void) {
    printf("\n--- 更新源：默认无网络 / 版本比较 ---\n");
    NSString *directory = TempDirectory();
    A2PluginRegistry *registry = nil;
    A2PluginInstaller *installer = UpdateInstaller(directory, &registry);
    NSMutableDictionary *installedManifest =
        PluginManifest(@"top.example.update", @"1.0.0");
    NSURL *installedURL = WritePackage(Package(installedManifest, @{}), @"update-v1.air2plugin");
    NSError *error = nil;
    ok([installer installPackageAtURL:installedURL source:LocalSource() error:&error] != nil,
       @"先安装 1.0.0");

    A2PluginUpdateService *service =
        [[A2PluginUpdateService alloc] initWithRegistry:registry installer:installer];
    __block NSUInteger fetchCount = 0;
    service.fetcher = ^NSData *(NSURL *url, NSUInteger maxBytes, NSError **fetchError) {
        fetchCount++;
        return UpdateCatalogData(@[]);
    };
    service.sourceURL = UpdateSourceURL();
    error = nil;
    ok([service checkForUpdatesWithError:&error] == nil, @"默认关闭时不能检查更新");
    eqInt((NSInteger)service.networkEnabled, 0, @"默认 networkEnabled = NO");
    eqInt((NSInteger)fetchCount, 0, @"默认关闭时一次网络请求都不发");

    service.networkEnabled = YES;
    NSData *package = UTF8(@"fake-v1.1");
    NSDictionary *item = UpdateCatalogItem(@"top.example.update", @"1.1.0", package, nil, nil);
    service.fetcher = ^NSData *(NSURL *url, NSUInteger maxBytes, NSError **fetchError) {
        fetchCount++;
        return UpdateCatalogData(@[item]);
    };
    error = nil;
    NSArray<A2PluginUpdateItem *> *updates = [service checkForUpdatesWithError:&error];
    ok(updates.count == 1, @"已装 1.0.0 + 清单 1.1.0 ⇒ 一条更新");
    error = nil;
    service.fetcher = ^NSData *(NSURL *url, NSUInteger maxBytes, NSError **fetchError) {
        return UpdateCatalogData(@[
            UpdateCatalogItem(@"top.example.update", @"1.0.0", package, nil, nil)
        ]);
    };
    updates = [service checkForUpdatesWithError:&error];
    eqInt((NSInteger)updates.count, 0, @"同版本不产生更新");
}

static void testUpdateInstallAndFailureKeepsOld(void) {
    printf("\n--- 更新安装：哈希 / 大小 / 失败保留旧版本 / 幂等 ---\n");
    NSString *directory = TempDirectory();
    A2PluginRegistry *registry = nil;
    A2PluginInstaller *installer = UpdateInstaller(directory, &registry);
    NSMutableDictionary *installedManifest =
        PluginManifest(@"top.example.update", @"1.0.0");
    NSURL *installedURL = WritePackage(Package(installedManifest, @{}), @"update-v1.air2plugin");
    NSError *error = nil;
    ok([installer installPackageAtURL:installedURL source:LocalSource() error:&error] != nil,
       @"更新前装好 1.0.0");

    NSMutableDictionary *nextManifest = PluginManifest(@"top.example.update", @"1.1.0");
    NSData *nextPackage = Package(nextManifest, @{});
    NSDictionary *validItem = UpdateCatalogItem(@"top.example.update", @"1.1.0",
                                                 nextPackage, nil, nil);
    A2PluginUpdateService *service =
        [[A2PluginUpdateService alloc] initWithRegistry:registry installer:installer];
    service.networkEnabled = YES;
    service.sourceURL = UpdateSourceURL();
    service.fetcher = ^NSData *(NSURL *url, NSUInteger maxBytes, NSError **fetchError) {
        if ([url.path hasSuffix:@"updates.json"]) {
            return UpdateCatalogData(@[validItem]);
        }
        return nextPackage;
    };

    error = nil;
    NSArray<A2PluginUpdateItem *> *updates = [service checkForUpdatesWithError:&error];
    ok(updates.count == 1, @"检查到 1.1.0 更新");
    A2PluginUpdateItem *item = updates.firstObject;
    error = nil;
    A2PluginInstallResult *result = [service installUpdate:item launchChainGate:nil error:&error];
    ok(result != nil, @"合法更新安装成功");
    eqStr([registry entryForPluginId:@"top.example.update"].version, @"1.1.0",
          @"注册表升到 1.1.0");

    error = nil;
    result = [service installUpdate:item launchChainGate:nil error:&error];
    ok(result == nil, @"重复安装同一更新返回 nil");
    eqStr(ErrorCode(error), @"E_NO_UPDATE", @"重复更新报 E_NO_UPDATE");
    eqStr([registry entryForPluginId:@"top.example.update"].version, @"1.1.0",
          @"重复更新不改变已装版本");

    // 清单声称 1.2.0、包里 manifest 还是 1.1.0：必须在安装器之前被拒。
    NSDictionary *mismatchItemRaw = UpdateCatalogItem(@"top.example.update", @"1.2.0",
                                                      nextPackage, nil, nil);
    A2PluginUpdateCatalog *mismatchCatalog =
        [A2PluginUpdateCatalog catalogWithData:UpdateCatalogData(@[mismatchItemRaw])
                                     sourceURL:UpdateSourceURL()
                                         error:NULL];
    service.fetcher = ^NSData *(NSURL *url, NSUInteger maxBytes, NSError **fetchError) {
        return nextPackage;
    };
    error = nil;
    result = [service installUpdate:mismatchCatalog.items.firstObject
                    launchChainGate:nil
                              error:&error];
    ok(result == nil, @"清单版本与包内 manifest 不一致时安装被拒");
    eqStr(ErrorCode(error), @"E_UPDATE_MANIFEST", @"清单 / 包版本不一致错误码");
    eqStr([registry entryForPluginId:@"top.example.update"].version, @"1.1.0",
          @"清单版本不一致不破坏已装版本");

    // 哈希不匹配：必须在安装器之前被拒，磁盘上仍是 1.1.0。
    NSMutableDictionary *next2Manifest = PluginManifest(@"top.example.update", @"1.2.0");
    NSData *next2Package = Package(next2Manifest, @{});
    NSDictionary *badHashItem = UpdateCatalogItem(@"top.example.update", @"1.2.0",
                                                  next2Package, @"0000000000000000000000000000000000000000000000000000000000000000", nil);
    // 用公开清单入口构造，避免测试自己拼一个和生产不同的对象。
    A2PluginUpdateCatalog *badCatalog =
        [A2PluginUpdateCatalog catalogWithData:UpdateCatalogData(@[badHashItem])
                                     sourceURL:UpdateSourceURL()
                                         error:NULL];
    A2PluginUpdateItem *badHash = badCatalog.items.firstObject;
    service.fetcher = ^NSData *(NSURL *url, NSUInteger maxBytes, NSError **fetchError) {
        return next2Package;
    };
    error = nil;
    result = [service installUpdate:badHash launchChainGate:nil error:&error];
    ok(result == nil, @"哈希不匹配时安装被拒");
    eqStr(ErrorCode(error), @"E_UPDATE_HASH", @"哈希不匹配错误码");
    eqStr([registry entryForPluginId:@"top.example.update"].version, @"1.1.0",
          @"哈希失败不破坏已装版本");

    NSMutableDictionary *next3Manifest = PluginManifest(@"top.example.update", @"1.3.0");
    NSData *next3Package = Package(next3Manifest, @{});
    NSDictionary *badSizeRaw = UpdateCatalogItem(@"top.example.update", @"1.3.0",
                                                 next3Package, nil,
                                                 @(next3Package.length + 1));
    A2PluginUpdateCatalog *sizeCatalog =
        [A2PluginUpdateCatalog catalogWithData:UpdateCatalogData(@[badSizeRaw])
                                     sourceURL:UpdateSourceURL()
                                         error:NULL];
    service.fetcher = ^NSData *(NSURL *url, NSUInteger maxBytes, NSError **fetchError) {
        return next3Package;
    };
    error = nil;
    result = [service installUpdate:sizeCatalog.items.firstObject
                    launchChainGate:nil
                              error:&error];
    ok(result == nil, @"大小不匹配时安装被拒");
    eqStr(ErrorCode(error), @"E_UPDATE_SIZE", @"大小不匹配错误码");
    eqStr([registry entryForPluginId:@"top.example.update"].version, @"1.1.0",
          @"大小失败不破坏已装版本");

    // 下载失败：fetcher 返回 nil，旧版本仍在。
    NSMutableDictionary *next4Manifest = PluginManifest(@"top.example.update", @"1.4.0");
    NSData *next4Package = Package(next4Manifest, @{});
    NSDictionary *fetchItemRaw = UpdateCatalogItem(@"top.example.update", @"1.4.0",
                                                   next4Package, nil, nil);
    A2PluginUpdateCatalog *fetchCatalog =
        [A2PluginUpdateCatalog catalogWithData:UpdateCatalogData(@[fetchItemRaw])
                                     sourceURL:UpdateSourceURL()
                                         error:NULL];
    service.fetcher = ^NSData *(NSURL *url, NSUInteger maxBytes, NSError **fetchError) {
        if (fetchError) {
            *fetchError = [NSError errorWithDomain:@"test"
                                              code:1
                                          userInfo:@{NSLocalizedDescriptionKey: @"network down"}];
        }
        return nil;
    };
    error = nil;
    result = [service installUpdate:fetchCatalog.items.firstObject
                    launchChainGate:nil
                              error:&error];
    ok(result == nil, @"下载失败时安装被拒");
    eqStr(ErrorCode(error), @"E_UPDATE_FETCH", @"下载失败错误码");
    eqStr([registry entryForPluginId:@"top.example.update"].version, @"1.1.0",
          @"下载失败不破坏已装版本");
    NSError *manifestError = nil;
    A2PluginManifest *stillInstalled =
        [installer installedManifestForPluginId:@"top.example.update" error:&manifestError];
    eqStr(stillInstalled.version, @"1.1.0", @"安装器读回的仍是旧版本");

    // 更新联网关闭时，install 也必须失败。
    service.networkEnabled = NO;
    error = nil;
    result = [service installUpdate:item launchChainGate:nil error:&error];
    ok(result == nil, @"联网关闭时安装更新被拒");
    eqStr(ErrorCode(error), @"E_NETWORK_DISABLED", @"联网关闭错误码");
}

#pragma mark - main

static void testPermissionMilestoneCurrent(void) {
    printf("\n--- P4 权限里程碑唯一真相源 ---\n");
    A2PluginMilestone host = A2PluginHostMilestoneCurrent();
    ok(host >= A2PluginMilestoneP4, @"当前宿主里程碑 ≥ P4");
    eqInt((NSInteger)host, (NSInteger)A2PluginMilestoneP4, @"当前宿主里程碑 = P4");

    NSArray<NSString *> *p4 = @[
        @"network.http", @"download.source", @"download.fetch",
        @"files.game.read", @"files.export", @"version.filter", @"instance.guard",
    ];
    for (NSString *permissionId in p4) {
        A2PluginPermissionInfo *info = A2PluginPermissionInfoForId(permissionId);
        ok(info != nil, [NSString stringWithFormat:@"P4 权限存在：%@", permissionId]);
        ok(info != nil && info.milestone <= host,
           [NSString stringWithFormat:@"P4 权限可授权：%@", permissionId]);
    }
    NSArray<NSString *> *p5 = @[ @"ui.web", @"native.module" ];
    for (NSString *permissionId in p5) {
        A2PluginPermissionInfo *info = A2PluginPermissionInfoForId(permissionId);
        ok(info != nil, [NSString stringWithFormat:@"P5 权限存在：%@", permissionId]);
        ok(info != nil && info.milestone > host,
           [NSString stringWithFormat:@"P5 权限仍不可用：%@", permissionId]);
    }
}

/// 回归：version.filter 不能是「一次性置灰」。A2PluginContributionHost.versionFilters
/// 最终调用 installer.activeVersionFilters；这里直接覆盖 enabled / 权限 / 通知三条线。
static void testActiveVersionFiltersFollowPluginState(void) {
    printf("\n--- version.filter 活性跟随 enabled / 权限 / 通知 ---\n");
    NSString *plugins = TempDirectory();
    A2PluginRegistry *registry = nil;
    A2PluginInstaller *installer = MakeInstaller(plugins, &registry);
    installer.contributionRegistry = [A2PluginContributionRegistry new];

    NSMutableDictionary *manifest = PluginManifest(@"top.example.filter", @"1.0.0");
    manifest[@"permissions"] = @[ @"version.filter" ];
    manifest[@"contributes"] = @{ @"versionFilter": @{
        @"hidePatterns": @[ @"1.16.5" ],
        @"grayPatterns": @[ @"26.3" ],
    } };
    DeclareFiles(manifest, @{});
    NSURL *url = WritePackage(Package(manifest, @{}), @"filter.air2plugin");

    NSError *error = nil;
    A2PluginInstallResult *installed =
        [installer installPackageAtURL:url source:LocalSource() error:&error];
    ok(installed != nil, [NSString stringWithFormat:@"version.filter 插件安装成功（%@）",
                          error.localizedDescription ?: @"无"]);
    if (!installed) return;
    eqInt((NSInteger)installer.activeVersionFilters.count, 1,
          @"启用 + 有 version.filter 权限 ⇒ filter 生效");

    __block NSUInteger changes = 0;
    id observer = [NSNotificationCenter.defaultCenter
        addObserverForName:A2PluginContributionsDidChangeNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    (void)note;
                    changes++;
                }];

    changes = 0;
    ok([installer applyEnabled:NO forPluginId:@"top.example.filter" error:&error],
       @"停用返回成功");
    eqInt((NSInteger)installer.activeVersionFilters.count, 0,
          @"停用后 filter 立即为空（不等重启）");
    eqInt((NSInteger)changes, 1, @"停用发一次贡献点变化通知");

    changes = 0;
    ok([installer applyEnabled:YES forPluginId:@"top.example.filter" error:&error],
       @"重新启用返回成功");
    eqInt((NSInteger)installer.activeVersionFilters.count, 1,
          @"重新启用后 filter 立即回来");
    eqInt((NSInteger)changes, 1, @"启用发一次贡献点变化通知");

    A2PluginManifest *installedManifest =
        [installer installedManifestForPluginId:@"top.example.filter" error:&error];
    ok(installedManifest != nil, @"读得到已装 manifest");
    A2PluginPermissionStore *store = [[A2PluginPermissionStore alloc] initWithRegistry:registry];

    changes = 0;
    ok([store revokePermission:@"version.filter" forPlugin:installedManifest error:&error],
       @"撤销 version.filter 成功");
    eqInt((NSInteger)installer.activeVersionFilters.count, 0,
          @"撤权后 filter 立即为空（set 还在也不返回）");
    eqInt((NSInteger)changes, 1, @"撤权发一次贡献点变化通知");

    changes = 0;
    ok([store grantPermission:@"version.filter" forPlugin:installedManifest error:&error],
       @"恢复 version.filter 成功");
    eqInt((NSInteger)installer.activeVersionFilters.count, 1,
          @"恢复权限后 filter 立即回来");
    eqInt((NSInteger)changes, 1, @"授权发一次贡献点变化通知");

    changes = 0;
    ok([installer uninstallPluginId:@"top.example.filter" error:&error],
       @"卸载返回成功");
    eqInt((NSInteger)installer.activeVersionFilters.count, 0, @"卸载后 filter 为空");
    eqInt((NSInteger)changes, 1, @"卸载发一次贡献点变化通知");

    [NSNotificationCenter.defaultCenter removeObserver:observer];
}

int main(void) {
    @autoreleasepool {
        testInstallSuccess();
        testVersionRules();
        testUninstall();
        testRollback();
        testZipSafety();
        testIntegrityAndHostGate();
        testIntegrityTwoWayStrictness();
        testLaunchChainConfirmGate();
        testSourceValidation();
        testPermissionMilestoneCurrent();
        testActiveVersionFiltersFollowPluginState();
        testHTMLPagePackage();
        testV3StaticPagePackage();
        testUpdateCatalogValidation();
        testUpdateNetworkDefaultOff();
        testUpdateInstallAndFailureKeepsOld();

        printf("\n---- %d passed, %d failed ----\n", gPass, gFail);
    }
    return gFail == 0 ? 0 : 1;
}
