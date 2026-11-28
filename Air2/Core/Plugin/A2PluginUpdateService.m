//
//  A2PluginUpdateService.m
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

#import "A2PluginUpdateService.h"

#import <CommonCrypto/CommonDigest.h>

#import "A2Log.h"
#import "A2ZipReader.h"
#import "A2PluginManifest.h"
#import "A2PluginRegistry.h"

NSString *const A2PluginUpdateErrorDomain = @"dev.airdevs.air2.plugin.update";

static const NSUInteger kA2UpdateCatalogMaxBytes = 256 * 1024;
static const unsigned long long kA2UpdatePackageMaxBytes = 64ULL * 1024ULL * 1024ULL;
static const NSUInteger kA2UpdateCatalogMaxItems = 512;

static NSError *A2UpdateError(A2PluginUpdateError code, NSString *stableCode,
                              NSString *format, ...) NS_FORMAT_FUNCTION(3, 4);

static NSError *A2UpdateError(A2PluginUpdateError code, NSString *stableCode,
                              NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    return [NSError errorWithDomain:A2PluginUpdateErrorDomain
                               code:code
                           userInfo:@{
                               NSLocalizedDescriptionKey: message ?: @"插件更新失败",
                               A2PluginErrorCodeKey: stableCode ?: @"E_UPDATE",
                           }];
}

static NSString *A2UpdateSHA256(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

static NSString *A2UpdateNormalizedHash(NSString *hash) {
    if (![hash isKindOfClass:NSString.class]) return @"";
    NSString *value = [hash lowercaseString];
    if ([value hasPrefix:@"sha256:"]) value = [value substringFromIndex:7];
    if (value.length != 64) return @"";
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
                               @"0123456789abcdef"];
    for (NSUInteger i = 0; i < value.length; i++) {
        if (![allowed characterIsMember:[value characterAtIndex:i]]) return @"";
    }
    return value;
}

static BOOL A2UpdateSameHost(NSURL *a, NSURL *b) {
    return a.host.length > 0 && b.host.length > 0 &&
           [a.host caseInsensitiveCompare:b.host] == NSOrderedSame;
}

static BOOL A2UpdateIsHTTPSURL(NSURL *url) {
    return url != nil && [url.scheme.lowercaseString isEqualToString:@"https"] &&
           url.host.length > 0 && url.user.length == 0 && url.password.length == 0;
}

