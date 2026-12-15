//
//  A2GameInstaller.m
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

#import "A2GameInstaller.h"
#import "A2Logger.h"
#import "A2VersionIsolation.h"
#import "A2ModLoaderInstaller.h"
#import "A2APIModDownloader.h"
#import "A2LegacyProfile.h"      // Core/Version —— 判定「要不要跳过 LWJGL 原生 jar」
#import "A2Log.h"
#import "A2MirrorResolver.h"

/// 官方版本清单地址（Mojang piston-meta）
static NSString *const kVersionManifestURL = @"https://piston-meta.mojang.com/mc/game/version_manifest_v2.json";
/// 依赖库与资源的下载根
static NSString *const kResourcesBaseURL = @"https://resources.download.minecraft.net";

/// 兼容旧的单 URL 与新的镜像候选数组：统一成 NSArray<NSString *>。
static NSArray<NSString *> *A2GameInstallerURLList(id value) {
    if ([value isKindOfClass:NSArray.class]) return (NSArray<NSString *> *)value;
    if ([value isKindOfClass:NSString.class] && [value length] > 0) return @[value];
    return @[];
}
/// 依赖库根
static NSString *const kLibrariesBaseURL = @"https://libraries.minecraft.net";

static NSString *const kUserAgent = @"Air-Devs/Air2/0.1.0 (github.com/Air-Devs/Air2)";

/// ★整批熔断阈值★ 连续这么多个文件失败、且整批一个都没成功 ⇒ 判定为「源/网络整体不可用」，
///   中止整批并把可读错误往上抛。继续把剩下几百个文件挨个打一遍只会拖时间、还会让限流更糟。
static const NSUInteger kBatchBreakAfterConsecutiveFailures = 5;

/// 版本 JSON / asset index 来自网络：里面的相对路径不能把文件写出 libraries/ 或 assets/。
static BOOL A2GameInstallerRelativePathIsSafe(NSString *rel, NSString *root) {
    if (![rel isKindOfClass:NSString.class] || rel.length == 0) return NO;
    if ([rel hasPrefix:@"/"] || [rel hasPrefix:@"\\"] || [rel containsString:@"\\"]) return NO;
    for (NSString *segment in [rel componentsSeparatedByString:@"/"]) {
        if (segment.length == 0) return NO;
        if ([segment isEqualToString:@"."] || [segment isEqualToString:@".."]) return NO;
    }
    NSString *standardRoot = root.stringByStandardizingPath;
    NSString *prefix = [standardRoot hasSuffix:@"/"] ? standardRoot
                                                     : [standardRoot stringByAppendingString:@"/"];
    NSString *target = [root stringByAppendingPathComponent:rel].stringByStandardizingPath;
    return [target hasPrefix:prefix];
}

/// 资源对象的 hash 必须是纯 SHA1（40 位小写 hex）：它同时用于本地路径与下载 URL。
static BOOL A2GameInstallerIsSHA1Hex(NSString *hash) {
    if (hash.length != 40) return NO;
    NSCharacterSet *hex = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"];
    return [hash rangeOfCharacterFromSet:hex.invertedSet].location == NSNotFound;
}

static void A2Main(dispatch_block_t block) {
    if ([NSThread isMainThread]) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

@interface A2GameInstaller ()
@property (nonatomic, strong, nullable) A2InstallRequest *request;
/// 原版基底的版本名。
///   原版安装 → 与 versionName 相同；
///   带加载器 → = mcVersion，因为加载器必须叠在原版之上，
///   而 A2ModLoaderInstaller 只认 versions/<mcVersion>/ 这一份原版。
@property (nonatomic, copy, nullable) NSString *baseVersionName;
/// 原版基底是否已完整存在，可跳过原版下载直接叠加加载器（复用，不删除）
@property (nonatomic, assign) BOOL reuseVanilla;
@property (nonatomic, assign) BOOL cancelled;
@property (nonatomic, strong, nullable) A2DownloadBatchOperation *batchOperationV2;
@property (nonatomic, strong, nullable) A2DownloadBatchOperation *singleFileOpV2;
@property (nonatomic, strong) NSURLSession *session;
/// ★加载器安装器的强引用★：installLoader 是异步的，它自己持有 NSURLSession；
///   如果这里不持有，installer 会在发起下载后立刻被释放，session 失效 ⇒
///   所有依赖任务被系统静默取消（日志表现：全部「开始下载」、零「完成」、零「失败」）。
@property (nonatomic, strong, nullable) A2ModLoaderInstaller *activeLoaderInstaller;

// ★批量下载总量进度★
@property (nonatomic) BOOL a2InBatch;
@property (nonatomic) int64_t a2BatchBytesDone;
@property (nonatomic) int64_t a2BatchBytesTotal;
// ★PCL 式总大小★ 批开始前先用 HEAD 探出每个文件的大小 ⇒ 进度条一开始就有"共 X MB"，
//   不再等每个文件真正开始下载才知道总量（之前用户看到的就是"总大小」一路往上跳）。
@property (nonatomic) BOOL a2BatchTotalKnown;
@property (nonatomic) NSTimeInterval a2LastReportAt;
@property (nonatomic, copy, nullable) void (^progressBlock)(A2InstallStage, double, NSString *);
@property (nonatomic, copy, nullable) void (^completionBlock)(BOOL, NSError *);

/// 批开始前预统计总大小（index 已有 size 的直接累加，缺的才 HEAD），见实现处注释。
- (void)preflightSizesForItems:(NSArray<NSArray *> *)items
                    completion:(void (^)(void))completion;

/// 单文件下载（可带 index 里现成的 SHA1 / size）。
- (void)download:(NSArray<NSString *> *)urls
              to:(NSString *)dest
      stageLabel:(A2InstallStage)stage
         message:(NSString *)message
      expectedSHA1:(NSString * _Nullable)expectedSHA1
     expectedSize:(int64_t)expectedSize
         thenRun:(void (^)(NSError * _Nullable))then;

- (void)downloadVersionJSON:(NSString *)url
               expectedSHA1:(NSString * _Nullable)expectedSHA1
               expectedSize:(int64_t)expectedSize;
@end

@implementation A2InstallRequest
@end

@implementation A2GameInstaller

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _session = [NSURLSession sessionWithConfiguration:
                NSURLSessionConfiguration.defaultSessionConfiguration];
    return self;
}

- (void)cancel {
    _cancelled = YES;
    [self.batchOperationV2 cancel];
    self.batchOperationV2 = nil;
    [self.singleFileOpV2 cancel];
    self.singleFileOpV2 = nil;
    [A2Log log:@"installer: 取消安装 %@", self.request.versionName ?: @"(未知)"];
    // cancelOperation: 的参数标了 nonnull，传 nil 会警告。
    // 这里改调 cancelAll —— 语义也更对：取消安装就该停掉所有下载。
    [[A2DownloadEngine sharedClient] cancelAll];
    // ★加载器侧还有一件「停不下来的东西」★：Forge 系跑官方 installer 的那个
    //   helper appex 进程（A2JITHelperBridge）。它不在 A2DownloadEngine 的管辖里，
    //   必须单独结束（结束它 = installer 的 JVM 一起销毁）。
    [self.activeLoaderInstaller cancel];
    [_session invalidateAndCancel];
}

#pragma mark - 主流程

