//
//  A2PluginPageResource.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2PluginPageResource.h"

#import "A2PluginManifest.h"

NSString *const A2PluginPageResourceErrorDomain = @"A2PluginPageResourceErrorDomain";

static NSError *A2PageResourceError(A2PluginPageResourceError code, NSString *reason) {
    return [NSError errorWithDomain:A2PluginPageResourceErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: reason}];
}

static BOOL A2PagePathHasHiddenComponent(NSString *path) {
    for (NSString *component in [path componentsSeparatedByString:@"/"]) {
        if ([component hasPrefix:@"."]) return YES;
    }
    return NO;
}

@implementation A2PluginPageResourceResolver

- (instancetype)init {
    // 与头文件的 NS_UNAVAILABLE 对应：没有插件根目录的解析器没有意义。
    return nil;
}

- (instancetype)initWithPluginRootDirectory:(NSString *)pluginRootDirectory {
    self = [super init];
    if (self) {
        _pluginRootDirectory = [pluginRootDirectory copy];
    }
    return self;
}

+ (NSString *)relativePathForDecodedPath:(NSString *)path error:(NSError **)error {
    if (![path isKindOfClass:NSString.class] || path.length == 0) {
        if (error) *error = A2PageResourceError(A2PluginPageResourceErrorUnsafePath,
                                                @"页面资源路径为空");
        return nil;
    }

    // 这里是「包内相对路径」入口：绝对路径直接拒。URL 入口会先剥掉协议要求的
    // 那一个前导 `/`，再走到这里 —— 不能让 `fileURLForRelativePath:@"/html/…"`
    // 借 URL 的规矩混进来。
    NSString *relative = path;
    if ([relative hasPrefix:@"/"] || relative.length == 0) {
        if (error) *error = A2PageResourceError(A2PluginPageResourceErrorUnsafePath,
                                                @"页面资源路径必须是包内相对路径");
        return nil;
    }

    // 先走安装期同一套包内路径规则：`..`、绝对路径、反斜杠、盘符、控制字符、
    // 字符集外（`: ? # %` 等）一次全拒。然后再加页面自己的 html/ 前缀与隐藏段约束。
    if (A2PluginInspectPackagePath(relative, 255) != A2PluginPathVerdictOK) {
        if (error) *error = A2PageResourceError(A2PluginPageResourceErrorUnsafePath,
                                                @"页面资源路径越界或含非法字符");
        return nil;
    }
    if (![relative hasPrefix:@"html/"]) {
        if (error) *error = A2PageResourceError(A2PluginPageResourceErrorUnsafePath,
                                                @"页面资源只能来自插件包内 html/ 目录");
        return nil;
    }
    if ([relative rangeOfString:@"//"].location != NSNotFound ||
        A2PagePathHasHiddenComponent(relative)) {
        if (error) *error = A2PageResourceError(A2PluginPageResourceErrorUnsafePath,
                                                @"页面资源路径包含空段或隐藏文件");
        return nil;
    }
    return relative;
}

+ (nullable NSString *)relativePathForRequestURL:(NSURL *)url
                                        pluginId:(NSString *)pluginId
                                           error:(NSError **)error {
    if (![url isKindOfClass:NSURL.class] || pluginId.length == 0) {
        if (error) *error = A2PageResourceError(A2PluginPageResourceErrorWrongURL,
                                                @"页面资源 URL 或插件 id 为空");
        return nil;
    }
    NSURLComponents *components = [NSURLComponents componentsWithURL:url
                                              resolvingAgainstBaseURL:NO];
    if (![components.scheme.lowercaseString isEqualToString:@"air2plugin"] ||
        ![components.host isEqualToString:pluginId] ||
        components.port != nil || components.user.length > 0 || components.password.length > 0) {
        if (error) *error = A2PageResourceError(A2PluginPageResourceErrorWrongURL,
                                                @"页面资源 URL 不属于这个插件的 air2plugin:// 源");
        return nil;
    }

    // percentEncodedPath 保留 `%2e%2e` 这样的原始编码；先解码再按段判定，
    // 避免「编码后的 .. 被 NSURL 规范化掉」这种绕过。
    NSString *encodedPath = components.percentEncodedPath;
    NSString *decodedPath = [encodedPath stringByRemovingPercentEncoding];
    if (decodedPath.length == 0) {
        if (error) *error = A2PageResourceError(A2PluginPageResourceErrorUnsafePath,
                                                @"页面资源 URL 没有路径");
        return nil;
    }
    // URL 的 path 必然以 `/` 开头；只剥这一个，剥完再出现 `/` 就是空段。
    if (![decodedPath hasPrefix:@"/"]) {
        if (error) *error = A2PageResourceError(A2PluginPageResourceErrorUnsafePath,
                                                @"页面资源 URL 路径不合法");
        return nil;
    }
    NSString *relative = [decodedPath substringFromIndex:1];
    return [self relativePathForDecodedPath:relative error:error];
}