static NSURL *_Nullable A2UpdateHTTPSURL(id value) {
    if (![value isKindOfClass:NSString.class]) return nil;
    NSString *text = [(NSString *)value stringByTrimmingCharactersInSet:
                      NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSURL *url = [NSURL URLWithString:text];
    return A2UpdateIsHTTPSURL(url) ? url : nil;
}

#pragma mark - 清单条目

@interface A2PluginUpdateItem ()
@property (nonatomic, copy, readwrite) NSString *pluginId;
@property (nonatomic, copy, readwrite) NSString *version;
@property (nonatomic, copy, readwrite) NSURL *downloadURL;
@property (nonatomic, copy, readwrite) NSString *sha256;
@property (nonatomic, assign, readwrite) unsigned long long size;
@property (nonatomic, copy, readwrite, nullable) NSString *notes;
@property (nonatomic, copy, readwrite, nullable) NSString *minHostVersion;
@end

@implementation A2PluginUpdateItem
@end

#pragma mark - 清单

@interface A2PluginUpdateCatalog ()
@property (nonatomic, copy, readwrite) NSArray<A2PluginUpdateItem *> *items;
@end

@implementation A2PluginUpdateCatalog

+ (nullable instancetype)catalogWithData:(NSData *)data
                               sourceURL:(NSURL *)sourceURL
                                   error:(NSError **)error {
    if (data.length == 0 || data.length > kA2UpdateCatalogMaxBytes) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                   @"更新清单为空或超过 256 KB");
        }
        return nil;
    }
    if (!A2UpdateIsHTTPSURL(sourceURL)) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorSourceURL, @"E_UPDATE_SOURCE",
                                   @"更新源必须是 HTTPS URL");
        }
        return nil;
    }
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![json isKindOfClass:NSDictionary.class]) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                   @"更新清单不是 JSON 对象");
        }
        return nil;
    }
    NSDictionary *root = (NSDictionary *)json;
    NSNumber *schema = root[@"schemaVersion"];
    if (![schema isKindOfClass:NSNumber.class] || schema.integerValue != 1) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                   @"更新清单 schemaVersion 必须是 1");
        }
        return nil;
    }
    id pluginsValue = root[@"plugins"];
    if (![pluginsValue isKindOfClass:NSArray.class]) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                   @"更新清单 plugins 必须是数组");
        }
        return nil;
    }
    NSArray *plugins = (NSArray *)pluginsValue;
    if (plugins.count > kA2UpdateCatalogMaxItems) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                   @"更新清单最多 512 条");
        }
        return nil;
    }

    NSMutableArray<A2PluginUpdateItem *> *items = [NSMutableArray array];
    NSMutableSet<NSString *> *seenIds = [NSMutableSet set];
    for (id raw in plugins) {
        if (![raw isKindOfClass:NSDictionary.class]) {
            if (error) {
                *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                       @"更新清单条目必须是对象");
            }
            return nil;
        }
        NSDictionary *entry = (NSDictionary *)raw;
        NSString *pluginId = entry[@"id"];
        NSString *version = entry[@"version"];
        if (![pluginId isKindOfClass:NSString.class] || !A2PluginIsValidIdentifier(pluginId) ||
            ![version isKindOfClass:NSString.class] || !A2PluginIsValidVersion(version)) {
            if (error) {
                *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                       @"更新清单条目 id / version 不合法");
            }
            return nil;
        }
        if ([seenIds containsObject:pluginId]) {
            if (error) {
                *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                       @"更新清单里 id 重复：%@", pluginId);
            }
            return nil;
        }
        [seenIds addObject:pluginId];

        NSURL *downloadURL = A2UpdateHTTPSURL(entry[@"downloadURL"]);
        if (downloadURL == nil || !A2UpdateSameHost(downloadURL, sourceURL)) {
            if (error) {
                *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                       @"%@ 的下载地址必须是更新源同 host 的 HTTPS URL",
                                       pluginId);
            }
            return nil;
        }
        NSString *hash = A2UpdateNormalizedHash(entry[@"sha256"]);
        if (hash.length != 64) {
            if (error) {
                *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                       @"%@ 的 sha256 必须是 64 位小写 hex", pluginId);
            }
            return nil;
        }
        id sizeValue = entry[@"size"];
        if (![sizeValue isKindOfClass:NSNumber.class] ||
            [sizeValue doubleValue] <= 0 ||
            [sizeValue doubleValue] > (double)kA2UpdatePackageMaxBytes ||
            [sizeValue doubleValue] != (double)[sizeValue unsignedLongLongValue]) {
            if (error) {
                *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                       @"%@ 的 size 必须是 1..64 MB 的整数", pluginId);
            }
            return nil;
        }
        NSString *notes = entry[@"notes"];
        if (notes != nil && (![notes isKindOfClass:NSString.class] || notes.length > 4096)) {
            if (error) {
                *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                       @"%@ 的 notes 必须 ≤ 4096 字符", pluginId);
            }
            return nil;
        }
        NSString *minHost = entry[@"minHostVersion"];
        if (minHost != nil &&
            (![minHost isKindOfClass:NSString.class] || !A2PluginIsValidVersion(minHost))) {
            if (error) {
                *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                       @"%@ 的 minHostVersion 不合法", pluginId);
            }
            return nil;
        }

        A2PluginUpdateItem *item = [A2PluginUpdateItem new];
        item.pluginId = pluginId;
        item.version = version;
        item.downloadURL = downloadURL;
        item.sha256 = hash;
        item.size = [sizeValue unsignedLongLongValue];
        item.notes = notes;
        item.minHostVersion = minHost;
        [items addObject:item];
    }

    [items sortUsingComparator:^NSComparisonResult(A2PluginUpdateItem *a, A2PluginUpdateItem *b) {
        return [a.pluginId compare:b.pluginId];
    }];
    A2PluginUpdateCatalog *catalog = [A2PluginUpdateCatalog new];
    catalog.items = items;
    return catalog;
}

- (nullable A2PluginUpdateItem *)itemForPluginId:(NSString *)pluginId {
    if (pluginId.length == 0) return nil;
    for (A2PluginUpdateItem *item in self.items) {
        if ([item.pluginId isEqualToString:pluginId]) return item;
    }
    return nil;
}

@end

#pragma mark - 生产拉取器