- (void)install:(A2InstallRequest *)request
       progress:(void (^)(A2InstallStage, double, NSString *))progress
     completion:(void (^)(BOOL, NSError *))completion {

    self.request = request;
    self.progressBlock = progress;
    self.completionBlock = completion;
    self.cancelled = NO;

    if (!request.mcVersion.length || !request.gameHome.length) {
        [self failWithMessage:@"参数不完整"];
        return;
    }
    if (!request.versionName.length) {
        request.versionName = request.loaderType
            ? [NSString stringWithFormat:@"%@-%@", request.mcVersion,
               [A2ModLoaderAPI identifierForType:(A2ModLoaderType)request.loaderType.integerValue]]
            : request.mcVersion;
    }

    // 带加载器时，原版要落到 versions/<mcVersion>/（加载器叠在它之上）；
    // 纯原版时基底就是 versionName 自己。
    self.baseVersionName = request.loaderType ? request.mcVersion : request.versionName;
    self.reuseVanilla = request.loaderType ? [self vanillaInstalled:request.mcVersion] : NO;

    [A2Log log:@"installer: 开始安装 mc=%@ 版本名=%@ 加载器=%@ 基底=%@ 目录=%@",
          request.mcVersion, request.versionName,
          request.loaderType ?: @"原版", self.baseVersionName, request.gameHome];

    if (self.reuseVanilla) {
        [A2Log log:@"installer: 原版 %@ 已存在，跳过原版下载直接叠加加载器", request.mcVersion];
        [self skipVanillaStagesAndInstallLoader];
        return;
    }

    [self report:A2InstallStageFetchManifest progress:0 message:@"正在获取版本清单…"];
    [self fetchManifest];
}

/// 原版是否已完整存在（版本 json + 客户端 jar 都齐）。
///
/// 加载器要硬链接原版 jar 并读原版 json 合并，缺任何一份都叠不起来，
/// 所以两个都查；只有都齐才算「可复用」。
- (BOOL)vanillaInstalled:(NSString *)mcVersion {
    A2GamePath *path = [A2GamePath pathWithGameHome:self.request.gameHome];
    NSFileManager *fm = NSFileManager.defaultManager;
    return [fm fileExistsAtPath:[path versionJSONPath:mcVersion]]
        && [fm fileExistsAtPath:[path versionJarPath:mcVersion]];
}

/// 原版已就绪：不做任何原版下载，把原版各阶段直接标记为「已复用」，
/// 随即进入加载器安装。
///
/// 这里绝不删除或覆盖已有原版 —— 加载器版 json 会通过 inheritsFrom
/// 引用原版，原版删了加载器版也起不来。
- (void)skipVanillaStagesAndInstallLoader {
    NSString *reuseMessage = [NSString stringWithFormat:@"已有原版 %@，跳过下载", self.request.mcVersion];
    for (A2InstallStage stage = A2InstallStageFetchManifest;
         stage <= A2InstallStageDownloadAssets; stage++) {
        [self report:stage progress:1 message:reuseMessage];
    }
    [self installLoaderIfNeeded];
}

- (void)fetchManifest {
    NSArray<NSString *> *urls = [[A2MirrorResolver shared] candidateURLsForURL:kVersionManifestURL];
    [self fetchManifestFromURLs:urls index:0 lastError:nil];
}

- (void)fetchManifestFromURLs:(NSArray<NSString *> *)urls
                        index:(NSUInteger)index
                    lastError:(NSError *)lastError {
    if (self.cancelled) return;
    if (index >= urls.count) {
        [self failWithError:lastError ?: [NSError errorWithDomain:@"A2GameInstaller"
                                                            code:1
                                                        userInfo:@{NSLocalizedDescriptionKey:
                                                                       @"版本清单获取失败"}]];
        return;
    }

    NSString *urlString = urls[index];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:
                               [NSURL URLWithString:urlString]];
    req.timeoutInterval = 30;
    [req setValue:kUserAgent forHTTPHeaderField:@"User-Agent"];
    [A2Log log:@"[A2-DL] 版本清单源 %@", urlString];

    NSURLSessionDataTask *t = [_session dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *error) {
        if (self.cancelled) return;
        if (error) {
            [self fetchManifestFromURLs:urls index:index + 1 lastError:error];
            return;
        }
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![json isKindOfClass:NSDictionary.class]) {
            NSError *fmt = [NSError errorWithDomain:@"A2GameInstaller" code:2
                                           userInfo:@{NSLocalizedDescriptionKey: @"版本清单格式异常"}];
            [self fetchManifestFromURLs:urls index:index + 1 lastError:fmt];
            return;
        }

        NSArray *versions = json[@"versions"];
        NSDictionary *chosen = nil;
        NSString *url = nil;
        for (NSDictionary *v in versions) {
            if ([v[@"id"] isEqualToString:self.request.mcVersion]) {
                chosen = v;
                url = v[@"url"];
                break;
            }
        }
        if (!url.length) {
            [self failWithMessage:[NSString stringWithFormat:
                                   @"未找到版本 %@", self.request.mcVersion]];
            return;
        }

        [self report:A2InstallStageFetchManifest progress:1 message:@"版本清单已获取"];
        [self report:A2InstallStageDownloadJSON progress:0 message:@"正在下载版本信息…"];
        [self downloadVersionJSON:url
                     expectedSHA1:chosen[@"sha1"]
                     expectedSize:[chosen[@"size"] longLongValue]];
    }];
    [t resume];
}

- (void)downloadVersionJSON:(NSString *)url
               expectedSHA1:(NSString * _Nullable)expectedSHA1
               expectedSize:(int64_t)expectedSize {
    A2GamePath *path = [A2GamePath pathWithGameHome:self.request.gameHome];
    // 原版一律落到基底版本目录：带加载器时是 versions/<mcVersion>/，
    // 加载器后面会读它、并把它的 jar 硬链到自己的版本目录。
    NSString *dest = [path versionJSONPath:self.baseVersionName];

    [self download:[[A2MirrorResolver shared] candidateURLsForURL:url]
                to:dest
        stageLabel:A2InstallStageDownloadJSON
           message:@"正在下载版本信息"
        expectedSHA1:expectedSHA1
       expectedSize:expectedSize
           thenRun:^(NSError *error) {
        if (error) { [self failWithError:error]; return; }
        [self afterVersionJSON:dest];
    }];
}

/// 版本 json 到手后，解析出 jar / libraries / assets 的下载清单
- (void)afterVersionJSON:(NSString *)jsonPath {
    NSData *data = [NSData dataWithContentsOfFile:jsonPath];
    NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![json isKindOfClass:NSDictionary.class]) {
        [self failWithMessage:@"版本信息解析失败"];
        return;
    }

    // 客户端 jar 的下载地址
    NSDictionary *downloads = json[@"downloads"];
    NSDictionary *client = downloads[@"client"];
    NSString *jarURL = client[@"url"];

    A2GamePath *path = [A2GamePath pathWithGameHome:self.request.gameHome];
    NSString *jarDest = [path versionJarPath:self.baseVersionName];

    if (!jarURL.length) {
        [self failWithMessage:@"版本信息里没有客户端下载地址"];
        return;
    }

    [self report:A2InstallStageDownloadJar progress:0 message:@"正在下载客户端…"];
    [self download:[[A2MirrorResolver shared] candidateURLsForURL:jarURL]
                to:jarDest stageLabel:A2InstallStageDownloadJar
           message:@"正在下载客户端"
        expectedSHA1:client[@"sha1"]
       expectedSize:[client[@"size"] longLongValue]
           thenRun:^(NSError *error) {
        if (error) { [self failWithError:error]; return; }
        [self installLibrariesFromJSON:json];
    }];
}

