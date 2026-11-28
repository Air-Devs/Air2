//
//  A2PluginUpdateService.h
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
//  ★P3b 插件更新源（最小可用）★
//
//  边界（不扩成市场 / 不碰远程页面）：
//    · 只拉一个**用户显式填写**的 HTTPS 清单；默认联网开关关闭；
//    · 清单只提供「id / 新版本 / 下载直链 / SHA-256 / 字节数」；
//    · 下载后先在内存里校验长度与 SHA-256，再落临时文件交给现有安装器；
//    · 安装器负责版本规则、暂存、原子换目录、保留上一版；失败不碰已装版本；
//    · 下载 URL 必须与清单同 host（防清单被替换后把包指向任意站点）；
//    · **不做签名**：插件系统 v3 已取消签名信任根（ADR-024），这里不伪造一个没有
//      密钥管理的“签名校验”。HTTPS 固定源 + 强制 SHA-256 + 安装器完整性校验是当前边界。
//

#import <Foundation/Foundation.h>

#import "A2PluginInstaller.h"

NS_ASSUME_NONNULL_BEGIN

extern NSString *const A2PluginUpdateErrorDomain;

typedef NS_ENUM(NSInteger, A2PluginUpdateError) {
    /// 用户没有打开联网开关。
    A2PluginUpdateErrorNetworkDisabled = 1,
    /// 更新源不是合法 HTTPS URL。
    A2PluginUpdateErrorSourceURL,
    /// 拉清单 / 下载包失败。
    A2PluginUpdateErrorFetch,
    /// 清单 JSON 结构 / 字段不合法。
    A2PluginUpdateErrorManifest,
    /// 清单里的包大小与实际不符。
    A2PluginUpdateErrorSizeMismatch,
    /// SHA-256 不匹配。
    A2PluginUpdateErrorHashMismatch,
    /// 已经是最新版（重复点击 / 幂等）。
    A2PluginUpdateErrorNoUpdate,
};

/// 拉取器注入点：返回数据，超过 maxBytes 必须报错。
/// 生产默认走 NSURLSession（HTTPS only）；单测注入本地数据，不碰网络。
typedef NSData *_Nullable (^A2PluginUpdateFetcher)(NSURL *url,
                                                   NSUInteger maxBytes,
                                                   NSError **error);

/// 清单里的一条可用更新。
@interface A2PluginUpdateItem : NSObject

@property (nonatomic, copy, readonly) NSString *pluginId;
@property (nonatomic, copy, readonly) NSString *version;
@property (nonatomic, copy, readonly) NSURL *downloadURL;
@property (nonatomic, copy, readonly) NSString *sha256;
@property (nonatomic, assign, readonly) unsigned long long size;
@property (nonatomic, copy, readonly, nullable) NSString *notes;
@property (nonatomic, copy, readonly, nullable) NSString *minHostVersion;

@end

/// 清单解析结果（纯数据，不联网）。
@interface A2PluginUpdateCatalog : NSObject

/// 按 pluginId 升序；同 id 重复直接整份拒收。
@property (nonatomic, copy, readonly) NSArray<A2PluginUpdateItem *> *items;

/// 解析 + 校验清单。`sourceURL` 只用于 host 绑定与错误提示。
+ (nullable instancetype)catalogWithData:(NSData *)data
                               sourceURL:(NSURL *)sourceURL
                                   error:(NSError **)error;

- (nullable A2PluginUpdateItem *)itemForPluginId:(NSString *)pluginId;

@end

@interface A2PluginUpdateService : NSObject

- (instancetype)initWithRegistry:(A2PluginRegistry *)registry
                       installer:(A2PluginInstaller *)installer NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

/// 默认 **NO**。关闭时 `checkForUpdatesWithError:` / `installUpdate:` 都以
/// `A2PluginUpdateErrorNetworkDisabled` 失败，绝不会偷偷发请求。
@property (nonatomic, assign, getter=isNetworkEnabled) BOOL networkEnabled;

/// 用户填写的 HTTPS 清单地址；未设置时检查更新报 `A2PluginUpdateErrorSourceURL`。
@property (nonatomic, copy, nullable) NSURL *sourceURL;

/// 宿主版本（用于清单 `minHostVersion` 过滤）；默认取 Info.plist，非法则 0.1.0。
@property (nonatomic, copy) NSString *hostVersion;

/// 生产环境留 nil；单测注入。
@property (nonatomic, copy, nullable) A2PluginUpdateFetcher fetcher;

/// 检查可用更新。**同步阻塞**，调用方必须在后台队列调用。
/// 返回每个已装插件最多一条（版本高于已装的），按 pluginId 升序；无更新返回空数组。
- (nullable NSArray<A2PluginUpdateItem *> *)checkForUpdatesWithError:(NSError **)error;

/// 下载 + 校验 + 调用现有安装器。`launchChainGate` 会原样传给安装器。
/// 失败时临时文件被删除；安装器保证注册表指向的旧版本仍然可用。
/// 已是同版本或更高版本 ⇒ `A2PluginUpdateErrorNoUpdate`（幂等，不改磁盘）。
- (nullable A2PluginInstallResult *)installUpdate:(A2PluginUpdateItem *)item
                                  launchChainGate:(nullable A2PluginLaunchChainGate)launchChainGate
                                            error:(NSError **)error;

/// 把用户输入规范成 HTTPS URL；非 HTTPS / 无 host / 带账号信息 ⇒ nil + 错误。
+ (nullable NSURL *)validatedSourceURLFromString:(NSString *)string
                                           error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