static NSData *A2UpdateFetchOverHTTPS(NSURL *url, NSUInteger maxBytes, NSError **error) {
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    configuration.timeoutIntervalForRequest = 30;
    configuration.timeoutIntervalForResource = 45;
    configuration.HTTPCookieStorage = nil;
    configuration.URLCache = nil;
    configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = 30;
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;

    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSData *result = nil;
    __block NSError *fetchError = nil;
    NSURLSessionDataTask *task = [session dataTaskWithRequest:request
                                            completionHandler:^(NSData *data,
                                                                NSURLResponse *response,
                                                                NSError *transportError) {
        if (transportError != nil) {
            fetchError = transportError;
        } else if (![response isKindOfClass:NSHTTPURLResponse.class]) {
            fetchError = A2UpdateError(A2PluginUpdateErrorFetch, @"E_UPDATE_FETCH",
                                       @"更新源返回了非 HTTP 响应");
        } else {
            NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
            if (http.statusCode < 200 || http.statusCode >= 300) {
                fetchError = A2UpdateError(A2PluginUpdateErrorFetch, @"E_UPDATE_FETCH",
                                           @"更新源返回 HTTP %ld", (long)http.statusCode);
            } else if (![http.URL.scheme.lowercaseString isEqualToString:@"https"] ||
                       [http.URL.host caseInsensitiveCompare:url.host] != NSOrderedSame) {
                fetchError = A2UpdateError(A2PluginUpdateErrorFetch, @"E_UPDATE_FETCH",
                                           @"更新源重定向到了非预期地址");
            } else if (http.expectedContentLength > 0 &&
                       (unsigned long long)http.expectedContentLength > maxBytes) {
                fetchError = A2UpdateError(A2PluginUpdateErrorFetch, @"E_UPDATE_FETCH",
                                           @"响应超过允许的 %lu 字节", (unsigned long)maxBytes);
            } else if (data.length > maxBytes) {
                fetchError = A2UpdateError(A2PluginUpdateErrorFetch, @"E_UPDATE_FETCH",
                                           @"响应超过允许的 %lu 字节", (unsigned long)maxBytes);
            } else {
                result = [data copy] ?: [NSData data];
            }
        }
        dispatch_semaphore_signal(done);
    }];
    [task resume];
    long wait = dispatch_semaphore_wait(done,
                                        dispatch_time(DISPATCH_TIME_NOW, 45 * NSEC_PER_SEC));
    if (wait != 0) {
        [task cancel];
        fetchError = A2UpdateError(A2PluginUpdateErrorFetch, @"E_UPDATE_FETCH",
                                   @"更新源请求超时");
    }
    [session finishTasksAndInvalidate];
    if (fetchError != nil) {
        if (error) *error = fetchError;
        return nil;
    }
    return result;
}

#pragma mark - 服务

@interface A2PluginUpdateService ()
@property (nonatomic, strong) A2PluginRegistry *registry;
@property (nonatomic, strong) A2PluginInstaller *installer;
@end

@implementation A2PluginUpdateService

- (instancetype)initWithRegistry:(A2PluginRegistry *)registry
                       installer:(A2PluginInstaller *)installer {
    self = [super init];
    if (self) {
        _registry = registry;
        _installer = installer;
        _networkEnabled = NO;
        NSString *version = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"];
        _hostVersion = A2PluginIsValidVersion(version) ? [version copy] : @"0.1.0";
    }
    return self;
}

- (instancetype)init {
    return nil;
}

+ (nullable NSURL *)validatedSourceURLFromString:(NSString *)string
                                           error:(NSError **)error {
    if (![string isKindOfClass:NSString.class] || string.length == 0) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorSourceURL, @"E_UPDATE_SOURCE",
                                   @"更新源不能为空");
        }
        return nil;
    }
    NSURL *url = A2UpdateHTTPSURL(string);
    if (url == nil || url.path.length == 0 || [url.path isEqualToString:@"/"]) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorSourceURL, @"E_UPDATE_SOURCE",
                                   @"更新源必须是带路径的 HTTPS URL，且不能包含账号密码");
        }
        return nil;
    }
    return url;
}

