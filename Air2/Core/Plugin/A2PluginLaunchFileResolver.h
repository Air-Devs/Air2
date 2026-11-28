//
//  A2PluginLaunchFileResolver.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  P3c-3：agent / classpath 的唯一文件校验入口。
//
//  只接受两类 scope：
//    · `plugin:assets/x.jar` —— 必须在插件包的 `manifest.files` 里，大小与 SHA-256 逐项核对；
//    · `game:mods/x.jar`     —— 必须在游戏目录内，扩展名与大小受限（游戏文件没有 manifest 哈希）。
//
//  拒绝：绝对路径、反斜杠、`..`、空段、符号链接逃逸、缺失文件、目录、超限、哈希不符。
//  本类不执行代码、不碰 UI；渲染 / 启动链都只消费它返回的已解析绝对路径。
//

#import <Foundation/Foundation.h>

#import "A2PluginManifest.h"

NS_ASSUME_NONNULL_BEGIN

extern NSString *const A2PluginLaunchFileErrorDomain;

typedef NS_ENUM(NSInteger, A2PluginLaunchFileError) {
    A2PluginLaunchFileErrorPath = 1,
    A2PluginLaunchFileErrorManifest,
    A2PluginLaunchFileErrorHash,
    A2PluginLaunchFileErrorIO,
    A2PluginLaunchFileErrorSize,
    A2PluginLaunchFileErrorExtension,
};

@interface A2PluginLaunchFileResolver : NSObject

/// `plugin:` / `game:` 前缀 + 包内相对路径的安全检查（不碰磁盘）。
+ (BOOL)isSafeScopedPath:(NSString *)scopedPath;

/// 解析并校验一个文件。
/// @param scopedPath `plugin:...` 或 `game:...`
/// @param allowedExtensions 小写扩展名数组（如 `@[@"jar"]` / `@[@"png",@"jpg"]`）
/// @param expectedSHA256 状态快照里记录的哈希（可空；plugin scope 必须与 manifest 一致）
/// @param expectedSize 状态快照里记录的字节数（可空）
/// @return 成功：`{ scope, path, resolvedPath, sha256, size }`；失败：nil + error
+ (nullable NSDictionary<NSString *, id> *)resolveScopedPath:(NSString *)scopedPath
                                                  pluginRoot:(nullable NSString *)pluginRoot
                                                     gameDir:(nullable NSString *)gameDir
                                                    manifest:(nullable A2PluginManifest *)manifest
                                              expectedSHA256:(nullable NSString *)expectedSHA256
                                                expectedSize:(nullable NSNumber *)expectedSize
                                          allowedExtensions:(NSArray<NSString *> *)allowedExtensions
                                                   maxBytes:(unsigned long long)maxBytes
                                                      error:(NSError **)error;

/// 流式 SHA-256（64 位小写 hex）；读不出来返回 nil。
+ (nullable NSString *)sha256HexOfFile:(NSString *)path;

@end

NS_ASSUME_NONNULL_END
