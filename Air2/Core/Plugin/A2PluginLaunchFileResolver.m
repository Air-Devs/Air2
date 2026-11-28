//
//  A2PluginLaunchFileResolver.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2PluginLaunchFileResolver.h"

#import <CommonCrypto/CommonDigest.h>

NSString *const A2PluginLaunchFileErrorDomain = @"dev.airdevs.air2.plugin.launch.file";

static NSError *A2LaunchFileError(A2PluginLaunchFileError code, NSString *message) {
    return [NSError errorWithDomain:A2PluginLaunchFileErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"启动参数文件校验失败"}];
}

@implementation A2PluginLaunchFileResolver

+ (BOOL)isSafeScopedPath:(NSString *)scopedPath {
    if (![scopedPath isKindOfClass:NSString.class] || scopedPath.length == 0) return NO;
    NSString *relative = nil;
    if ([scopedPath hasPrefix:@"plugin:"]) {
        relative = [scopedPath substringFromIndex:7];
    } else if ([scopedPath hasPrefix:@"game:"]) {
        relative = [scopedPath substringFromIndex:5];
    } else {
        return NO;
    }
    if (relative.length == 0 || relative.length > 255) return NO;
    if ([relative hasPrefix:@"/"] || [relative containsString:@"\\"]) return NO;
    if ([relative containsString:@"\0"]) return NO;
    if ([relative rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound) return NO;
    for (NSString *component in [relative componentsSeparatedByString:@"/"]) {
        if (component.length == 0 || [component isEqualToString:@"."] ||
            [component isEqualToString:@".."]) {
            return NO;
        }
    }
    return YES;
}

+ (NSString *)sha256HexOfFile:(NSString *)path {
    if (path.length == 0) return nil;
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
    if (handle == nil) return nil;
    CC_SHA256_CTX context;
    CC_SHA256_Init(&context);
    while (YES) {
        @autoreleasepool {
            NSData *chunk = nil;
            @try {
                chunk = [handle readDataOfLength:256 * 1024];
            } @catch (NSException *exception) {
                (void)exception;
                [handle closeFile];
                return nil;
            }
            if (chunk.length == 0) break;
            CC_SHA256_Update(&context, chunk.bytes, (CC_LONG)chunk.length);
        }
    }
    [handle closeFile];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &context);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int index = 0; index < CC_SHA256_DIGEST_LENGTH; index++) {
        [hex appendFormat:@"%02x", digest[index]];
    }
    return hex;
}

+ (BOOL)path:(NSString *)path isInsideRoot:(NSString *)root {
    if (path.length == 0 || root.length == 0) return NO;
    NSString *resolvedRoot = [root stringByResolvingSymlinksInPath];
    NSString *resolvedPath = [path stringByResolvingSymlinksInPath];
    NSString *prefix = [resolvedRoot hasSuffix:@"/"] ? resolvedRoot
                                                     : [resolvedRoot stringByAppendingString:@"/"];
    return [resolvedPath hasPrefix:prefix] && resolvedPath.length > prefix.length;
}

