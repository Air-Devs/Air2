//
//  A2PluginPageResource.h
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
//  内置 HTML 页面的只读资源解析器（Step 8）。
//
//  ## 只回答一个问题
//
//    「`air2plugin://<pluginId>/html/...` 这个 URL 能不能落到这个插件目录的 html/ 下？」
//
//  它不读字节、不碰 WebKit —— 这样路径穿越 / 隐藏文件 / 符号链接这些判定可以在
//  没有 UIKit / WebKit 的机器上用普通单测跑（scheme handler 只是它的调用方）。
//
//  ## 固定根
//
//  URL 的 path 是**相对插件根目录**的路径，但只允许 `html/` 前缀：
//    air2plugin://top.example.help/html/index.html  →  <pluginRoot>/html/index.html
//    air2plugin://top.example.help/html/style.css   →  <pluginRoot>/html/style.css
//
//  任何 `..`（包括 `%2e%2e`）、反斜杠、绝对路径、盘符、控制字符、隐藏段、
//  以及解析后不在 `<pluginRoot>/html/` 下的符号链接目标，一律拒绝。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString *const A2PluginPageResourceErrorDomain;

typedef NS_ENUM(NSInteger, A2PluginPageResourceError) {
    /// URL 不是 `air2plugin://<pluginId>/...`，或 host 不是当前插件。
    A2PluginPageResourceErrorWrongURL = 1,
    /// 路径穿越 / 非法字符 / 不在 html/ 下。
    A2PluginPageResourceErrorUnsafePath,
    /// 目标不存在、不是普通文件，或解析后跑出了 html/。
    A2PluginPageResourceErrorNotFound,
};

@interface A2PluginPageResourceResolver : NSObject

/// @param pluginRootDirectory 已安装版本的根目录（含 manifest.json 与 html/）。
- (instancetype)initWithPluginRootDirectory:(NSString *)pluginRootDirectory
    NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, copy, readonly) NSString *pluginRootDirectory;

/// 把 URL 的 path 解成安全的包内相对路径；不安全返回 nil 并给出原因。
/// 单独暴露是为了单测能直接喂 `html/../secret`、`%2e%2e` 这类字符串。
+ (nullable NSString *)relativePathForRequestURL:(NSURL *)url
                                        pluginId:(NSString *)pluginId
                                           error:(NSError **)error;

/// 同上，但只处理已经解出来的路径字符串（scheme handler 不走这条捷径，测试会）。
+ (nullable NSString *)relativePathForDecodedPath:(NSString *)path
                                            error:(NSError **)error;

/// 解析成磁盘文件 URL。只读；不是普通文件 / 越出 html/ 都返回 nil。
- (nullable NSURL *)fileURLForRelativePath:(NSString *)relativePath
                                     error:(NSError **)error;

/// 完整入口：scheme + host + path 三道都过才返回文件 URL。
- (nullable NSURL *)fileURLForRequestURL:(NSURL *)url
                                pluginId:(NSString *)pluginId
                                   error:(NSError **)error;

/// 扩展名 → MIME。未知扩展名返回 `application/octet-stream`（响应还会带 nosniff）。
+ (NSString *)mimeTypeForPathExtension:(NSString *)pathExtension;

@end

NS_ASSUME_NONNULL_END