/// 依赖库：逐个下载，跳过已存在的
- (void)installLibrariesFromJSON:(NSDictionary *)json {
    NSArray *libraries = json[@"libraries"];
    if (![libraries isKindOfClass:NSArray.class] || libraries.count == 0) {
        [self installAssetsFromJSON:json];
        return;
    }

    A2GamePath *path = [A2GamePath pathWithGameHome:self.request.gameHome];
    NSString *libRoot = [path librariesHome];

    // ★远古版本（1.12.2 及更早）★：跳过 `org.lwjgl.*`。
    //   两条理由都是硬的：
    //     ① 这些坐标里的 `*-platform` / `*-natives-*` 只有 win/linux/osx 的
    //        .dll/.so/.jnilib，iOS 上根本加载不了 —— 下了也是死重量；
    //     ② 它们一旦落进 libraries/，classpath 上 `libraries/*.jar` 排在
    //        `libs/lwjgl-<ver>/*` **之前** ⇒ 会把 org.lwjgl.* 的类抢走，
    //        让包内的 LWJGL2 兼容层（lwjgl-lwjglx.jar）完全失效。
    //   判定在 A2LegacyProfile（Core/Version）一处，这里只问一句。
    A2LegacyProfile *legacyProfile =
        [A2LegacyProfile profileForVersionJSON:json
                                     versionID:(self.baseVersionName.length > 0
                                                ? self.baseVersionName : self.request.mcVersion)];
    if (legacyProfile.requiresLWJGL2Compat) {
        [A2Log log:@"[A2-LEGACY] 装库跳过 org.lwjgl.*（%@ 走 LWJGL2 兼容层，不装桌面原生库）",
         legacyProfile.versionID];
    }

    NSMutableArray<NSArray *> *pending = [NSMutableArray array];
    for (NSDictionary *lib in libraries) {
        if (![lib isKindOfClass:NSDictionary.class]) continue;

        NSString *libName = [lib[@"name"] isKindOfClass:NSString.class] ? lib[@"name"] : @"";
        if (legacyProfile.requiresLWJGL2Compat && [libName hasPrefix:@"org.lwjgl."]) continue;

        // 检查规则：allow/disallow（区分操作系统）
        if (![self isLibraryAllowed:lib]) continue;

        NSDictionary *artifacts = lib[@"downloads"];
        NSDictionary *artifact = artifacts[@"artifact"];
        if (![artifact isKindOfClass:NSDictionary.class]) continue;

        NSString *relPath = artifact[@"path"];
        NSString *url = artifact[@"url"];
        if (!relPath.length || !url.length) continue;
        if (!A2GameInstallerRelativePathIsSafe(relPath, libRoot)) {
            [A2Log log:@"[A2-INSTALL] ★拒绝越界库路径★ %@", relPath];
            continue;
        }

        NSString *dest = [libRoot stringByAppendingPathComponent:relPath];
        if ([NSFileManager.defaultManager fileExistsAtPath:dest]) continue;   // 已有就跳过

        // ★把 index 里的 size/sha1 一并向下载引擎与预统计传递★
        //   size ⇒ 预统计零 HEAD；sha1 ⇒ 流式校验 + 已存在时可零流量跳过。
        [pending addObject:@[[[A2MirrorResolver shared] candidateURLsForURL:url],
                             dest,
                             @([artifact[@"size"] longLongValue]),
                             artifact[@"sha1"] ?: @""]];
    }

    if (pending.count == 0) {
        [self report:A2InstallStageDownloadLibraries progress:1 message:@"依赖库已完整"];
        [self installAssetsFromJSON:json];
        return;
    }

    [self downloadBatch:pending
                  stage:A2InstallStageDownloadLibraries
            messageBase:@"正在下载依赖库"
               thenRun:^(NSError *error) {
        if (error) { [self failWithError:error]; return; }
        [self installAssetsFromJSON:json];
    }];
}

/// 检查依赖库在当前系统上是否适用
- (BOOL)isLibraryAllowed:(NSDictionary *)lib {
    NSArray *rules = lib[@"rules"];
    if (![rules isKindOfClass:NSArray.class] || rules.count == 0) return YES;

    // 默认不允许，遇到匹配的 allow 才通过
    BOOL allowed = NO;
    for (NSDictionary *rule in rules) {
        if (![rule isKindOfClass:NSDictionary.class]) continue;
        NSString *action = rule[@"action"];
        NSDictionary *os = rule[@"os"];
        BOOL matches = YES;

        if ([os isKindOfClass:NSDictionary.class]) {
            NSString *osName = os[@"name"];
            // iOS 上按 macOS 处理（原生库大多通用），部分库有 ios 专属条目
            if ([osName isEqualToString:@"windows"] ||
                [osName isEqualToString:@"linux"]) {
                matches = NO;
            } else if ([osName isEqualToString:@"osx"] ||
                       [osName isEqualToString:@"macos"] ||
                       [osName isEqualToString:@"ios"]) {
                matches = YES;
            } else {
                matches = NO;
            }
        }

        if (matches) {
            allowed = [action isEqualToString:@"allow"];
        }
    }
    return allowed;
}

/// 资源文件（assets）
- (void)installAssetsFromJSON:(NSDictionary *)json {
    NSDictionary *assetIndex = json[@"assetIndex"];
    NSString *indexURL = assetIndex[@"url"];

    if (!indexURL.length) {
        [self report:A2InstallStageDownloadAssets progress:1 message:@"无需下载资源"];
        [self installLoaderIfNeeded];
        return;
    }

    A2GamePath *path = [A2GamePath pathWithGameHome:self.request.gameHome];
    NSString *assetsRoot = [path assetsHome];
    NSString *indexesDir = [assetsRoot stringByAppendingPathComponent:@"indexes"];
    [NSFileManager.defaultManager createDirectoryAtPath:indexesDir
                            withIntermediateDirectories:YES attributes:nil error:nil];

    NSString *indexID = assetIndex[@"id"] ?: @"legacy";
    NSString *indexPath = [indexesDir stringByAppendingPathComponent:
                           [indexID stringByAppendingPathExtension:@"json"]];

    [self report:A2InstallStageDownloadAssets progress:0 message:@"正在下载资源索引…"];
    [self download:[[A2MirrorResolver shared] candidateURLsForURL:indexURL]
                to:indexPath stageLabel:A2InstallStageDownloadAssets
           message:@"正在下载资源索引"
        expectedSHA1:assetIndex[@"sha1"]
       expectedSize:[assetIndex[@"size"] longLongValue]
           thenRun:^(NSError *error) {
        if (error) { [self failWithError:error]; return; }
        [self downloadAssetObjects:indexPath assetsRoot:assetsRoot];
    }];
}