- (nullable NSURL *)fileURLForRelativePath:(NSString *)relativePath
                                     error:(NSError **)error {
    if (self.pluginRootDirectory.length == 0) {
        if (error) *error = A2PageResourceError(A2PluginPageResourceErrorNotFound,
                                                @"插件目录为空");
        return nil;
    }
    NSString *safeRelative = [A2PluginPageResourceResolver relativePathForDecodedPath:relativePath
                                                                                error:error];
    if (!safeRelative) return nil;

    NSString *root = [self.pluginRootDirectory stringByResolvingSymlinksInPath];
    NSString *candidate = [root stringByAppendingPathComponent:safeRelative];
    NSString *resolved = [candidate stringByResolvingSymlinksInPath];
    NSString *allowedPrefix = [root stringByAppendingString:@"/"];
    if (![resolved hasPrefix:allowedPrefix]) {
        if (error) *error = A2PageResourceError(A2PluginPageResourceErrorUnsafePath,
                                                @"页面资源解析后跑出了插件目录");
        return nil;
    }

    NSNumber *isRegularFile = nil;
    NSURL *fileURL = [NSURL fileURLWithPath:resolved];
    NSError *resourceError = nil;
    if (![fileURL getResourceValue:&isRegularFile
                            forKey:NSURLIsRegularFileKey
                             error:&resourceError] ||
        !isRegularFile.boolValue) {
        if (error) {
            *error = A2PageResourceError(A2PluginPageResourceErrorNotFound,
                                         resourceError.localizedDescription
                                             ?: @"页面资源不存在或不是普通文件");
        }
        return nil;
    }
    return fileURL;
}

- (nullable NSURL *)fileURLForRequestURL:(NSURL *)url
                                pluginId:(NSString *)pluginId
                                   error:(NSError **)error {
    NSString *relative = [A2PluginPageResourceResolver relativePathForRequestURL:url
                                                                        pluginId:pluginId
                                                                           error:error];
    if (!relative) return nil;
    return [self fileURLForRelativePath:relative error:error];
}

+ (NSString *)mimeTypeForPathExtension:(NSString *)pathExtension {
    static NSDictionary<NSString *, NSString *> *types = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        types = @{
            @"html": @"text/html; charset=utf-8",
            @"htm": @"text/html; charset=utf-8",
            @"css": @"text/css; charset=utf-8",
            @"js": @"application/javascript; charset=utf-8",
            @"mjs": @"application/javascript; charset=utf-8",
            @"json": @"application/json; charset=utf-8",
            @"txt": @"text/plain; charset=utf-8",
            @"md": @"text/markdown; charset=utf-8",
            @"xml": @"application/xml; charset=utf-8",
            @"svg": @"image/svg+xml",
            @"png": @"image/png",
            @"jpg": @"image/jpeg",
            @"jpeg": @"image/jpeg",
            @"gif": @"image/gif",
            @"webp": @"image/webp",
            @"ico": @"image/x-icon",
            @"woff": @"font/woff",
            @"woff2": @"font/woff2",
            @"ttf": @"font/ttf",
            @"otf": @"font/otf",
            @"mp3": @"audio/mpeg",
            @"wav": @"audio/wav",
            @"mp4": @"video/mp4",
        };
    });
    NSString *type = types[pathExtension.lowercaseString];
    return type ?: @"application/octet-stream";
}

@end