- (nullable NSArray<A2PluginUpdateItem *> *)checkForUpdatesWithError:(NSError **)error {
    if (!self.networkEnabled) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorNetworkDisabled,
                                   @"E_NETWORK_DISABLED",
                                   @"插件更新联网未开启");
        }
        return nil;
    }
    if (!A2UpdateIsHTTPSURL(self.sourceURL)) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorSourceURL, @"E_UPDATE_SOURCE",
                                   @"还没有设置合法的 HTTPS 更新源");
        }
        return nil;
    }
    NSData *data = nil;
    if (self.fetcher != nil) {
        data = self.fetcher(self.sourceURL, kA2UpdateCatalogMaxBytes, error);
    } else {
        data = A2UpdateFetchOverHTTPS(self.sourceURL, kA2UpdateCatalogMaxBytes, error);
    }
    if (data == nil) {
        if (error != NULL) {
            NSError *original = *error;
            if (original != nil && ![original.domain isEqualToString:A2PluginUpdateErrorDomain]) {
                *error = A2UpdateError(A2PluginUpdateErrorFetch, @"E_UPDATE_FETCH",
                                       @"拉取更新清单失败：%@",
                                       original.localizedDescription ?: @"网络错误");
            }
        }
        return nil;
    }

    A2PluginUpdateCatalog *catalog =
        [A2PluginUpdateCatalog catalogWithData:data sourceURL:self.sourceURL error:error];
    if (catalog == nil) return nil;

    NSError *registryError = nil;
    if (![self.registry loadWithError:&registryError]) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                   @"读不到已安装插件注册表：%@",
                                   registryError.localizedDescription ?: @"未知原因");
        }
        return nil;
    }

    NSMutableArray<A2PluginUpdateItem *> *updates = [NSMutableArray array];
    for (A2PluginUpdateItem *item in catalog.items) {
        A2PluginRegistryEntry *entry = [self.registry entryForPluginId:item.pluginId];
        if (entry == nil) continue;               // 更新源不负责装新插件
        if (item.minHostVersion.length > 0 &&
            A2PluginCompareVersions(self.hostVersion, item.minHostVersion) < 0) {
            [A2Log log:@"[A2-PLUGIN-UPDATE] 跳过 %@ %@：需要宿主 ≥ %@（当前 %@）",
             item.pluginId, item.version, item.minHostVersion, self.hostVersion];
            continue;
        }
        if (A2PluginCompareVersions(item.version, entry.version) <= 0) continue;
        [updates addObject:item];
    }
    return updates;
}