/// 按索引逐个下载资源对象。
/// 注意：数千个文件，这里只下必要的一批（音效/语言/字体），
/// 材质与模型在启动时按需下载，避免安装阶段过久。
- (void)downloadAssetObjects:(NSString *)indexPath assetsRoot:(NSString *)assetsRoot {
    NSData *data = [NSData dataWithContentsOfFile:indexPath];
    NSDictionary *index = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    NSDictionary *objects = index[@"objects"];

    if (![objects isKindOfClass:NSDictionary.class] || objects.count == 0) {
        [self report:A2InstallStageDownloadAssets progress:1 message:@"资源已就绪"];
        [self installLoaderIfNeeded];
        return;
    }

    NSString *objectsRoot = [assetsRoot stringByAppendingPathComponent:@"objects"];
    BOOL mirrorHealthy = NO;
    if ([A2MirrorResolver shared].enabled && [A2MirrorResolver isChinaMainland]) {
        // 只探测一次：挑一个 <=64KB 的对象，2 秒内能 200 且长度对得上才整批走镜像。
        // BMCLAPI 现在经常超时；探测失败就老老实实走官方，不让 5404 个文件各超时一次。
        for (NSString *key in objects) {
            NSDictionary *obj = objects[key];
            NSString *hash = obj[@"hash"];
            int64_t sz = [obj[@"size"] longLongValue];
            if (![hash isKindOfClass:NSString.class] || !A2GameInstallerIsSHA1Hex(hash) ||
                sz <= 0 || sz > 64 * 1024) {
                continue;
            }
            NSString *probe = [NSString stringWithFormat:@"%@/%@/%@",
                               kResourcesBaseURL, [hash substringToIndex:2], hash];
            NSString *mirror = [A2MirrorResolver bmclAssetURLForURL:probe];
            if (mirror.length > 0) {
                mirrorHealthy = [[A2MirrorResolver shared] probeURL:mirror
                                                       expectedSize:sz
                                                            timeout:2.0];
            }
            break;
        }
        [A2Log log:@"[A2-DL] 资源镜像探测：BMCLAPI %@",
              mirrorHealthy ? @"可用，整批资源镜像优先" : @"不可用，整批资源走官方"];
    }

    NSMutableArray<NSArray *> *pending = [NSMutableArray array];

    for (NSString *key in objects) {
        NSDictionary *obj = objects[key];
        NSString *hash = obj[@"hash"];
        if (![hash isKindOfClass:NSString.class] || !A2GameInstallerIsSHA1Hex(hash)) {
            [A2Log log:@"[A2-INSTALL] ★拒绝非法资源 hash★ %@", hash ?: @"(空)"];
            continue;
        }

        // 对象按 hash 前两位分目录存
        NSString *sub = [hash substringToIndex:2];
        NSString *dir = [objectsRoot stringByAppendingPathComponent:sub];
        NSString *dest = [dir stringByAppendingPathComponent:hash];

        if ([NSFileManager.defaultManager fileExistsAtPath:dest]) continue;

        NSString *url = [NSString stringWithFormat:@"%@/%@/%@",
                         kResourcesBaseURL, sub, hash];
        NSMutableArray<NSString *> *candidates = [NSMutableArray array];
        if (mirrorHealthy) {
            NSString *mirror = [A2MirrorResolver bmclAssetURLForURL:url];
            if (mirror.length > 0) [candidates addObject:mirror];
        }
        [candidates addObject:url];
        // hash 本身就是 SHA1；size 来自 index ⇒ 预统计不再对几千个对象发 HEAD。
        [pending addObject:@[candidates,
                             dest,
                             @([obj[@"size"] longLongValue]),
                             hash ?: @""]];
    }

    if (pending.count == 0) {
        [self report:A2InstallStageDownloadAssets progress:1 message:@"资源已完整"];
        [self installLoaderIfNeeded];
        return;
    }

    [self downloadBatch:pending
                  stage:A2InstallStageDownloadAssets
            messageBase:[NSString stringWithFormat:@"正在下载资源（%lu 个文件）",
                         (unsigned long)pending.count]
               thenRun:^(NSError *error) {
        if (error) { [self failWithError:error]; return; }
        [self installLoaderIfNeeded];
    }];
}

#pragma mark - 加载器

- (void)installLoaderIfNeeded {
    if (!self.request.loaderType) {
        // 没有加载器时 API 模组无法工作 —— 直接跳过并收尾
        [self endInstallation];
        return;
    }

    A2ModLoaderType type = (A2ModLoaderType)self.request.loaderType.integerValue;

    // 不支持自动安装的加载器直接拒绝，不假装成功
    if (![A2ModLoaderInstaller supportsAutoInstall:type]) {
        [self failWithMessage:[NSString stringWithFormat:
            @"%@ 不支持自动安装，请手动下载安装包后放入 versions 目录",
            [A2ModLoaderAPI displayNameForType:type]]];
        return;
    }

    [self report:A2InstallStageInstallLoader progress:0
         message:[NSString stringWithFormat:@"正在准备 %@…",
                  [A2ModLoaderAPI displayNameForType:type]]];

    __weak typeof(self) weakSelf = self;
    [[A2ModLoaderAPI shared] versionsForLoader:type
                                     mcVersion:self.request.mcVersion
                                    completion:^(NSArray<A2ModLoaderVersion *> *versions,
                                                 NSError *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (self.cancelled) return;
        if (error) { [self failWithError:error]; return; }

        if (versions.count == 0) {
            [self failWithMessage:[NSString stringWithFormat:
                @"%@ 不支持游戏版本 %@",
                [A2ModLoaderAPI displayNameForType:type], self.request.mcVersion]];
            return;
        }

        // 选定版本：用户指定优先，否则取第一个稳定版
        A2ModLoaderVersion *chosen = nil;
        if (self.request.loaderVersion.length) {
            for (A2ModLoaderVersion *v in versions) {
                if ([v.version isEqualToString:self.request.loaderVersion]) { chosen = v; break; }
            }
        }
        if (!chosen) {
            for (A2ModLoaderVersion *v in versions) {
                if (v.stable) { chosen = v; break; }
            }
        }
        if (!chosen) chosen = versions.firstObject;

        [self report:A2InstallStageInstallLoader progress:0.1
             message:[NSString stringWithFormat:@"正在安装 %@…", chosen.displayName]];

        // 真正执行安装
        // ★生命周期★ installer 是异步下载的持有者：它的 _session 一旦被释放，
        //   NSURLSession 会静默取消所有任务（现象：全部"开始下载"、零"完成"、零"失败"）。
        //   所以必须由 self 强引用到安装结束。
        A2ModLoaderInstaller *installer = [[A2ModLoaderInstaller alloc] init];
        self.activeLoaderInstaller = installer;
        [installer installLoader:chosen
                       mcVersion:self.request.mcVersion
                     versionName:self.request.versionName
                        gameHome:self.request.gameHome
                        progress:^(double p, NSString *message) {
            // 把加载器安装的进度映射到本阶段
            [self report:A2InstallStageInstallLoader progress:p message:message];
        }
                      completion:^(BOOL success, NSError *error) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            // 安装结束（成功或失败）才允许释放安装器与其 NSURLSession
            self.activeLoaderInstaller = nil;
            if (self.cancelled) return;
            if (!success) { [self failWithError:error]; return; }
            [self installAPIModIfNeeded];
        }];
    }];
}

/// 安装前置模组（Fabric API 等）。
///
/// 对照 ZL2：API 模组是独立的下载项 —— 它本质上是个普通模组，
/// 只是几乎所有模组都依赖它，所以值得在界面上单列、在流程里必装。
/// 它落在版本的 mods 目录下，不走加载器那套版本 json 合并。
- (void)installAPIModIfNeeded {
    if (!self.request.apiModType) {
        [self endInstallation];
        return;
    }

    A2ModLoaderType apiType = (A2ModLoaderType)self.request.apiModType.integerValue;
    NSString *apiName = [A2ModLoaderAPI displayNameForType:apiType];

    [self report:A2InstallStageInstallLoader progress:0
         message:[NSString stringWithFormat:@"正在获取 %@…", apiName]];

    __weak typeof(self) weakSelf = self;
    [[A2ModLoaderAPI shared] versionsForLoader:apiType
                                     mcVersion:self.request.mcVersion
                                    completion:^(NSArray<A2ModLoaderVersion *> *versions,
                                                 NSError *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self.cancelled) return;
        if (error || versions.count == 0) {
            // API 模组失败不阻断整个安装 —— 用户仍可手动补装
            [A2Logger warning:@"GameInstaller"
                   message:[NSString stringWithFormat:
                            @"%@ 获取失败，跳过（不影响游戏本体）", apiName]];
            [self report:A2InstallStageInstallLoader progress:1
                 message:[NSString stringWithFormat:@"%@ 获取失败，已跳过", apiName]];
            [self endInstallation];
            return;
        }

        // 选定版本
        A2ModLoaderVersion *chosen = versions.firstObject;
        if (self.request.apiModVersion.length) {
            for (A2ModLoaderVersion *v in versions) {
                if ([v.version isEqualToString:self.request.apiModVersion]) { chosen = v; break; }
            }
        }

        [A2Logger info:@"GameInstaller"
               message:[NSString stringWithFormat:@"%@ 选定版本 %@", apiName, chosen.version]];

        // 真的下载并装到版本的 mods 目录
        [[A2APIModDownloader shared]
            installAPIType:apiType
                 mcVersion:self.request.mcVersion
               versionName:self.request.versionName
                  gameHome:self.request.gameHome
          preferredVersion:chosen.version
                  progress:^(double p, NSString *msg) {
            [self report:A2InstallStageInstallLoader progress:p message:msg];
        }
                completion:^(BOOL success, NSError *apiError) {
            // 失败不阻断 —— 用户仍可手动补装，游戏本体已经装好了
            if (!success) {
                [A2Logger warning:@"GameInstaller"
                       message:[NSString stringWithFormat:@"%@ 安装失败：%@（不影响游戏本体）",
                                apiName, apiError.localizedDescription ?: @""]];
            }
            [self endInstallation];
        }];
    }];
}