+ (nullable NSDictionary<NSString *, id> *)resolveScopedPath:(NSString *)scopedPath
                                                  pluginRoot:(NSString *)pluginRoot
                                                     gameDir:(NSString *)gameDir
                                                    manifest:(A2PluginManifest *)manifest
                                              expectedSHA256:(NSString *)expectedSHA256
                                                expectedSize:(NSNumber *)expectedSize
                                          allowedExtensions:(NSArray<NSString *> *)allowedExtensions
                                                   maxBytes:(unsigned long long)maxBytes
                                                      error:(NSError **)error {
    if (![self isSafeScopedPath:scopedPath]) {
        if (error) *error = A2LaunchFileError(A2PluginLaunchFileErrorPath,
                                               @"路径必须是 plugin: 或 game: 下的包内相对路径，且不含 .. / 反斜杠 / 绝对路径");
        return nil;
    }

    BOOL isPlugin = [scopedPath hasPrefix:@"plugin:"];
    NSString *relative = isPlugin ? [scopedPath substringFromIndex:7]
                                  : [scopedPath substringFromIndex:5];
    NSString *root = isPlugin ? pluginRoot : gameDir;
    if (root.length == 0) {
        if (error) *error = A2LaunchFileError(A2PluginLaunchFileErrorPath,
                                               isPlugin ? @"插件目录不存在" : @"游戏目录不存在");
        return nil;
    }

    NSString *extension = relative.pathExtension.lowercaseString;
    if (extension.length == 0 || ![allowedExtensions containsObject:extension]) {
        if (error) *error = A2LaunchFileError(A2PluginLaunchFileErrorExtension,
                                               @"文件扩展名不在允许列表内");
        return nil;
    }

    NSString *absolute = [root stringByAppendingPathComponent:relative];
    if (![self path:absolute isInsideRoot:root]) {
        if (error) *error = A2LaunchFileError(A2PluginLaunchFileErrorPath,
                                               @"解析后的路径逃出允许根目录（符号链接 / traversal）");
        return nil;
    }

    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:absolute error:nil];
    if (attributes == nil || ![attributes[NSFileType] isEqualToString:NSFileTypeRegular]) {
        if (error) *error = A2LaunchFileError(A2PluginLaunchFileErrorIO,
                                               @"文件不存在或不是普通文件");
        return nil;
    }
    unsigned long long size = [attributes[NSFileSize] unsignedLongLongValue];
    if (size == 0 || size > maxBytes) {
        if (error) *error = A2LaunchFileError(A2PluginLaunchFileErrorSize,
                                               [NSString stringWithFormat:@"文件大小 %llu 超出允许范围（1～%llu）",
                                                size, maxBytes]);
        return nil;
    }

    NSString *manifestSHA = nil;
    if (isPlugin) {
        if (manifest == nil) {
            if (error) *error = A2LaunchFileError(A2PluginLaunchFileErrorManifest,
                                                   @"插件 manifest 不可用");
            return nil;
        }
        A2PluginFileEntry *entry = nil;
        for (A2PluginFileEntry *candidate in manifest.files) {
            if ([candidate.path isEqualToString:relative]) {
                entry = candidate;
                break;
            }
        }
        if (entry == nil) {
            if (error) *error = A2LaunchFileError(A2PluginLaunchFileErrorManifest,
                                                   @"文件不在 manifest.files 清单内");
            return nil;
        }
        if (entry.size != size) {
            if (error) *error = A2LaunchFileError(A2PluginLaunchFileErrorSize,
                                                   @"文件字节数与 manifest.files 声明不一致");
            return nil;
        }
        manifestSHA = entry.sha256.lowercaseString;
        if (expectedSize != nil && expectedSize.unsignedLongLongValue != size) {
            if (error) *error = A2LaunchFileError(A2PluginLaunchFileErrorSize,
                                                   @"文件字节数与插件暂存快照不一致");
            return nil;
        }
    } else if (expectedSize != nil && expectedSize.unsignedLongLongValue != size) {
        if (error) *error = A2LaunchFileError(A2PluginLaunchFileErrorSize,
                                               @"文件字节数与插件暂存快照不一致");
        return nil;
    }

    NSString *actualSHA = nil;
    if (isPlugin || expectedSHA256.length > 0) {
        actualSHA = [self sha256HexOfFile:absolute];
        if (actualSHA.length == 0) {
            if (error) *error = A2LaunchFileError(A2PluginLaunchFileErrorIO,
                                                   @"文件哈希读不出来");
            return nil;
        }
        if (isPlugin && ![actualSHA isEqualToString:manifestSHA]) {
            if (error) *error = A2LaunchFileError(A2PluginLaunchFileErrorHash,
                                                   @"文件 SHA-256 与 manifest.files 不一致");
            return nil;
        }
        if (expectedSHA256.length > 0 &&
            ![actualSHA isEqualToString:expectedSHA256.lowercaseString]) {
            if (error) *error = A2LaunchFileError(A2PluginLaunchFileErrorHash,
                                                   @"文件 SHA-256 与插件暂存快照不一致");
            return nil;
        }
    }

    return @{
        @"scope": isPlugin ? @"plugin" : @"game",
        @"path": relative,
        @"resolvedPath": absolute,
        @"sha256": actualSHA ?: @"",
        @"size": @(size),
    };
}

@end