- (nullable A2PluginInstallResult *)installUpdate:(A2PluginUpdateItem *)item
                                  launchChainGate:(nullable A2PluginLaunchChainGate)launchChainGate
                                            error:(NSError **)error {
    if (![item isKindOfClass:A2PluginUpdateItem.class]) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                   @"更新条目为空");
        }
        return nil;
    }
    if (!self.networkEnabled) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorNetworkDisabled,
                                   @"E_NETWORK_DISABLED",
                                   @"插件更新联网未开启");
        }
        return nil;
    }
    if (!A2UpdateIsHTTPSURL(self.sourceURL) ||
        !A2UpdateIsHTTPSURL(item.downloadURL) ||
        !A2UpdateSameHost(item.downloadURL, self.sourceURL)) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorSourceURL, @"E_UPDATE_SOURCE",
                                   @"下载地址与更新源不同源");
        }
        return nil;
    }
    NSString *hash = A2UpdateNormalizedHash(item.sha256);
    if (hash.length != 64 || item.size == 0 || item.size > kA2UpdatePackageMaxBytes) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                   @"更新条目的哈希 / 大小不合法");
        }
        return nil;
    }

    NSError *registryError = nil;
    if (![self.registry loadWithError:&registryError]) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                   @"读不到已安装插件注册表：%@",
                                   registryError.localizedDescription ?: @"未知原因");
        }
        return nil;
    }
    A2PluginRegistryEntry *entry = [self.registry entryForPluginId:item.pluginId];
    if (entry == nil) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                   @"%@ 没有安装，更新源不能装新插件", item.pluginId);
        }
        return nil;
    }
    if (A2PluginCompareVersions(item.version, entry.version) <= 0) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorNoUpdate, @"E_NO_UPDATE",
                                   @"%@ 已是 %@（清单 %@），无需更新",
                                   item.pluginId, entry.version, item.version);
        }
        return nil;
    }

    NSError *fetchError = nil;
    NSData *package = nil;
    if (self.fetcher != nil) {
        package = self.fetcher(item.downloadURL, (NSUInteger)item.size, &fetchError);
    } else {
        package = A2UpdateFetchOverHTTPS(item.downloadURL, (NSUInteger)item.size, &fetchError);
    }
    if (package == nil) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorFetch, @"E_UPDATE_FETCH",
                                   @"下载 %@ 失败：%@", item.pluginId,
                                   fetchError.localizedDescription ?: @"网络错误");
        }
        return nil;
    }
    if ((unsigned long long)package.length != item.size) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorSizeMismatch, @"E_UPDATE_SIZE",
                                   @"%@ 包大小不符：清单 %llu，实际 %lu",
                                   item.pluginId, item.size, (unsigned long)package.length);
        }
        return nil;
    }
    NSString *actualHash = A2UpdateSHA256(package);
    if (![actualHash isEqualToString:hash]) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorHashMismatch, @"E_UPDATE_HASH",
                                   @"%@ 的 SHA-256 不匹配", item.pluginId);
        }
        return nil;
    }

    NSError *sourceError = nil;
    A2PluginInstallSource *source =
        [A2PluginInstallSource sourceWithKind:@"url"
                                       detail:item.downloadURL.host ?: self.sourceURL.host
                                        error:&sourceError];
    if (source == nil) {
        if (error) *error = sourceError;
        return nil;
    }

    NSString *directory = [NSTemporaryDirectory() stringByAppendingPathComponent:@"A2PluginUpdates"];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    NSString *path = [directory stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"%@-%@-%@.air2plugin",
                       item.pluginId, item.version, NSUUID.UUID.UUIDString]];
    NSError *writeError = nil;
    if (![package writeToFile:path options:NSDataWritingAtomic error:&writeError]) {
        if (error) {
            *error = A2UpdateError(A2PluginUpdateErrorFetch, @"E_UPDATE_FETCH",
                                   @"写下载临时文件失败：%@",
                                   writeError.localizedDescription ?: @"未知原因");
        }
        return nil;
    }

    A2PluginInstallResult *result = nil;
    @try {
        // 清单里的 id / 版本是用户看到的承诺；安装器会按包内 manifest 装，
        // 所以先只读 zip 根 manifest 核对一次，防止「清单写 A 1.2、包里其实是 B 9.9」。
        A2ZipReader *reader = [[A2ZipReader alloc] initWithPath:path];
        A2ZipEntryInfo *manifestInfo = nil;
        for (A2ZipEntryInfo *info in reader.entryInfos) {
            if ([info.name isEqualToString:@"manifest.json"]) {
                manifestInfo = info;
                break;
            }
        }
        if (reader == nil || reader.hasDuplicateEntryNames ||
            reader.hasUnsupportedFeatures || manifestInfo == nil ||
            manifestInfo.uncompressedSize > 1024 * 1024) {
            if (error) {
                *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                       @"%@ 的更新包结构不合法", item.pluginId);
            }
            return nil;
        }
        NSData *manifestData = [reader dataForEntry:@"manifest.json"];
        NSError *manifestError = nil;
        A2PluginManifest *downloadedManifest =
            [A2PluginManifest manifestWithData:manifestData
                                        limits:self.installer.limits
                                         error:&manifestError];
        if (downloadedManifest == nil ||
            ![downloadedManifest.pluginId isEqualToString:item.pluginId] ||
            ![downloadedManifest.version isEqualToString:item.version]) {
            if (error) {
                *error = A2UpdateError(A2PluginUpdateErrorManifest, @"E_UPDATE_MANIFEST",
                                       @"%@ 的更新包 manifest 与清单不一致（包内 %@ %@）",
                                       item.pluginId,
                                       downloadedManifest.pluginId ?: @"?",
                                       downloadedManifest.version ?: @"?");
            }
            return nil;
        }

        NSError *installError = nil;
        result = [self.installer installPackageAtURL:[NSURL fileURLWithPath:path]
                                             source:source
                                   launchChainGate:launchChainGate
                                              error:&installError];
        if (result == nil && error) *error = installError;
    } @finally {
        [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
    }
    if (result != nil) {
        [A2Log criterion:@"[A2-PLUGIN-UPDATE] 已更新 %@ → %@（包 SHA-256 %@）",
         item.pluginId, item.version, [hash substringToIndex:MIN((NSUInteger)12, hash.length)]];
    }
    return result;
}

@end