/// 把 API 模组的选择写进版本配置，供后续补装
- (void)recordAPIModSelection:(A2ModLoaderType)type version:(NSString *)version {
    A2GamePath *path = [A2GamePath pathWithGameHome:self.request.gameHome];
    NSString *dir = [path launcherDataPath:self.request.versionName];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES attributes:nil error:nil];

    NSDictionary *info = @{
        @"apiModType": [A2ModLoaderAPI identifierForType:type],
        @"apiModVersion": version,
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:info
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:nil];
    NSString *dest = [dir stringByAppendingPathComponent:@"api_mod.json"];
    [data writeToFile:dest atomically:YES];
}

#pragma mark - 收尾

- (void)endInstallation {
    [self report:A2InstallStageFinalize progress:0 message:@"正在收尾…"];

    // 写入版本配置（含隔离的初始值：跟随全局）
    A2GamePath *path = [A2GamePath pathWithGameHome:self.request.gameHome];
    NSString *dir = [path launcherDataPath:self.request.versionName];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES attributes:nil error:nil];

    NSString *configPath = [dir stringByAppendingPathComponent:@"config.json"];
    if (![NSFileManager.defaultManager fileExistsAtPath:configPath]) {
        A2VersionIsolation *iso = [A2VersionIsolation new];
        NSData *d = [NSJSONSerialization dataWithJSONObject:[iso toDictionary]
                                                    options:NSJSONWritingPrettyPrinted error:nil];
        [d writeToFile:configPath atomically:YES];
    }

    // ========================================================================
    // ★[A2-INSTANCE] 实例落位判据行（安装侧）★
    // ------------------------------------------------------------------------
    // 判据 = 启动链真的要打开的那两个文件：
    //          <gameHome>/versions/<版本名>/<版本名>.json
    //          <gameHome>/versions/<版本名>/<版本名>.jar
    //   两者都走 A2GamePath 的同一处计算（与下载落点、与启动读取同一处，
    //   不在这里另拼一份路径）。
    // 带加载器时另查基底版本：加载器 json 以 inheritsFrom 指向它、
    //   它的 jar 被硬链到加载器版本目录 —— 缺了照样起不来。
    // ★判据为假 ⇒ 如实报失败★：报「安装完成」却不在 versions/ 里留下可用
    //   实例，正是本单要消灭的半成品形态（包内 versions/ = 0 的成因）。
    // ========================================================================
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *instanceJSON = [path versionJSONPath:self.request.versionName];
    NSString *instanceJar = [path versionJarPath:self.request.versionName];
    BOOL jsonExists = [fm fileExistsAtPath:instanceJSON];
    BOOL jarExists = [fm fileExistsAtPath:instanceJar];
    BOOL instanceOK = jsonExists && jarExists;

    BOOL baseOK = YES;
    NSString *baseField = @"";
    if (![self.baseVersionName isEqualToString:self.request.versionName]) {
        baseOK = [fm fileExistsAtPath:[path versionJSONPath:self.baseVersionName]]
              && [fm fileExistsAtPath:[path versionJarPath:self.baseVersionName]];
        baseField = [NSString stringWithFormat:@" base=%@ baseExists=%d",
                     self.baseVersionName, baseOK ? 1 : 0];
    }

    // ★可 grep 的判据行（默认可见）★
    [A2Log log:@"[A2-INSTANCE] id=%@ jar=%@ json=%@ exists=%d stage=install assets=%@ libraries=%@%@",
     self.request.versionName, instanceJar, instanceJSON, instanceOK ? 1 : 0,
     [path assetsHome], [path librariesHome], baseField];

    if (!instanceOK || !baseOK) {
        [self failWithMessage:[NSString stringWithFormat:
            @"安装收尾校验未通过：versions/%@ 缺 json 或 jar（json=%d jar=%d）%@",
            self.request.versionName, jsonExists ? 1 : 0, jarExists ? 1 : 0,
            baseOK ? @"" : [NSString stringWithFormat:@"，且基底 %@ 不完整", self.baseVersionName]]];
        return;
    }

    [self report:A2InstallStageFinalize progress:1 message:@"安装完成"];
    [A2Log log:@"installer: 安装完成 %@", self.request.versionName];
    if (self.completionBlock) self.completionBlock(YES, nil);
}

#pragma mark - 下载辅助

/// 单文件下载（带校验、断点、镜像）
- (void)download:(NSArray<NSString *> *)urls
              to:(NSString *)dest
      stageLabel:(A2InstallStage)stage
         message:(NSString *)message
         thenRun:(void (^)(NSError * _Nullable))then {
    [self download:urls
                to:dest
        stageLabel:stage
           message:message
        expectedSHA1:nil
       expectedSize:0
           thenRun:then];
}

/// 单文件下载（可带 index 里现成的 SHA1 / size）。
/// ★为什么带 size★ 批量预统计不再对每个文件发 HEAD；★为什么带 SHA1★ 下载引擎可
/// 在落盘前流式校验，还能在文件已存在时直接零流量跳过。
- (void)download:(NSArray<NSString *> *)urls
              to:(NSString *)dest
      stageLabel:(A2InstallStage)stage
         message:(NSString *)message
      expectedSHA1:(NSString * _Nullable)expectedSHA1
     expectedSize:(int64_t)expectedSize
         thenRun:(void (^)(NSError * _Nullable))then {

    if (self.cancelled) return;

    // 大文件单文件下载也走 v2 分段（客户端 jar 通常在这里，而不是 batch）。
    if ([A2DownloadEngineV2 isEnabled] && expectedSize >= 8LL * 1024 * 1024) {
        NSMutableArray<NSURL *> *list = [NSMutableArray array];
        for (NSString *u in urls) {
            NSURL *url = [NSURL URLWithString:u];
            if (url) [list addObject:url];
        }
        if (list.count > 0) {
            A2DownloadBatchItem *item = [A2DownloadBatchItem new];
            item.candidateURLs = list;
            item.destinationPath = dest;
            item.displayName = dest.lastPathComponent;
            item.expectedSHA1 = expectedSHA1;
            item.expectedSize = expectedSize;
            item.allowZipFallbackCheck = YES;

            A2DownloadBatch *batch = [A2DownloadBatch new];
            batch.items = @[item];
            // 单文件也留 8 条预算：40MB 客户端 jar 才能开 4 段；只下这一个文件，不会并发别的。
            batch.concurrency = 8;
            batch.perHostConcurrency = 8;
            batch.skipExisting = YES;

            __block int64_t lastDone = 0;
            __block int64_t v2Acc = 0;
            __weak typeof(self) weakSelfV2 = self;
            void (^v2Progress)(int64_t, int64_t) = ^(int64_t delta, int64_t total) {
                __strong typeof(weakSelfV2) self = weakSelfV2;
                if (!self || self.cancelled || total <= 0) return;
                v2Acc += delta;
                if (v2Acc < 0) v2Acc = 0;
                double p = MIN(1.0, (double)v2Acc / (double)total);
                [self report:stage progress:p
                     message:[NSString stringWithFormat:@"%@  %.1f / %.1f MB",
                              message, (double)v2Acc / 1048576.0, (double)total / 1048576.0]];
            };
            A2DownloadBatchOperation *op = [[A2DownloadEngineV2 shared] startBatch:batch
                progress:^(A2DownloadBatchOperation *operation) {
                    int64_t delta = operation.doneBytes - lastDone;
                    lastDone = operation.doneBytes;
                    v2Progress(delta, operation.totalBytes);
                }
                completion:^(BOOL success, NSError *error) {
                    __strong typeof(weakSelfV2) self = weakSelfV2;
                    if (self) self.singleFileOpV2 = nil;
                    if (then) then(success ? nil : error);
                }];
            self.singleFileOpV2 = op;
            return;
        }
    }

    A2DownloadRequest *req = [A2DownloadRequest new];
    NSMutableArray<NSURL *> *list = [NSMutableArray array];
    for (NSString *u in urls) {
        NSURL *url = [NSURL URLWithString:u];
        if (url) [list addObject:url];
    }
    req.candidateURLs = list;
    req.destinationPath = dest;
    req.expectedSHA1 = expectedSHA1;
    req.expectedSize = expectedSize;
    req.allowZipFallbackCheck = YES;

    __weak typeof(self) weakSelf = self;
    __block int64_t acc = 0;
    __block BOOL counted = NO;   // 每个文件只把总大小计入批次一次
    [[A2DownloadEngine sharedClient] startRequest:req
        progress:^(int64_t delta, int64_t total) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self.cancelled || total <= 0) return;
        // 用累计值算阶段进度
        acc += delta;
        if (acc < 0) acc = 0;

        // ★批量模式：显示「整批」的已下载/总大小★（用户要求：总大小，不是单文件大小）
        if (self.a2InBatch) {
            @synchronized (self) {
                if (total > 0 && !counted) {
                    counted = YES;
                    // 预统计成功时总量已经算进去了，这里不要再累加（否则总量翻倍）
                    if (!self.a2BatchTotalKnown) self.a2BatchBytesTotal += total;
                }
                self.a2BatchBytesDone += delta;
                if (self.a2BatchBytesDone < 0) self.a2BatchBytesDone = 0;
                // ★2026-10-18 修统计口径★ HEAD 预统计可能偏低（有的服务端不给 Content-Length /
                //   被重定向）⇒ 已下字节超过总量时，把总量抬到"已下"，百分比就不会虚高到 100%。
                if (self.a2BatchBytesDone > self.a2BatchBytesTotal) {
                    self.a2BatchBytesTotal = self.a2BatchBytesDone;
                }
                double bp = (self.a2BatchBytesTotal > 0)
                    ? MIN(1.0, (double)self.a2BatchBytesDone / (double)self.a2BatchBytesTotal)
                    : 0.0;
                // ★单一文案 + 限流★ 每 0.15s 最多刷一次，且永远是同一个格式串，
                //   避免"来回闪"（之前不同文件带不同前缀，用户看到文字在跳）。
                NSTimeInterval now = [NSDate date].timeIntervalSince1970;
                if (now - self.a2LastReportAt < 0.15 && bp < 1.0) return;
                self.a2LastReportAt = now;
                NSString *totalText = self.a2BatchBytesTotal > 0
                    ? [NSString stringWithFormat:@"%.1f MB", (double)self.a2BatchBytesTotal / 1048576.0]
                    : @"统计中…";
                [self report:stage progress:bp
                     message:[NSString stringWithFormat:@"已下载 %.1f MB / 共 %@ · %.0f%%",
                              (double)self.a2BatchBytesDone / 1048576.0, totalText, bp * 100.0]];
            }
            return;
        }

        double p = MIN(1.0, (double)acc / (double)total);
        [self report:stage progress:p
             message:[NSString stringWithFormat:@"%@  %.1f / %.1f MB",
                      message, (double)acc / 1048576.0, (double)total / 1048576.0]];
    }
        speed:nil
        completion:^(BOOL success, NSError *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self.cancelled) return;
        if (then) then(success ? nil : error);
    }];
}

/// 批量下载（★有上限并行★）。
/// 上游原本是「逐个串行」——几十个库 + 上千个资源文件时慢得明显；
/// 这里只改“同时在飞几个”，每个文件仍走同一条 download: 路径（候选/校验/断点不变），
/// 单文件失败仍只计数、不中断整体。并发数默认 4，可用偏好键 A2DownloadConcurrency 覆盖(1~8)。
/// 新版批量下载：把整批文件交给 A2DownloadEngineV2，
/// 只上报一个总字节进度 + 总速度（PCL CE 式，不暴露单文件抖动）。
- (void)downloadBatchV2:(NSArray<NSArray *> *)items
                   stage:(A2InstallStage)stage
             messageBase:(NSString *)base
                 thenRun:(void (^)(NSError * _Nullable))then {
    NSMutableArray<A2DownloadBatchItem *> *batchItems = [NSMutableArray arrayWithCapacity:items.count];
    for (NSArray *pair in items) {
        NSArray<NSString *> *urls = A2GameInstallerURLList(pair.count > 0 ? pair[0] : nil);
        NSString *dest = (pair.count > 1 && [pair[1] isKindOfClass:NSString.class]) ? pair[1] : nil;
        if (urls.count == 0 || dest.length == 0) continue;
        NSMutableArray<NSURL *> *nsurls = [NSMutableArray array];
        for (NSString *u in urls) {
            NSURL *url = [NSURL URLWithString:u];
            if (url) [nsurls addObject:url];
        }
        if (nsurls.count == 0) continue;
        A2DownloadBatchItem *item = [A2DownloadBatchItem new];
        item.candidateURLs = nsurls;
        item.destinationPath = dest;
        item.displayName = dest.lastPathComponent;
        item.expectedSize = (pair.count > 2 && [pair[2] respondsToSelector:@selector(longLongValue)])
            ? [pair[2] longLongValue] : 0;
        item.expectedSHA1 = (pair.count > 3 && [pair[3] isKindOfClass:NSString.class])
            ? pair[3] : nil;
        item.allowZipFallbackCheck = YES;
        [batchItems addObject:item];
    }

    A2DownloadBatch *batch = [A2DownloadBatch new];
    batch.items = batchItems;
    NSInteger concurrency = [NSUserDefaults.standardUserDefaults integerForKey:@"A2DownloadConcurrency"];
    batch.concurrency = concurrency > 0 ? MAX(1, MIN(64, concurrency)) : 32;
    // 大文件吃带宽（最多 8 条），小文件吃延迟（其余槽位）。5000+ 个资源文件
    // 如果都挤在 8 条连接上，单文件往返 1 秒 => 全阶段只有 0.3~0.5MB/s。
    batch.largeConcurrency = 8;
    batch.largeFileThreshold = 256LL * 1024;   // ≥256KB 进带宽车道（最多 8 条）
    batch.perHostConcurrency = MAX(32, batch.concurrency);
    batch.skipExisting = YES;
    batch.itemEventBlock = ^(A2DownloadBatchItem *item, BOOL success,
                             NSUInteger done, NSUInteger total) {
        [NSNotificationCenter.defaultCenter postNotificationName:A2DownloadBatchItemDidFinishNotification
                                                          object:nil
                                                        userInfo:@{
            A2DownloadBatchItemNameKey: item.displayName ?: item.destinationPath.lastPathComponent ?: @"",
            A2DownloadBatchItemIndexKey: @(item.itemIndex),
            A2DownloadBatchItemSuccessKey: @(success),
            A2DownloadBatchItemDoneCountKey: @(done),
            A2DownloadBatchItemTotalCountKey: @(total),
        }];
    };

    NSMutableArray<NSString *> *names = [NSMutableArray arrayWithCapacity:batchItems.count];
    int64_t knownBytes = 0;
    for (A2DownloadBatchItem *item in batchItems) {
        if (item.expectedSize > 0) knownBytes += item.expectedSize;
        [names addObject:item.displayName ?: item.destinationPath.lastPathComponent ?: @""];
    }
    [NSNotificationCenter.defaultCenter postNotificationName:A2DownloadBatchDidStartNotification
                                                      object:nil
                                                    userInfo:@{
        A2DownloadBatchItemsKey: names,
        A2DownloadBatchTotalCountKey: @(batchItems.count),
    }];
    [A2Log log:@"[A2-DL] v2 batch 共 %lu 个文件，并发=%ld（≥256KB 最多 %ld 条），预统计=%.1f MB",
          (unsigned long)batchItems.count, (long)batch.concurrency,
          (long)batch.largeConcurrency, (double)knownBytes / 1048576.0];

    __weak typeof(self) weakSelf = self;
    __block A2DownloadBatchOperation *lastOp = nil;
    A2DownloadBatchOperation *batchOp = [[A2DownloadEngineV2 shared] startBatch:batch
        progress:^(A2DownloadBatchOperation *op) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || self.cancelled) return;
            lastOp = op;
            NSString *speedText = op.speed > 0
                ? [NSString stringWithFormat:@"%.1f MB/s", op.speed / 1048576.0]
                : nil;
            NSString *msg;
            NSUInteger remaining = (op.doneCount >= op.totalCount)
                ? 0 : (op.totalCount - op.doneCount);
            if (op.totalBytes > 0) {
                msg = [NSString stringWithFormat:@"已下载 %.1f MB / 共 %.1f MB · %.0f%%%@ · 剩余 %lu 个文件",
                       (double)op.doneBytes / 1048576.0,
                       (double)op.totalBytes / 1048576.0,
                       op.progress * 100.0,
                       speedText.length ? [@" · " stringByAppendingString:speedText] : @"",
                       (unsigned long)remaining];
            } else {
                msg = [NSString stringWithFormat:@"已下载 %.1f MB%@ · 剩余 %lu 个文件",
                       (double)op.doneBytes / 1048576.0,
                       speedText.length ? [@" · " stringByAppendingString:speedText] : @"",
                       (unsigned long)remaining];
            }
            [self report:stage progress:op.progress message:msg];
        }
        completion:^(BOOL success, NSError *error) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || self.cancelled) return;
            [A2Log log:@"[A2-DL] v2 batch 完成=%d 成功=%lu 失败=%lu 总量=%.1f MB err=%@",
                  success, (unsigned long)lastOp.successCount, (unsigned long)lastOp.failedCount,
                  (double)lastOp.totalBytes / 1048576.0,
                  error.localizedDescription ?: @"-"];
            weakSelf.batchOperationV2 = nil;
            if (then) then(success ? nil : error);
        }];
    self.batchOperationV2 = batchOp;
}

- (void)downloadBatch:(NSArray<NSArray *> *)items
                stage:(A2InstallStage)stage
           messageBase:(NSString *)base
              thenRun:(void (^)(NSError * _Nullable))then {

    NSUInteger total = items.count;
    if (total == 0) { if (then) then(nil); return; }

    // ★新版批量下载引擎★：多个文件合并成一个总字节/总速度，旧引擎仍可用设置页切回。
    if ([A2DownloadEngineV2 isEnabled]) {
        [self downloadBatchV2:items stage:stage messageBase:base thenRun:then];
        return;
    }

    NSInteger concurrency = [NSUserDefaults.standardUserDefaults integerForKey:@"A2DownloadConcurrency"];
    // ★2026-10-18 提速★ 几千个资源文件是"延迟瓶颈"（每个请求几 ms~几十 ms 的往返），
    //   并发 4 太保守。默认提到 16，上限 32；可用偏好键 A2DownloadConcurrency 覆盖。
    if (concurrency <= 0) concurrency = 32;
    concurrency = MAX(1, MIN(64, concurrency));
    if (concurrency > (NSInteger)total) concurrency = (NSInteger)total;

    [A2Log log:@"[A2-DL] batch 总 %lu 个文件，并发=%ld（键 A2DownloadConcurrency，缺省 32）",
                 (unsigned long)total, (long)concurrency];
    @synchronized (self) {
        self.a2InBatch = YES;
        self.a2BatchBytesDone = 0;
        self.a2BatchBytesTotal = 0;
        self.a2BatchTotalKnown = NO;
        self.a2LastReportAt = 0;
    }

    __block NSUInteger index = 0;          // 下一个待发
    __block NSUInteger done = 0;           // 已完成（含失败）
    __block NSUInteger failed = 0;
    __block NSUInteger succeeded = 0;      // ★熔断判据★ 整批成功数
    __block NSUInteger consecutiveFailures = 0;  // ★熔断判据★ 连续失败数（成功即清零）
    __block BOOL finished = NO;
    __weak typeof(self) weakSelf = self;

    __block void (^pump)(void) = nil;
    pump = ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || finished) return;
        if (self.cancelled) { finished = YES; pump = nil; return; }

        // 补满窗口
        while (index < total && index - done < (NSUInteger)concurrency) {
            NSUInteger currentIndex = index;
            index++;

            NSArray *pair = items[currentIndex];
            NSArray<NSString *> *urls = A2GameInstallerURLList(pair.count > 0 ? pair[0] : nil);
            NSString *dest = (pair.count > 1 && [pair[1] isKindOfClass:NSString.class]) ? pair[1] : nil;
            int64_t expectedSize = (pair.count > 2 && [pair[2] respondsToSelector:@selector(longLongValue)])
                ? [pair[2] longLongValue] : 0;
            NSString *expectedSHA1 = (pair.count > 3 && [pair[3] isKindOfClass:NSString.class])
                ? pair[3] : nil;
            if (urls.count == 0 || dest.length == 0) {
                done++; failed++; continue;
            }

            [self download:urls to:dest stageLabel:stage
                   message:base
              expectedSHA1:expectedSHA1
             expectedSize:expectedSize
                   thenRun:^(NSError *error) {
                __strong typeof(weakSelf) self = weakSelf;
                if (!self) return;

                NSError *breakerError = nil;
                BOOL allDone = NO;
                NSUInteger stillQueued = 0;
                NSUInteger consecutiveSnapshot = 0;
                NSString *lastReason = error.localizedDescription;

                @synchronized (self) {
                    // 已熔断/已完成：迟到的完成回调不再推进状态机
                    if (finished) return;

                    // 单个文件失败默认不中断整体 —— 依赖库里有可选组件，下载不到不影响启动。
                    // 但「连续失败且整批零成功」不是单文件问题 ⇒ 见下方熔断。
                    if (error) { failed++; consecutiveFailures++; }
                    else { succeeded++; consecutiveFailures = 0; }
                    done++;

                    // ★文案统一★：整批只用"已下载 X / 共 Y · P%"这一种串，进度按字节推进，
                    //   ★不再★在文件完成瞬间切成别的文案（那正是"来回闪"的来源）。
                    if (self.a2BatchBytesDone > self.a2BatchBytesTotal) {
                        self.a2BatchBytesTotal = self.a2BatchBytesDone;
                    }
                    double bp = (self.a2BatchBytesTotal > 0)
                        ? MIN(1.0, (double)self.a2BatchBytesDone / (double)self.a2BatchBytesTotal)
                        : 0.0;
                    [self report:stage progress:bp
                         message:[NSString stringWithFormat:@"已下载 %.1f MB / 共 %.1f MB · %.0f%%",
                                  (double)self.a2BatchBytesDone / 1048576.0,
                                  (double)self.a2BatchBytesTotal / 1048576.0,
                                  bp * 100.0]];

                    // ★整批熔断★ 连续 N 个失败且零成功 ⇒ 源/网络整体不可用，别把剩下几百个再打一遍
                    if (succeeded == 0 && consecutiveFailures >= kBatchBreakAfterConsecutiveFailures) {
                        finished = YES;
                        self.a2InBatch = NO;
                        consecutiveSnapshot = consecutiveFailures;
                        stillQueued = (total > done) ? (total - done) : 0;
                        breakerError = [NSError errorWithDomain:A2DownloadErrorDomain
                                                           code:A2DownloadErrorAllCandidatesExhausted
                                                       userInfo:@{
                            NSLocalizedDescriptionKey: [NSString stringWithFormat:
                                @"下载已中止：连续 %lu 个文件失败且没有一个是成功的（下载源或网络不可用）%@",
                                (unsigned long)consecutiveFailures,
                                lastReason.length > 0
                                    ? [NSString stringWithFormat:@"，最后一个错误：%@", lastReason]
                                    : @""],
                        }];
                    } else if (done >= total) {
                        finished = YES;
                        self.a2InBatch = NO;
                        allDone = YES;
                    }
                }

                if (breakerError) {
                    // 还在飞的一起收掉：它们的结果对这次安装已经没有意义
                    [[A2DownloadEngine sharedClient] cancelAll];
                    [A2Log log:@"[A2-DL] 整批熔断：连续失败 %lu 个、成功 0 个，已中止；未发起 %lu 个，末次原因=%@",
                                 (unsigned long)consecutiveSnapshot,
                                 (unsigned long)stillQueued,
                                 lastReason ?: @"(未知)"];
                    if (then) then(breakerError);
                    pump = nil;
                    return;
                }
                if (allDone) {
                    [A2Log log:@"[A2-DL] batch 完成：%lu 个，失败 %lu，总大小 %.1f MB",
                                 (unsigned long)total, (unsigned long)failed,
                                 (double)self.a2BatchBytesTotal / 1048576.0];
                    if (then) then(nil);
                    pump = nil;
                    return;
                }
                if (pump) pump();
            }];
        }
    };

    // ★先算总量，再开工★（PCL 式：进度一开始就是「已下载 0.0 / 共 X MB · 0%」）
    __weak typeof(self) weakPrefetch = self;
    [self preflightSizesForItems:items completion:^{
        __strong typeof(weakPrefetch) strongSelf = weakPrefetch;
        if (!strongSelf || strongSelf.cancelled) return;
        // 开工瞬间就把总量写上，避免第一秒还显示上一阶段的文案（那一下就是"闪"）
        @synchronized (strongSelf) {
            if (strongSelf.a2BatchBytesTotal > 0) {
                [strongSelf report:stage progress:0
                           message:[NSString stringWithFormat:@"已下载 0.0 MB / 共 %.1f MB · 0%%",
                                    (double)strongSelf.a2BatchBytesTotal / 1048576.0]];
            }
        }
        pump();
    }];
}

#pragma mark - 总大小预统计（PCL 式）

/// ★PCL 式预统计★ 批开始前用 HEAD 把每个文件的大小问出来，
/// 让进度条从第一秒就显示「已下载 0.0 MB / 共 X MB · 0%」，
/// 而不是像之前那样"总量"随着每个文件开始下载才一截一截往上跳。
/// 探不到的（服务端不给 Content-Length）不计入，之后仍按实际下载补。
- (void)preflightSizesForItems:(NSArray<NSArray *> *)items
                    completion:(void (^)(void))completion {
    if (items.count == 0) { if (completion) completion(); return; }

    NSMutableArray<NSString *> *urls = [NSMutableArray arrayWithCapacity:items.count];
    int64_t knownSum = 0;
    for (NSArray *pair in items) {
        int64_t known = (pair.count > 2 && [pair[2] respondsToSelector:@selector(longLongValue)])
            ? [pair[2] longLongValue] : 0;
        if (known > 0) {
            // ★index 里已经给了 size（libraries/artifact、assets/object、assetIndex、client 都有）
            //   ⇒ 不再为这几千个文件发 HEAD，直接把已知大小计入总量。
            knownSum += known;
            continue;
        }
        NSArray<NSString *> *uList = A2GameInstallerURLList(pair.count > 0 ? pair[0] : nil);
        NSString *u = uList.firstObject;
        if (u.length) [urls addObject:u];
    }
    if (urls.count == 0) {
        @synchronized (self) {
            self.a2BatchBytesTotal = knownSum;
            self.a2BatchTotalKnown = knownSum > 0;
        }
        [A2Log log:@"[A2-DL] 预统计：%lu 个文件，总大小 %.1f MB（全部来自 index，0 次 HEAD）",
                    (unsigned long)items.count, (double)knownSum / 1048576.0];
        if (completion) completion();
        return;
    }

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 8;
    cfg.HTTPMaximumConnectionsPerHost = 24;   // 预统计也跟着放宽（几千文件时 HEAD 也慢）
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];

    NSLock *lock = [NSLock new];
    __block int64_t sum = knownSum;
    __block NSUInteger pending = urls.count;
    __block BOOL finished = NO;
    NSTimeInterval deadline = [NSDate date].timeIntervalSince1970 + 15.0;

    __block void (^finishIfDone)(void) = nil;
    finishIfDone = ^{
        BOOL fire = NO;
        int64_t value = 0;
        [lock lock];
        if (!finished && (pending == 0 || [NSDate date].timeIntervalSince1970 > deadline)) {
            finished = YES;
            fire = YES;
        }
        value = sum;
        [lock unlock];
        if (!fire) return;
        [session finishTasksAndInvalidate];
        if (value > 0) {
            @synchronized (self) {
                self.a2BatchBytesTotal = value;
                self.a2BatchTotalKnown = YES;
            }
        }
        [A2Log log:@"[A2-DL] 预统计：index 已给 %.1f MB + %lu 个文件 HEAD，总大小 %.1f MB（%s）",
                    (double)knownSum / 1048576.0, (unsigned long)urls.count,
                    (double)value / 1048576.0,
                    value > 0 ? "HEAD 命中" : "服务端未给大小，边下边算"];
        if (completion) completion();
    };

    // 到点强制收尾（有文件一直不返回时不能让下载干等）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ finishIfDone(); });

    for (NSString *u in urls) {
        NSURL *url = [NSURL URLWithString:u];
        if (!url) {
            [lock lock]; if (pending > 0) pending--; [lock unlock];
            finishIfDone();
            continue;
        }
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
        req.HTTPMethod = @"HEAD";
        req.timeoutInterval = 8;
        [[session dataTaskWithRequest:req
                  completionHandler:^(NSData *data, NSURLResponse *resp, NSError *error) {
            int64_t len = (error == nil) ? (int64_t)resp.expectedContentLength : 0;
            [lock lock];
            if (len > 0) sum += len;
            if (pending > 0) pending--;
            [lock unlock];
            finishIfDone();
        }] resume];
    }
}

#pragma mark - 回调

- (void)report:(A2InstallStage)stage progress:(double)progress message:(NSString *)message {
    A2Main(^{
        if (self.progressBlock) {
            self.progressBlock(stage, MAX(0, MIN(1, progress)), message);
        }
    });
}

- (void)failWithMessage:(NSString *)msg {
    [self failWithError:[NSError errorWithDomain:@"A2Installer" code:1
                                        userInfo:@{NSLocalizedDescriptionKey: msg}]];
}

- (void)failWithError:(NSError *)error {
    [A2Log log:@"installer: 安装失败 %@：%@",
          self.request.versionName ?: @"(未知)", error.localizedDescription];
    A2Main(^{
        if (self.completionBlock) self.completionBlock(NO, error);
    });
}

@end
