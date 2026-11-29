//
//  A2PluginJSRuntime.m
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
//  见头文件。这里只写 JSCore 相关的实现与边界：
//    · 所有 JSValue / JSContext 只在 `queue` 上创建和使用；
//    · 能力面（air2.*）在 bootstrap 里一次构造并冻结；
//    · eval / Function 构造器 / WebAssembly / fetch / require / DOM 在 entry 执行前删除；
//    · 回调异常与超时都被 @try / watchdog 隔离，回调失败不冒泡到宿主。
//

#import "A2PluginJSRuntime.h"

#import "A2PluginLaunchFileResolver.h"
#import "A2ZipReader.h"

#include <zlib.h>

#if __has_include(<JavaScriptCore/JavaScriptCore.h>)
#import <JavaScriptCore/JavaScriptCore.h>
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#import <dlfcn.h>
#include <stdbool.h>
#define A2_PLUGIN_HAS_JSCORE 1
#else
#define A2_PLUGIN_HAS_JSCORE 0
#endif

NSString *const A2PluginJSRuntimeErrorDomain = @"dev.airdevs.air2.plugin.js";

/// 入口脚本的上限：32 MB 是单文件上限，但脚本再大就不应该在启动路径上解释执行。
static const NSUInteger kA2PluginJSEntryMaxBytes = 8 * 1024 * 1024;

/// 回调返回值上限（PLUGIN-API 6.3：单个回调返回值 ≤ 1 MB）。
static const NSUInteger kA2PluginJSResultMaxBytes = 1024 * 1024;

/// 存储上限（PLUGIN-SECURITY 5.5 / 7：单键 ≤ 64 KB，总量 ≤ 1 MB）。
static const NSUInteger kA2PluginJSStorageKeyMaxBytes = 64 * 1024;
static const NSUInteger kA2PluginJSStorageTotalMaxBytes = 1024 * 1024;

/// 连续异常 / 预算违规的停用阈值（PLUGIN-API 6.1 / 6.2）。
static const NSUInteger kA2PluginJSFailureThreshold = 3;
static const NSUInteger kA2PluginJSBudgetThreshold = 30;

/// 启动参数写入上限（PLUGIN-API 5 / PLUGIN-SECURITY 5.5）。
static const NSUInteger kA2PluginJSLaunchPropertyValueMaxBytes = 2 * 1024;
static const NSUInteger kA2PluginJSLaunchPropertyMaxCount = 64;
static const NSUInteger kA2PluginJSLaunchArgsMaxCount = 64;
static const NSUInteger kA2PluginJSLaunchArgMaxBytes = 2 * 1024;
static const NSUInteger kA2PluginJSLaunchTotalMaxBytes = 16 * 1024;
static const NSUInteger kA2PluginJSLaunchAdvancedArgMaxBytes = 1024;
static const NSUInteger kA2PluginJSLaunchAdvancedMaxCount = 16;
static const NSUInteger kA2PluginJSLaunchAgentMaxCount = 8;
static const NSUInteger kA2PluginJSLaunchAgentOptionsMaxBytes = 256;
static const NSUInteger kA2PluginJSLaunchClassPathMaxCount = 32;
static const unsigned long long kA2PluginJSLaunchFileMaxBytes = 32ULL * 1024ULL * 1024ULL;
static const NSUInteger kA2PluginJSToastMaxBytes = 512;

/// 入口脚本自身也必须有硬时限：顶层死循环同样不能卡住宿主队列。
/// 实测 JavaScriptCore 的看门狗在首次使用且时限取 5s 时偶尔会拖到 ~23s；
/// 2s 档在连续压测中稳定命中，因此入口取 2s（正常 entry 远低于此）。
static const double kA2PluginJSEntryTimeoutMS = 2000.0;
static const double kA2PluginJSBootstrapTimeoutMS = 1000.0;

/// P4 文件 / 归档上限（PLUGIN-SECURITY 2.2 / PLUGIN-AUTHORING 8）。
static const unsigned long long kA2PluginJSFileReadMaxBytes = 8ULL * 1024ULL * 1024ULL;
static const unsigned long long kA2PluginJSGameConfigWriteMaxBytes = 4ULL * 1024ULL * 1024ULL;
static const unsigned long long kA2PluginJSGameContentWriteMaxBytes = 32ULL * 1024ULL * 1024ULL;
static const unsigned long long kA2PluginJSExportMaxBytes = 512ULL * 1024ULL * 1024ULL;
static const unsigned long long kA2PluginJSArchiveEntryMaxBytes = 32ULL * 1024ULL * 1024ULL;
static const unsigned long long kA2PluginJSArchiveTotalMaxBytes = 512ULL * 1024ULL * 1024ULL;
static const NSUInteger kA2PluginJSArchiveMaxEntries = 4096;
static NSUInteger gA2PluginJSActiveDownloads = 0;

/// P4：宿主生成的文件 token（随机句柄）。插件拿不到 root/relative 之外的路径信息。
@interface A2PluginPathToken : NSObject
@property (nonatomic, copy) NSString *rootPath;
@property (nonatomic, copy) NSString *relative;
/// pluginData / pluginCache / pluginAsset / tmp / gameDir / gameRead /
/// gameConfig / gameContent / instanceDir / export / archive
@property (nonatomic, copy) NSString *kind;
/// gameConfig / gameContent / nil（插件自有 token / 只读）
@property (nonatomic, copy, nullable) NSString *writeCategory;
@property (nonatomic, assign) BOOL canRead;
@property (nonatomic, assign) BOOL canWrite;
@property (nonatomic, assign) BOOL exportable;
@end

@implementation A2PluginPathToken
@end

#if A2_PLUGIN_HAS_JSCORE
typedef bool (*A2JSShouldTerminateCallback)(JSContextGroupRef, void *);
typedef void (*A2JSSetExecutionTimeLimitFn)(JSContextGroupRef, double,
                                            A2JSShouldTerminateCallback, void *);
typedef void (*A2JSClearExecutionTimeLimitFn)(JSContextGroupRef);

static A2JSSetExecutionTimeLimitFn A2JSSetExecutionTimeLimitFunction(void) {
    static A2JSSetExecutionTimeLimitFn function = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        function = (A2JSSetExecutionTimeLimitFn)
            dlsym(RTLD_DEFAULT, "JSContextGroupSetExecutionTimeLimit");
        if (function == NULL) {
            // RTLD_DEFAULT 在个别系统上不包含已加载框架的私有符号；显式打开再查一次。
            void *handle = dlopen("/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore",
                                  RTLD_LAZY | RTLD_LOCAL);
            if (handle != NULL) {
                function = (A2JSSetExecutionTimeLimitFn)
                    dlsym(handle, "JSContextGroupSetExecutionTimeLimit");
            }
        }
    });
    return function;
}

static A2JSClearExecutionTimeLimitFn A2JSClearExecutionTimeLimitFunction(void) {
    static A2JSClearExecutionTimeLimitFn function = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        function = (A2JSClearExecutionTimeLimitFn)
            dlsym(RTLD_DEFAULT, "JSContextGroupClearExecutionTimeLimit");
        if (function == NULL) {
            void *handle = dlopen("/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore",
                                  RTLD_LAZY | RTLD_LOCAL);
            if (handle != NULL) {
                function = (A2JSClearExecutionTimeLimitFn)
                    dlsym(handle, "JSContextGroupClearExecutionTimeLimit");
            }
        }
    });
    return function;
}
#endif

BOOL A2PluginJSCoreAvailable(void) {
#if A2_PLUGIN_HAS_JSCORE
    return YES;
#else
    return NO;
#endif
}

BOOL A2PluginJSExecutionInterruptAvailable(void) {
#if A2_PLUGIN_HAS_JSCORE
    return A2JSSetExecutionTimeLimitFunction() != NULL &&
           A2JSClearExecutionTimeLimitFunction() != NULL;
#else
    return NO;
#endif
}

double A2PluginJSCallbackSoftBudgetMS(NSString *callback) {
    if ([callback isEqualToString:@"onLoad"] || [callback isEqualToString:@"onBoot"]) return 200.0;
    if ([callback isEqualToString:@"onVersionList"] ||
        [callback isEqualToString:@"onLaunch"] ||
        [callback isEqualToString:@"onLaunchResult"]) return 50.0;
    if ([callback isEqualToString:@"contribute"] ||
        [callback isEqualToString:@"render"] ||
        [callback isEqualToString:@"onDownloadProgress"]) return 16.0;
    if ([callback isEqualToString:@"onAction"]) return 2000.0;
    if ([callback isEqualToString:@"onPageOpen"] ||
        [callback isEqualToString:@"onPageClose"] ||
        [callback isEqualToString:@"onDownloadComplete"] ||
        [callback isEqualToString:@"onUnload"]) return 100.0;
    if ([callback isEqualToString:@"onBeforeOpen"] ||
        [callback isEqualToString:@"onBeforeEdit"]) return 60000.0;
    return 200.0;
}

double A2PluginJSCallbackHardTimeoutMS(NSString *callback) {
    if ([callback isEqualToString:@"onLoad"] || [callback isEqualToString:@"onBoot"]) return 2000.0;
    if ([callback isEqualToString:@"onVersionList"] ||
        [callback isEqualToString:@"onLaunch"] ||
        [callback isEqualToString:@"onLaunchResult"]) return 500.0;
    if ([callback isEqualToString:@"contribute"] ||
        [callback isEqualToString:@"render"] ||
        [callback isEqualToString:@"onDownloadProgress"]) return 200.0;
    if ([callback isEqualToString:@"onAction"]) return 10000.0;
    if ([callback isEqualToString:@"onPageOpen"] ||
        [callback isEqualToString:@"onPageClose"] ||
        [callback isEqualToString:@"onDownloadComplete"] ||
        [callback isEqualToString:@"onUnload"]) return 1000.0;
    if ([callback isEqualToString:@"onBeforeOpen"] ||
        [callback isEqualToString:@"onBeforeEdit"]) return 60000.0;
    return 2000.0;
}

#pragma mark - 小工具

static NSError *A2JSError(A2PluginJSRuntimeError code, NSString *stableCode,
                          NSString *format, ...) NS_FORMAT_FUNCTION(3, 4);

static NSError *A2JSError(A2PluginJSRuntimeError code, NSString *stableCode,
                          NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    return [NSError errorWithDomain:A2PluginJSRuntimeErrorDomain
                               code:code
                           userInfo:@{
                               NSLocalizedDescriptionKey: message ?: @"插件运行时错误",
                               A2PluginErrorCodeKey: stableCode ?: @"E_IO",
                           }];
}

static NSString *A2JSErrorCode(NSError *error) {
    return error.userInfo[A2PluginErrorCodeKey] ?: @"E_IO";
}

/// 日志脱敏：长度 ≥ 32 的 base64 / hex 串一律替换成 `<redacted>`（PLUGIN-SECURITY 2.9）。
static NSString *A2JSRedact(NSString *text) {
    static NSRegularExpression *regex = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        regex = [NSRegularExpression regularExpressionWithPattern:@"[A-Za-z0-9+/=_-]{32,}"
                                                          options:0
                                                            error:NULL];
    });
    if (![text isKindOfClass:NSString.class] || text.length == 0 || regex == nil) return text ?: @"";
    return [regex stringByReplacingMatchesInString:text
                                          options:0
                                            range:NSMakeRange(0, text.length)
                                     withTemplate:@"<redacted>"];
}

/// 只接受可以跨 JSCore ↔ 宿主边界的 JSON 值（PLUGIN-API 6.3）。
static BOOL A2JSIsJSONValue(id value) {
    if (value == nil || value == NSNull.null) return YES;
    if ([value isKindOfClass:NSString.class] || [value isKindOfClass:NSNumber.class]) return YES;
    if ([value isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)value) {
            if (!A2JSIsJSONValue(item)) return NO;
        }
        return YES;
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        for (id key in (NSDictionary *)value) {
            if (![key isKindOfClass:NSString.class]) return NO;
            if (!A2JSIsJSONValue(((NSDictionary *)value)[key])) return NO;
        }
        return YES;
    }
    return NO;
}

static BOOL A2JSValidateJSONResult(id value, NSError **error) {
    if (!A2JSIsJSONValue(value)) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                               @"回调返回值不是 JSON 值（不允许函数 / 对象引用 / undefined）");
        }
        return NO;
    }
    NSError *jsonError = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:value ?: NSNull.null
                                                   options:NSJSONWritingFragmentsAllowed
                                                     error:&jsonError];
    if (data == nil) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                               @"回调返回值无法序列化：%@",
                               jsonError.localizedDescription ?: @"未知原因");
        }
        return NO;
    }
    if (data.length > kA2PluginJSResultMaxBytes) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                               @"回调返回值 %lu 字节，超过 1 MB", (unsigned long)data.length);
        }
        return NO;
    }
    return YES;
}

static NSString *A2JSSafeString(id value) {
    return [value isKindOfClass:NSString.class] ? (NSString *)value : nil;
}

static NSDictionary<NSString *, id> *A2JSPayloadDictionary(id payload) {
    return [payload isKindOfClass:NSDictionary.class] ? (NSDictionary *)payload : @{};
}

static NSDictionary *A2JSDefaultHostInfo(void) {
    NSString *version = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"];
    if (!A2PluginIsValidVersion(version)) version = @"0.1.0";
    NSOperatingSystemVersion os = NSProcessInfo.processInfo.operatingSystemVersion;
    NSString *osVersion = [NSString stringWithFormat:@"%ld.%ld",
                           (long)os.majorVersion, (long)os.minorVersion];
    NSString *locale = NSLocale.preferredLanguages.firstObject ?: NSLocale.currentLocale.localeIdentifier;
    return @{
        @"apiVersion": @1,
        @"hostVersion": version,
        @"platform": @"ios",
        @"osVersion": osVersion,
        @"locale": locale ?: @"en",
        @"nativePluginsSupported": @NO,
        @"uiCapabilities": @{
            @"color.glass": @YES,
            @"motion.spring": @YES,
            @"haptics": @YES,
            @"blur.backdrop": @NO,
            @"grid.columns": @3,
            @"minTapTarget": @44,
        },
    };
}

/// 已知回调名：definePlugin 里出现同名字段时必须是函数。
static NSArray<NSString *> *A2JSCallbackNames(void) {
    static NSArray<NSString *> *names = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = @[
            @"onLoad", @"onBoot", @"onVersionList", @"onLaunch", @"onLaunchResult",
            @"onUnload", @"contribute", @"render", @"onAction", @"onPageOpen",
            @"onPageClose", @"onBeforeOpen", @"onBeforeEdit", @"onDownloadProgress",
            @"onDownloadComplete",
        ];
    });
    return names;
}

#pragma mark - JS bootstrap / 禁用面

/// 构造 air2.*。capabilities 由宿主在上下文创建时决定：
/// 未授权对象/方法在这里根本不会出现，entry.js 拿到的是最终形状。
static NSString *const kA2PluginJSBootstrap =
    @"(function (g) {\n"
    "  'use strict';\n"
    "  var call = g.__air2Call;\n"
    "  var caps = g.__air2Caps || {};\n"
    "  function invoke(op, payload) {\n"
    "    var reply = call(op, payload === undefined ? null : payload);\n"
    "    if (!reply || reply.ok !== true) {\n"
    "      var info = (reply && reply.error) || {};\n"
    "      var err = new Error(info.message || '插件 API 调用失败');\n"
    "      err.code = info.code || 'E_IO';\n"
    "      throw err;\n"
    "    }\n"
    "    return reply.value;\n"
    "  }\n"
    "  function deepFreeze(value) {\n"
    "    if (value === null || typeof value !== 'object') return value;\n"
    "    if (Object.isFrozen(value)) return value;\n"
    "    Object.freeze(value);\n"
    "    var keys = Object.keys(value);\n"
    "    for (var i = 0; i < keys.length; i++) deepFreeze(value[keys[i]]);\n"
    "    return value;\n"
    "  }\n"
    "  var air2 = {};\n"
    "  var hostTarget = deepFreeze(g.__air2Host || {});\n"
    "  var hostHandler = {\n"
    "    set: function () { throw new TypeError('air2.host 是只读视图'); },\n"
    "    defineProperty: function () { throw new TypeError('air2.host 是只读视图'); },\n"
    "    deleteProperty: function () { throw new TypeError('air2.host 是只读视图'); }\n"
    "  };\n"
    "  try { air2.host = new Proxy(hostTarget, hostHandler); }\n"
    "  catch (e) { air2.host = hostTarget; }\n"
    "  air2.log = Object.freeze({\n"
    "    debug: function (message) { invoke('log', { level: 'debug', message: String(message) }); },\n"
    "    info: function (message) { invoke('log', { level: 'info', message: String(message) }); },\n"
    "    warn: function (message) { invoke('log', { level: 'warn', message: String(message) }); },\n"
    "    error: function (message) { invoke('log', { level: 'error', message: String(message) }); }\n"
    "  });\n"
    "  air2.i18n = Object.freeze({\n"
    "    t: function (key, params) { return invoke('i18n.t', { key: String(key), params: params || null }); }\n"
    "  });\n"
    "  air2.storage = Object.freeze({\n"
    "    get: function (key) { return invoke('storage.get', { key: String(key) }); },\n"
    "    set: function (key, value) { invoke('storage.set', { key: String(key), value: value }); },\n"
    "    remove: function (key) { invoke('storage.remove', { key: String(key) }); },\n"
    "    keys: function () { return invoke('storage.keys', null); }\n"
    "  });\n"
    "  air2.settings = Object.freeze({\n"
    "    get: function (key) { return invoke('settings.get', { key: String(key) }); }\n"
    "  });\n"
    "  air2.crypto = Object.freeze({\n"
    "    digest: function (algo, data) { return invoke('crypto.digest', { algo: String(algo), data: String(data) }); },\n"
    "    randomBytes: function (count) { return invoke('crypto.randomBytes', { count: Number(count) }); }\n"
    "  });\n"
    "  air2.paths = (function () {\n"
    "    var base = caps.paths || {};\n"
    "    function pathFn(kind, baseToken) {\n"
    "      var fn = function (name) {\n"
    "        return invoke('paths.token', { kind: kind, name: name == null ? '' : String(name) });\n"
    "      };\n"
    "      try {\n"
    "        Object.defineProperty(fn, 'toString', { value: function () {\n"
    "          return baseToken || invoke('paths.token', { kind: kind, name: '' });\n"
    "        }});\n"
    "        Object.defineProperty(fn, 'valueOf', { value: function () { return fn.toString(); }});\n"
    "      } catch (e) {}\n"
    "      return fn;\n"
    "    }\n"
    "    var paths = {\n"
    "      pluginData: pathFn('pluginData', base.pluginData),\n"
    "      pluginCache: pathFn('pluginCache', base.pluginCache),\n"
    "      pluginAsset: pathFn('pluginAsset', base.pluginAsset),\n"
    "      tmp: pathFn('tmp', base.tmp)\n"
    "    };\n"
    "    if (caps.gameRead) paths.gameRead = pathFn('gameRead');\n"
    "    if (caps.gameDir) paths.gameDir = pathFn('gameDir');\n"
    "    if (caps.gameConfig) paths.gameConfig = pathFn('gameConfig');\n"
    "    if (caps.gameContent) paths.gameContent = pathFn('gameContent');\n"
    "    if (caps.instanceDir) paths.instanceDir = pathFn('instanceDir');\n"
    "    if (caps.exportPath) paths.export = pathFn('export');\n"
    "    return Object.freeze(paths);\n"
    "  })();\n"
    "  air2.files = (function () {\n"
    "    var files = {\n"
    "      list: function (token) { return invoke('files.list', { token: String(token) }); },\n"
    "      stat: function (token) { return invoke('files.stat', { token: String(token) }); },\n"
    "      read: function (token, options) { return invoke('files.read', { token: String(token), encoding: (options && options.encoding) || 'utf8' }); },\n"
    "      remove: function (token) { invoke('files.remove', { token: String(token) }); }\n"
    "    };\n"
    "    if (caps.writeGame) {\n"
    "      files.writeGame = function (token, data, options) {\n"
    "        invoke('files.writeGame', { token: String(token), data: String(data),\n"
    "                                   encoding: (options && options.encoding) || 'utf8' });\n"
    "      };\n"
    "    }\n"
    "    if (caps.exportFile) {\n"
    "      files.export = function (token, options) {\n"
    "        invoke('files.export', { token: String(token),\n"
    "                                 suggestedName: (options && options.suggestedName) || '',\n"
    "                                 mime: (options && options.mime) || '' });\n"
    "      };\n"
    "    }\n"
    "    return Object.freeze(files);\n"
    "  })();\n"
    "  air2.archive = Object.freeze({\n"
    "    list: function (token) { return invoke('archive.list', { token: String(token) }); },\n"
    "    extract: function (token, entryName, destToken, options) {\n"
    "      invoke('archive.extract', { token: String(token), entryName: String(entryName),\n"
    "                                 destToken: String(destToken),\n"
    "                                 overwrite: !!(options && options.overwrite) });\n"
    "    },\n"
    "    create: function (options) { return invoke('archive.create', options || {}); }\n"
    "  });\n"
    "  if (caps.network) {\n"
    "    air2.net = Object.freeze({\n"    "      get: function (url, options) {\n"
    "        return invoke('net.request', { method: 'GET', url: String(url),\n"
    "          headers: (options && options.headers) ? JSON.stringify(options.headers) : '',\n"
    "          timeoutMs: (options && options.timeoutMs) || 0,\n"
    "          maxBytes: (options && options.maxBytes) || 0,\n"
    "          encoding: (options && options.encoding) || 'utf8' });\n"
    "      },\n"
    "      post: function (url, body, options) {\n"
    "        return invoke('net.request', { method: 'POST', url: String(url),\n"
    "          body: body == null ? '' : String(body),\n"
    "          bodyEncoding: (options && options.encoding) || 'utf8',\n"
    "          headers: (options && options.headers) ? JSON.stringify(options.headers) : '',\n"
    "          timeoutMs: (options && options.timeoutMs) || 0,\n"
    "          maxBytes: (options && options.maxBytes) || 0,\n"
    "          encoding: (options && options.responseEncoding) || 'utf8' });\n"
    "      }\n"
    "    });\n"
    "  }\n"
    "  if (caps.download) {\n"
    "    var download = {};\n"
    "    if (caps.downloadSource) {\n"
    "      download.addSource = function (descriptor) {\n"
    "        return invoke('download.addSource', descriptor || {});\n"
    "      };\n"
    "    }\n"
    "    if (caps.downloadFetch) {\n"
    "      download.fetchToFile = function (options) {\n"
    "        return invoke('download.fetchToFile', options || {});\n"
    "      };\n"
    "      download.cancel = function (jobId) {\n"
    "        invoke('download.cancel', { jobId: String(jobId) });\n"
    "      };\n"
    "      download.listJobs = function () { return invoke('download.listJobs', null); };\n"
    "    }\n"
    "    air2.download = Object.freeze(download);\n"
    "  }\n"
    "  air2.instance = Object.freeze({\n"
    "    list: function () { return invoke('instance.list', null); },\n"
    "    get: function (id) { return invoke('instance.get', { id: String(id) }); }\n"
    "  });\n"
    "  air2.ui = Object.freeze({\n"
    "    toast: function (message) { invoke('ui.toast', { message: String(message) }); }\n"
    "  });\n"
    "  if (caps.version) {\n"
    "    air2.version = Object.freeze({\n"
    "      list: function () { return invoke('version.list', null); },\n"
    "      current: function () { return invoke('version.current', null); },\n"
    "      get: function (id) { return invoke('version.get', { id: String(id) }); }\n"
    "    });\n"
    "  }\n"
    "  if (caps.launch) {\n"
    "    var launch = {\n"
    "      isGranted: function (permissionId) { return invoke('launch.isGranted', { id: String(permissionId) }); },\n"
    "      getState: function () { return invoke('launch.state', null); }\n"
    "    };\n"
    "    if (caps.launchProperties) {\n"
    "      launch.setProperty = function (name, value) {\n"
    "        invoke('launch.setProperty', { name: String(name), value: String(value) });\n"
    "      };\n"
    "    }\n"
    "    if (caps.launchArgs) {\n"
    "      launch.addArg = function (arg) { invoke('launch.addArg', { arg: String(arg) }); };\n"
    "    }\n"
    "    if (caps.launchArgsAdvanced) {\n"
    "      launch.addAdvancedArg = function (arg) { invoke('launch.addAdvancedArg', { arg: String(arg) }); };\n"
    "    }\n"
    "    if (caps.javaAgent) {\n"
    "      launch.addAgent = function (path, options) {\n"
    "        invoke('launch.addAgent', { path: String(path), options: options == null ? '' : String(options) });\n"
    "      };\n"
    "    }\n"
    "    if (caps.launchClasspath) {\n"
    "      launch.addClassPathEntry = function (path) {\n"
    "        invoke('launch.addClassPathEntry', { path: String(path) });\n"
    "      };\n"
    "    }\n"
    "    if (caps.launchGameArgs) {\n"
    "      launch.addGameArg = function (arg) { invoke('launch.addGameArg', { arg: String(arg) }); };\n"
    "    }\n"
    "    air2.launch = Object.freeze(launch);\n"
    "  }\n"
    "  Object.freeze(air2);\n"
    "  Object.defineProperty(g, 'air2', { value: air2, writable: false, configurable: false, enumerable: true });\n"
    "  delete g.__air2Call;\n"
    "  delete g.__air2Caps;\n"
    "  delete g.__air2Host;\n"
    "  delete g.__air2Plugin;\n"
    "})(this);\n";

/// 禁用面：删除 RCE / 网络 / 模块 / DOM 全局，并把所有函数构造器换成抛 TypeError 的桩。
static NSString *const kA2PluginJSDisabledGlobals =
    @"(function (g) {\n"
    "  'use strict';\n"
    "  var protos = [];\n"
    "  function addProto(value) { try { if (value) protos.push(value); } catch (e) {} }\n"
    "  try { addProto(Object.getPrototypeOf(function () {})); } catch (e) {}\n"
    "  try { addProto(Object.getPrototypeOf(async function () {})); } catch (e) {}\n"
    "  try { addProto(Object.getPrototypeOf(function* () {})); } catch (e) {}\n"
    "  try { addProto(Object.getPrototypeOf(async function* () {})); } catch (e) {}\n"
    "  var deny = function () { throw new TypeError('Air2 禁止动态代码执行'); };\n"
    "  for (var i = 0; i < protos.length; i++) {\n"
    "    try {\n"
    "      Object.defineProperty(protos[i], 'constructor', {\n"
    "        value: deny, writable: false, configurable: false, enumerable: false\n"
    "      });\n"
    "    } catch (e) {}\n"
    "  }\n"
    "  var names = ['eval', 'Function', 'WebAssembly', 'fetch', 'XMLHttpRequest', 'WebSocket',\n"
    "    'require', 'module', 'exports', 'process', 'window', 'document', 'global', 'navigator',\n"
    "    'localStorage', 'sessionStorage', 'importScripts', 'setTimeout', 'setInterval',\n"
    "    'clearTimeout', 'clearInterval'];\n"
    "  for (var j = 0; j < names.length; j++) {\n"
    "    var name = names[j];\n"
    "    try { delete g[name]; } catch (e) {}\n"
    "    if (typeof g[name] !== 'undefined') {\n"
    "      try {\n"
    "        Object.defineProperty(g, name, { value: undefined, writable: false,\n"
    "          configurable: false, enumerable: false });\n"
    "      } catch (e) {}\n"
    "    }\n"
    "  }\n"
    "})(this);\n";

#pragma mark - 执行时限

#if A2_PLUGIN_HAS_JSCORE
/// JSCore 的看门狗线程只碰这两个 atomic 标志，不调用 ObjC 对象方法、不拿宿主锁，
/// 避免在中断路径上引入第二处死锁。
@interface A2JSExecutionLimitState : NSObject
@property (atomic, assign) BOOL active;
@property (atomic, assign) BOOL tripped;
@end

@implementation A2JSExecutionLimitState
@end

static bool A2JSExecutionLimitCallback(JSContextGroupRef group, void *context) {
    (void)group;
    A2JSExecutionLimitState *state = (__bridge A2JSExecutionLimitState *)context;
    if (state == nil || !state.active) return false;
    state.tripped = YES;
    return true;
}
#endif

#pragma mark - 运行时

@interface A2PluginJSRuntime ()
@property (nonatomic, copy, readwrite) NSString *pluginId;
@property (nonatomic, copy, readwrite) NSString *pluginVersion;
@property (nonatomic, strong, readwrite) dispatch_queue_t queue;
@property (nonatomic, assign, readwrite) BOOL isLoaded;
@property (nonatomic, assign, readwrite) BOOL isBooted;
@property (nonatomic, assign, readwrite) BOOL isUnloaded;
@property (nonatomic, assign, readwrite) BOOL isCrashDisabled;
@property (nonatomic, copy, readwrite, nullable) NSString *lastCallback;
@property (nonatomic, copy, readwrite, nullable) NSString *lastErrorCode;
@property (nonatomic, copy, readwrite, nullable) NSString *lastErrorMessage;
@property (nonatomic, assign, readwrite) double lastDurationMilliseconds;
@property (nonatomic, assign, readwrite) NSUInteger timeoutCount;
@property (nonatomic, assign, readwrite) NSUInteger budgetViolationCount;
@property (nonatomic, assign, readwrite) NSUInteger exceptionCount;
@property (nonatomic, assign, readwrite) NSUInteger consecutiveFailureCount;

@property (nonatomic, copy) NSString *rootDirectory;
@property (nonatomic, strong) A2PluginManifest *manifest;
@property (nonatomic, copy) NSSet<NSString *> *grantedPermissions;
@property (nonatomic, copy) NSDictionary<NSString *, id> *hostInfo;
@property (nonatomic, strong, nullable) id<A2PluginJSRuntimeDataProvider> dataProvider;
@property (nonatomic, strong) id context;
@property (nonatomic, strong) id pluginDefinition;
@property (nonatomic, assign) NSUInteger definitionCallCount;
@property (nonatomic, copy, nullable) NSString *definitionError;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *callbackFailureCounts;
@property (nonatomic, strong) NSMutableDictionary<NSString *, id> *storage;
@property (nonatomic, assign) BOOL storageLoaded;
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *localeTable;
@property (nonatomic, assign) BOOL localeLoaded;

/// P4：文件 token 注册表（只在当前插件实例内有效；卸载即失效）。
@property (nonatomic, strong) NSMutableDictionary<NSString *, A2PluginPathToken *> *fileTokens;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *basePathTokens;
@property (nonatomic, strong) NSMutableArray<NSDictionary<NSString *, id> *> *downloadSources;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, id> *> *downloadJobs;
@property (nonatomic, assign) NSUInteger activeDownloadCount;

/// 启动参数暂存：全部在插件队列上写，读取走 pendingLaunchState 的同步快照。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *pendingProperties;
@property (nonatomic, strong) NSMutableArray<NSString *> *pendingJVMArgs;
@property (nonatomic, strong) NSMutableArray<NSString *> *pendingGameArgs;
@property (nonatomic, strong) NSMutableArray<NSString *> *pendingAdvancedArgs;
@property (nonatomic, strong) NSMutableArray<NSDictionary<NSString *, id> *> *pendingAgents;
@property (nonatomic, strong) NSMutableArray<NSDictionary<NSString *, id> *> *pendingClassPathEntries;
#if A2_PLUGIN_HAS_JSCORE
@property (nonatomic, strong) A2JSExecutionLimitState *executionLimitState;
#endif

- (void)logLine:(NSString *)line;
- (BOOL)hasAnyPermission:(NSArray<NSString *> *)permissions;
- (BOOL)hasLaunchPermission;
- (NSUInteger)noteFailureForCallback:(NSString *)callback;
- (void)clearFailureForCallback:(NSString *)callback;
- (NSString *)localizedStringForKey:(NSString *)key params:(NSDictionary *)params;
- (void)loadLocaleIfNeeded;
- (NSString *)storageFilePath;
- (void)loadStorageIfNeeded;
- (nullable NSString *)storageKeyFromArguments:(NSDictionary *)arguments error:(NSError **)error;
- (BOOL)saveStorageWithError:(NSError **)error;
- (BOOL)storeValue:(id)value forKey:(NSString *)key error:(NSError **)error;
- (BOOL)removeStorageValueForKey:(NSString *)key error:(NSError **)error;
- (nullable NSString *)digestString:(id)algoValue data:(id)dataValue error:(NSError **)error;
- (nullable NSString *)randomBytesWithCount:(id)countValue error:(NSError **)error;
- (NSDictionary *)metadataForPath:(NSString *)path
                            token:(NSString *)token
                         relative:(NSString *)relative;
- (nullable NSArray *)listToken:(NSString *)token error:(NSError **)error;
- (nullable NSDictionary *)statToken:(NSString *)token error:(NSError **)error;
- (nullable NSString *)readToken:(NSString *)token
                        encoding:(NSString *)encoding
                           error:(NSError **)error;
- (BOOL)removeToken:(NSString *)token error:(NSError **)error;

- (BOOL)appendLaunchArgument:(id)argumentValue
                        kind:(NSString *)kind
                 destination:(NSMutableArray<NSString *> *)destination
                   error:(NSError **)error;
- (BOOL)appendAdvancedLaunchArgument:(id)argumentValue error:(NSError **)error;
- (BOOL)appendAgentAtPath:(id)pathValue options:(id)optionsValue error:(NSError **)error;
- (BOOL)appendClassPathEntry:(id)pathValue error:(NSError **)error;
- (NSUInteger)launchStateBytes;
- (BOOL)applyLaunchPropertyNamed:(id)nameValue
                           value:(id)valueValue
                           error:(NSError **)error;
- (NSDictionary<NSString *, id> *)launchStateSnapshot;
- (void)publishLaunchState;
- (BOOL)toastMessage:(id)messageValue error:(NSError **)error;
#if A2_PLUGIN_HAS_JSCORE
- (nullable NSError *)evaluateScript:(NSString *)script
                             context:(JSContext *)context
                            sourceURL:(nullable NSURL *)sourceURL
                           errorLabel:(NSString *)label
                           timeoutMS:(double)timeoutMS;
- (void)primeExecutionLimitForContext:(JSContext *)context;
- (BOOL)armExecutionLimitForContext:(JSContext *)context timeoutMS:(double)timeoutMS;
- (BOOL)disarmExecutionLimitForContext:(JSContext *)context;
- (void)installBridgeInContext:(JSContext *)context;
- (JSValue *)bridgeReplyForOperation:(JSValue *)operation
                             payload:(JSValue *)payload
                             context:(JSContext *)context;
- (nullable id)valueForOperation:(NSString *)operation
                       arguments:(NSDictionary<NSString *, id> *)arguments
                           error:(NSError **)error;
#endif

#pragma mark - P4 文件 token / archive（声明）
- (NSDictionary<NSString *, NSString *> *)basePathTokensDictionary;
- (NSString *)pluginTemporaryDirectory;
- (NSString *)registerTokenWithRoot:(NSString *)root
                           relative:(NSString *)relative
                               kind:(NSString *)kind
                         canWriteIt:(BOOL)canWriteIt
                        writeCategory:(nullable NSString *)writeCategory
                          exportable:(BOOL)exportable;
- (nullable A2PluginPathToken *)tokenEntryForHandle:(NSString *)token;
- (nullable NSString *)pathForToken:(NSString *)token
                         requireRead:(BOOL)requireRead
                        requireWrite:(BOOL)requireWrite
                              error:(NSError **)error;
- (nullable NSString *)pathForTokenEntry:(A2PluginPathToken *)entry
                                   error:(NSError **)error;
- (NSString *)tokenForKind:(NSString *)kind
                      name:(NSString *)name
                     error:(NSError **)error;
- (BOOL)writeGameToken:(NSString *)token
                  data:(NSString *)data
              encoding:(NSString *)encoding
                 error:(NSError **)error;
- (BOOL)exportToken:(NSString *)token
       suggestedName:(NSString *)suggestedName
                mime:(NSString *)mime
               error:(NSError **)error;
- (nullable id)archiveListToken:(NSString *)token error:(NSError **)error;
- (BOOL)archiveExtractToken:(NSString *)token
                  entryName:(NSString *)entryName
                  destToken:(NSString *)destToken
                  overwrite:(BOOL)overwrite
                      error:(NSError **)error;
- (nullable NSString *)archiveCreateWithArguments:(NSDictionary *)arguments
                                            error:(NSError **)error;
- (nullable NSDictionary *)networkRequestWithArguments:(NSDictionary *)arguments
                                                 error:(NSError **)error;
- (nullable NSDictionary *)addDownloadSourceWithArguments:(NSDictionary *)arguments
                                                    error:(NSError **)error;
- (nullable NSString *)fetchToFileWithArguments:(NSDictionary *)arguments
                                          error:(NSError **)error;
- (BOOL)cancelDownloadJob:(NSString *)jobId error:(NSError **)error;
- (NSArray<NSDictionary<NSString *, id> *> *)downloadJobList;
@end

@implementation A2PluginJSRuntime

- (instancetype)initWithPluginId:(NSString *)pluginId
                   pluginVersion:(NSString *)pluginVersion
                   rootDirectory:(NSString *)rootDirectory
                        manifest:(A2PluginManifest *)manifest
              grantedPermissions:(NSSet<NSString *> *)grantedPermissions
                        hostInfo:(NSDictionary<NSString *, id> *)hostInfo
                    dataProvider:(id<A2PluginJSRuntimeDataProvider>)dataProvider {
    self = [super init];
    if (self) {
        _pluginId = [pluginId copy] ?: @"";
        _pluginVersion = [pluginVersion copy] ?: @"";
        _rootDirectory = [rootDirectory copy] ?: @"";
        _manifest = manifest;
        _grantedPermissions = [grantedPermissions copy] ?: [NSSet set];
        _hostInfo = [hostInfo copy] ?: A2JSDefaultHostInfo();
        _dataProvider = dataProvider;
        _queue = dispatch_queue_create(
            [NSString stringWithFormat:@"dev.airdevs.air2.plugin.js.%@", _pluginId].UTF8String,
            DISPATCH_QUEUE_SERIAL);
        _callbackFailureCounts = [NSMutableDictionary dictionary];
        _pendingProperties = [NSMutableDictionary dictionary];
        _pendingJVMArgs = [NSMutableArray array];
        _pendingGameArgs = [NSMutableArray array];
        _pendingAdvancedArgs = [NSMutableArray array];
        _pendingAgents = [NSMutableArray array];
        _pendingClassPathEntries = [NSMutableArray array];
        _fileTokens = [NSMutableDictionary dictionary];
        _basePathTokens = [NSMutableDictionary dictionary];
        _downloadSources = [NSMutableArray array];
        _downloadJobs = [NSMutableDictionary dictionary];
#if A2_PLUGIN_HAS_JSCORE
        _executionLimitState = [A2JSExecutionLimitState new];
#endif
        _isLoaded = NO;
        _isBooted = NO;
        _isUnloaded = NO;
        _isCrashDisabled = NO;
    }
    return self;
}

- (void)logLine:(NSString *)line {
    NSString *text = A2JSRedact(line ?: @"");
    A2PluginJSLogSink sink = self.logSink;
    if (sink != nil) {
        sink(text);
        return;
    }
    NSLog(@"[PLUGIN:%@] %@", self.pluginId, text);
}

#pragma mark - 载入

- (BOOL)loadWithError:(NSError **)error {
#if !A2_PLUGIN_HAS_JSCORE
    if (error) {
        *error = A2JSError(A2PluginJSRuntimeErrorUnavailable, @"E_NOT_SUPPORTED",
                           @"当前平台没有 JavaScriptCore，无法运行 type: js 插件");
    }
    return NO;
#else
    if (self.isLoaded) return YES;
    if (self.isUnloaded) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorUnavailableState, @"E_NOT_SUPPORTED",
                               @"插件运行时已卸载");
        }
        return NO;
    }
    if (self.manifest.type != A2PluginTypeJS) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorEntry, @"E_FIELD",
                               @"只有 type: js 的插件有 JS 运行时");
        }
        return NO;
    }
    if (!A2PluginJSExecutionInterruptAvailable()) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorUnavailable, @"E_NOT_SUPPORTED",
                               @"当前 JavaScriptCore 缺少可中断执行 API，"
                               @"为避免插件死循环永久占住队列，拒绝运行 JS 插件");
        }
        [self logLine:@"拒绝载入：JavaScriptCore 不支持执行时限中断"];
        return NO;
    }
    if (!A2PluginIsValidJSEntryPath(self.manifest.entry)) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorEntry, @"E_FIELD",
                               @"manifest.entry 不是合法的 .js 包内路径");
        }
        return NO;
    }

    NSString *entryPath = [self.rootDirectory stringByAppendingPathComponent:self.manifest.entry];
    NSString *root = [self.rootDirectory stringByStandardizingPath];
    NSString *standardEntry = [entryPath stringByStandardizingPath];
    if (!([standardEntry isEqualToString:root] ||
          [standardEntry hasPrefix:[root stringByAppendingString:@"/"]])) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorEntry, @"E_FIELD",
                               @"entry 解析后跑出了插件目录");
        }
        return NO;
    }

    NSData *entryData = [NSData dataWithContentsOfFile:standardEntry];
    if (entryData.length == 0) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorEntry, @"E_IO",
                               @"读不到入口脚本：%@", self.manifest.entry);
        }
        return NO;
    }
    if (entryData.length > kA2PluginJSEntryMaxBytes) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorEntry, @"E_BUDGET",
                               @"入口脚本 %lu 字节，超过 8 MB",
                               (unsigned long)entryData.length);
        }
        return NO;
    }
    NSString *script = [[NSString alloc] initWithData:entryData encoding:NSUTF8StringEncoding];
    if (script.length == 0) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorEntry, @"E_IO",
                               @"入口脚本不是 UTF-8：%@", self.manifest.entry);
        }
        return NO;
    }

    self.definitionCallCount = 0;
    self.definitionError = nil;
    self.pluginDefinition = nil;
    self.context = nil;

    @try {
        JSContext *context = [[JSContext alloc] init];
        context.name = self.pluginId;
        [self installBridgeInContext:context];
        [self primeExecutionLimitForContext:context];

        NSError *bootstrapError = [self evaluateScript:kA2PluginJSBootstrap
                                               context:context
                                              sourceURL:nil
                                             errorLabel:@"air2 能力注入"
                                             timeoutMS:kA2PluginJSBootstrapTimeoutMS];
        if (bootstrapError) {
            if (error) *error = bootstrapError;
            return NO;
        }

        NSError *disableError = [self evaluateScript:kA2PluginJSDisabledGlobals
                                             context:context
                                            sourceURL:nil
                                           errorLabel:@"禁用面安装"
                                           timeoutMS:kA2PluginJSBootstrapTimeoutMS];
        if (disableError) {
            if (error) *error = disableError;
            return NO;
        }

        NSError *entryError = [self evaluateScript:script
                                           context:context
                                          sourceURL:[NSURL fileURLWithPath:standardEntry]
                                         errorLabel:@"entry.js 执行"
                                         timeoutMS:kA2PluginJSEntryTimeoutMS];
        if (entryError) {
            if (error) *error = entryError;
            return NO;
        }

        if (self.definitionError.length > 0) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorDefinition, @"E_FIELD",
                                   @"definePlugin 失败：%@", self.definitionError);
            }
            return NO;
        }
        if (self.definitionCallCount == 0 || self.pluginDefinition == nil) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorDefinition, @"E_FIELD",
                                   @"entry.js 没有调用 definePlugin(object)");
            }
            return NO;
        }

        self.context = context;
        self.isLoaded = YES;
        [self logLine:[NSString stringWithFormat:
                       @"已载入 %@ v%@（权限 %lu 项，JSCore %@）",
                       self.pluginId, self.pluginVersion,
                       (unsigned long)self.grantedPermissions.count,
                       A2PluginJSCoreAvailable() ? @"可用" : @"不可用"]];
        return YES;
    } @catch (NSException *exception) {
        self.context = nil;
        self.pluginDefinition = nil;
        self.isLoaded = NO;
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorScript, @"E_PLUGIN_EXCEPTION",
                               @"载入插件时宿主捕获到异常：%@", exception.reason ?: exception.name);
        }
        [self logLine:[NSString stringWithFormat:
                       @"载入失败 %@：%@", self.pluginId, exception.reason ?: exception.name]];
        return NO;
    }
#endif
}

#if A2_PLUGIN_HAS_JSCORE
- (nullable NSError *)evaluateScript:(NSString *)script
                             context:(JSContext *)context
                            sourceURL:(nullable NSURL *)sourceURL
                           errorLabel:(NSString *)label
                           timeoutMS:(double)timeoutMS {
    if (![self armExecutionLimitForContext:context timeoutMS:timeoutMS]) {
        return A2JSError(A2PluginJSRuntimeErrorUnavailable, @"E_NOT_SUPPORTED",
                         @"无法为 %@ 安装可中断执行时限", label);
    }

    JSValue *value = nil;
    NSString *hostException = nil;
    @try {
        value = [context evaluateScript:script withSourceURL:sourceURL];
        (void)value;
    } @catch (NSException *exception) {
        hostException = exception.reason ?: exception.name ?: @"宿主异常";
    }

    BOOL timedOut = [self disarmExecutionLimitForContext:context];
    JSValue *exception = context.exception;
    if (exception != nil && !exception.isUndefined) {
        if (hostException.length == 0) hostException = exception.toString ?: @"未知 JS 异常";
        context.exception = nil;
    } else {
        context.exception = nil;
    }

    if (timedOut) {
        self.timeoutCount = self.timeoutCount + 1;
        self.lastCallback = label;
        self.lastErrorCode = @"E_TIMEOUT";
        self.lastErrorMessage = [NSString stringWithFormat:@"%@ 超过 %.0f ms", label, timeoutMS];
        [self logLine:[NSString stringWithFormat:
                       @"plugin-timeout %@ 入口 %@ 超过 %.0f ms（JSCore 已中断执行）",
                       self.pluginId, label, timeoutMS]];
        return A2JSError(A2PluginJSRuntimeErrorTimeout, @"E_TIMEOUT",
                         @"%@ 超过硬超时 %.0f ms，执行已被中断", label, timeoutMS);
    }
    if (hostException.length > 0) {
        if (exception != nil) context.exception = nil;
        return A2JSError(A2PluginJSRuntimeErrorScript, @"E_PLUGIN_EXCEPTION",
                         @"%@ 抛出异常：%@", label, hostException);
    }
    return nil;
}

- (void)primeExecutionLimitForContext:(JSContext *)context {
    A2JSSetExecutionTimeLimitFn setLimit = A2JSSetExecutionTimeLimitFunction();
    A2JSClearExecutionTimeLimitFn clearLimit = A2JSClearExecutionTimeLimitFunction();
    if (setLimit == NULL || clearLimit == NULL || context == nil) return;
    JSContextGroupRef group = JSContextGetGroup(context.JSGlobalContextRef);
    if (group == NULL) return;

    A2JSExecutionLimitState *state = self.executionLimitState;
    state.active = NO;
    state.tripped = NO;
    clearLimit(group);

    // 先让 JSCore 的看门狗跑一次空脚本：实测能稳定后续 timer 的唤醒节奏。
    state.active = YES;
    setLimit(group, 0.001, A2JSExecutionLimitCallback, (__bridge void *)state);
    @try {
        (void)[context evaluateScript:@"0;"];
    } @catch (NSException *exception) {
        (void)exception;
    }
    clearLimit(group);
    state.active = NO;
    state.tripped = NO;
    context.exception = nil;
}

- (BOOL)armExecutionLimitForContext:(JSContext *)context timeoutMS:(double)timeoutMS {
    A2JSSetExecutionTimeLimitFn setLimit = A2JSSetExecutionTimeLimitFunction();
    A2JSClearExecutionTimeLimitFn clearLimit = A2JSClearExecutionTimeLimitFunction();
    if (setLimit == NULL || clearLimit == NULL || context == nil) return NO;
    JSContextGroupRef group = JSContextGetGroup(context.JSGlobalContextRef);
    if (group == NULL) return NO;

    A2JSExecutionLimitState *state = self.executionLimitState;
    state.active = NO;
    state.tripped = NO;
    clearLimit(group);
    state.active = YES;
    setLimit(group, MAX(timeoutMS, 1.0) / 1000.0,
             A2JSExecutionLimitCallback, (__bridge void *)state);
    return YES;
}

- (BOOL)disarmExecutionLimitForContext:(JSContext *)context {
    A2JSClearExecutionTimeLimitFn clearLimit = A2JSClearExecutionTimeLimitFunction();
    if (clearLimit != NULL && context != nil) {
        JSContextGroupRef group = JSContextGetGroup(context.JSGlobalContextRef);
        if (group != NULL) clearLimit(group);
    }
    A2JSExecutionLimitState *state = self.executionLimitState;
    BOOL tripped = state.tripped;
    state.active = NO;
    return tripped;
}

- (void)installBridgeInContext:(JSContext *)context {
    NSMutableDictionary<NSString *, id> *caps = [NSMutableDictionary dictionary];
    caps[@"version"] = @([self hasAnyPermission:@[ @"version.decorate", @"version.patch" ]]);
    caps[@"launch"] = @([self hasLaunchPermission]);
    caps[@"launchProperties"] = @([self hasAnyPermission:@[ @"launch.properties" ]]);
    caps[@"launchArgs"] = @([self hasAnyPermission:@[ @"launch.args" ]]);
    caps[@"launchArgsAdvanced"] =
        @([self.grantedPermissions containsObject:@"launch.args"] &&
          [self.grantedPermissions containsObject:@"launch.args.advanced"]);
    caps[@"launchGameArgs"] = @([self hasAnyPermission:@[ @"launch.gameArgs" ]]);
    caps[@"javaAgent"] = @([self hasAnyPermission:@[ @"java.agent" ]]);
    caps[@"launchClasspath"] = @([self hasAnyPermission:@[ @"launch.classpath" ]]);
    caps[@"uiContribute"] = @([self hasAnyPermission:@[ @"ui.contribute" ]]);
    caps[@"uiOverride"] = @([self hasAnyPermission:@[ @"ui.override" ]]);
    caps[@"instanceGuard"] = @([self hasAnyPermission:@[ @"instance.guard" ]]);

    // P4：文件 / 归档能力。游戏 token 与 writeGame/export 都按权限注入（无权限即不存在）。
    BOOL gameRead = [self.grantedPermissions containsObject:@"files.game.read"];
    BOOL gameWriteConfig =
        [self.grantedPermissions containsObject:@"files.game.write.config"];
    BOOL gameWriteContent =
        [self.grantedPermissions containsObject:@"files.game.write.content"];
    BOOL filesExport = [self.grantedPermissions containsObject:@"files.export"];
    BOOL gameAnyWrite = gameWriteConfig || gameWriteContent;
    caps[@"filesGameRead"] = @(gameRead);
    caps[@"filesGameWriteConfig"] = @(gameWriteConfig);
    caps[@"filesGameWriteContent"] = @(gameWriteContent);
    caps[@"filesExport"] = @(filesExport);
    caps[@"gameRead"] = @(gameRead);
    caps[@"gameDir"] = @(gameRead || gameAnyWrite);
    caps[@"gameConfig"] = @(gameWriteConfig);
    caps[@"gameContent"] = @(gameWriteContent);
    caps[@"instanceDir"] = @(gameRead || gameAnyWrite);
    caps[@"exportPath"] = @(filesExport);
    caps[@"writeGame"] = @(gameAnyWrite);
    caps[@"exportFile"] = @(filesExport);
    caps[@"archive"] = @YES;
    caps[@"paths"] = [self basePathTokensDictionary];
    BOOL networkAllowed = [self.grantedPermissions containsObject:@"network.http"] &&
                          self.manifest.networkDomains.count > 0;
    caps[@"network"] = @(networkAllowed);
    BOOL downloadSource = [self.grantedPermissions containsObject:@"download.source"];
    BOOL downloadFetch = [self.grantedPermissions containsObject:@"download.fetch"] && networkAllowed;
    caps[@"downloadSource"] = @(downloadSource);
    caps[@"downloadFetch"] = @(downloadFetch);
    caps[@"download"] = @(downloadSource || downloadFetch);

    [self logLine:[NSString stringWithFormat:
                   @"[A2-PLUGIN-JS] caps: filesGameRead=%d filesGameWriteConfig=%d "
                   @"filesGameWriteContent=%d filesExport=%d network=%d downloadSource=%d "
                   @"downloadFetch=%d instanceGuard=%d",
                   gameRead ? 1 : 0, gameWriteConfig ? 1 : 0, gameWriteContent ? 1 : 0,
                   filesExport ? 1 : 0, networkAllowed ? 1 : 0, downloadSource ? 1 : 0,
                   downloadFetch ? 1 : 0,
                   [self.grantedPermissions containsObject:@"instance.guard"] ? 1 : 0]];

    context[@"__air2Caps"] = caps;
    context[@"__air2Host"] = self.hostInfo;
    context[@"__air2Plugin"] = @{
        @"id": self.pluginId,
        @"version": self.pluginVersion,
        @"entry": self.manifest.entry ?: @"",
    };

    __weak A2PluginJSRuntime *weakSelf = self;
    __weak JSContext *weakContext = context;

    JSValue *(^callBlock)(JSValue *, JSValue *) = ^JSValue *(JSValue *operation, JSValue *payload) {
        A2PluginJSRuntime *strongSelf = weakSelf;
        JSContext *strongContext = weakContext;
        if (strongSelf == nil || strongContext == nil) {
            return [JSValue valueWithUndefinedInContext:strongContext ?: context];
        }
        return [strongSelf bridgeReplyForOperation:operation
                                           payload:payload
                                           context:strongContext];
    };
    context[@"__air2Call"] = callBlock;

    void (^defineBlock)(JSValue *) = ^(JSValue *definition) {
        A2PluginJSRuntime *strongSelf = weakSelf;
        JSContext *strongContext = weakContext;
        if (strongSelf == nil || strongContext == nil) return;

        strongSelf.definitionCallCount = strongSelf.definitionCallCount + 1;
        if (strongSelf.definitionCallCount > 1) {
            strongSelf.definitionError = @"definePlugin 只能调用一次";
            return;
        }
        if (!definition.isObject || definition.isNull) {
            strongSelf.definitionError = @"definePlugin 需要一个对象参数";
            return;
        }
        JSContextRef contextRef = strongContext.JSGlobalContextRef;
        for (NSString *name in A2JSCallbackNames()) {
            JSValue *value = definition[name];
            if (value == nil || value.isUndefined || value.isNull) continue;
            JSObjectRef object = JSValueToObject(contextRef, value.JSValueRef, NULL);
            if (object == NULL || !JSObjectIsFunction(contextRef, object)) {
                strongSelf.definitionError =
                    [NSString stringWithFormat:@"definePlugin.%@ 不是函数", name];
                return;
            }
        }
        strongSelf.pluginDefinition = definition;
    };
    context[@"definePlugin"] = defineBlock;
}
#endif

- (BOOL)hasAnyPermission:(NSArray<NSString *> *)permissions {
    for (NSString *permission in permissions) {
        if ([self.grantedPermissions containsObject:permission]) return YES;
    }
    return NO;
}

- (BOOL)hasLaunchPermission {
    for (NSString *permission in self.grantedPermissions) {
        if ([permission hasPrefix:@"launch."] || [permission isEqualToString:@"java.agent"]) {
            return YES;
        }
    }
    return NO;
}

#pragma mark - 生命周期

- (BOOL)bootWithInfo:(NSDictionary<NSString *, id> *)bootInfo error:(NSError **)error {
    if (!self.isLoaded || self.isUnloaded) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorUnavailableState, @"E_NOT_SUPPORTED",
                               @"插件还没有载入或已经卸载");
        }
        return NO;
    }
    if (self.isBooted) return YES;

    NSError *loadError = nil;
    if (![self invokeCallbackNamed:@"onLoad" arguments:@[] result:NULL error:&loadError]) {
        if (error) *error = loadError;
        return NO;
    }
    NSError *bootError = nil;
    NSDictionary *info = bootInfo ?: @{};
    if (![self invokeCallbackNamed:@"onBoot" arguments:@[ info ] result:NULL error:&bootError]) {
        if (error) *error = bootError;
        return NO;
    }
    self.isBooted = YES;
    [self logLine:[NSString stringWithFormat:@"onLoad/onBoot 完成：%@", self.pluginId]];
    return YES;
}

- (nullable id)renderPage:(NSString *)pageId
                    state:(nullable id)state
                    error:(NSError **)error {
    NSError *invokeError = nil;
    id result = nil;
    NSArray *arguments = @[ pageId ?: @"", state ?: NSNull.null ];
    if (![self invokeCallbackNamed:@"render"
                         arguments:arguments
                            result:&result
                             error:&invokeError]) {
        if (error) *error = invokeError;
        return nil;
    }
    return result;
}

- (BOOL)performAction:(NSString *)pageId
               action:(NSString *)actionId
              payload:(nullable id)payload
                state:(nullable id)state
               result:(id _Nullable * _Nullable)result
                error:(NSError **)error {
    NSArray *arguments = @[ pageId ?: @"", actionId ?: @"",
                            payload ?: NSNull.null, state ?: NSNull.null ];
    return [self invokeCallbackNamed:@"onAction"
                           arguments:arguments
                              result:result
                               error:error];
}

- (BOOL)invokeCallbackNamed:(NSString *)callback
                  arguments:(NSArray *)arguments
                     result:(id _Nullable * _Nullable)result
                      error:(NSError **)error {
    if (result != NULL) *result = nil;
#if !A2_PLUGIN_HAS_JSCORE
    if (error) {
        *error = A2JSError(A2PluginJSRuntimeErrorUnavailable, @"E_NOT_SUPPORTED",
                           @"当前平台没有 JavaScriptCore");
    }
    return NO;
#else
    if (!self.isLoaded || self.isUnloaded) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorUnavailableState, @"E_NOT_SUPPORTED",
                               @"插件还没有载入或已经卸载");
        }
        return NO;
    }
    if (self.isCrashDisabled) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorUnavailableState, @"E_NOT_SUPPORTED",
                               @"插件已因连续异常停用");
        }
        return NO;
    }
    if (callback.length == 0) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                               @"回调名不能为空");
        }
        return NO;
    }

    JSContext *context = (JSContext *)self.context;
    JSValue *definition = (JSValue *)self.pluginDefinition;
    if (context == nil || definition == nil) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorUnavailableState, @"E_NOT_SUPPORTED",
                               @"插件上下文不存在");
        }
        return NO;
    }

    JSValue *function = definition[callback];
    if (function == nil || function.isUndefined || function.isNull) {
        return YES;                         // 未定义的回调 = 本次无事可做
    }
    if (!function.isObject) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FIELD",
                               @"%@ 不是函数", callback);
        }
        return NO;
    }

    NSMutableArray<JSValue *> *jsArguments = [NSMutableArray arrayWithCapacity:arguments.count];
    for (id argument in arguments ?: @[]) {
        id safe = argument ?: NSNull.null;
        [jsArguments addObject:[JSValue valueWithObject:safe inContext:context]];
    }

    double softMS = A2PluginJSCallbackSoftBudgetMS(callback);
    double hardMS = A2PluginJSCallbackHardTimeoutMS(callback);
    if (hardMS <= 0) hardMS = 2000.0;
    double started = [NSDate timeIntervalSinceReferenceDate];

    if (![self armExecutionLimitForContext:context timeoutMS:hardMS]) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorUnavailable, @"E_NOT_SUPPORTED",
                               @"无法为 %@ 安装可中断执行时限", callback);
        }
        return NO;
    }

    NSString *exceptionMessage = nil;
    JSValue *value = nil;
    @try {
        value = [function callWithArguments:jsArguments];
    } @catch (NSException *exception) {
        exceptionMessage = exception.reason ?: exception.name ?: @"宿主异常";
    }

    BOOL timedOut = [self disarmExecutionLimitForContext:context];
    JSValue *exception = context.exception;
    if (exception != nil && !exception.isUndefined) {
        if (exceptionMessage.length == 0) {
            exceptionMessage = exception.toString ?: @"未知 JS 异常";
        }
        context.exception = nil;
    } else {
        context.exception = nil;
    }
    double durationMS = ([NSDate timeIntervalSinceReferenceDate] - started) * 1000.0;

    // JSCore 的看门狗是主动中断；这里再按实际耗时补判一次，覆盖设备繁忙时
    // 定时器晚到、但回调整体仍超过硬上限的情况。
    if (!timedOut && durationMS >= hardMS) timedOut = YES;

    self.lastCallback = callback;
    self.lastDurationMilliseconds = durationMS;

    if (timedOut) {
        self.timeoutCount = self.timeoutCount + 1;
        self.lastErrorCode = @"E_TIMEOUT";
        self.lastErrorMessage = [NSString stringWithFormat:@"%@ 超过 %.0f ms", callback, hardMS];
        [self logLine:[NSString stringWithFormat:
                       @"plugin-timeout %@ 回调 %@ 超过 %.0f ms（耗时 %.1f ms，JSCore 已中断执行）",
                       self.pluginId, callback, hardMS, durationMS]];
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorTimeout, @"E_TIMEOUT",
                               @"%@ 超过硬超时 %.0f ms，执行已被中断、本次结果作废",
                               callback, hardMS);
        }
        return NO;
    }

    if (exceptionMessage.length > 0) {
        NSUInteger failures = [self noteFailureForCallback:callback];
        self.exceptionCount = self.exceptionCount + 1;
        self.lastErrorCode = @"E_PLUGIN_EXCEPTION";
        self.lastErrorMessage = [NSString stringWithFormat:@"%@：%@", callback, exceptionMessage];
        [self logLine:[NSString stringWithFormat:
                       @"error 插件异常已隔离 plugin=%@ callback=%@ count=%lu：%@",
                       self.pluginId, callback, (unsigned long)failures, exceptionMessage]];
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorScript, @"E_PLUGIN_EXCEPTION",
                               @"%@ 抛出异常：%@", callback, exceptionMessage);
        }
        return NO;
    }

    if (durationMS > softMS) {
        self.budgetViolationCount = self.budgetViolationCount + 1;
        [self logLine:[NSString stringWithFormat:
                       @"plugin-budget %@ 的 %@ 耗时 %.1f ms（软预算 %.0f ms，第 %lu 次）",
                       self.pluginId, callback, durationMS, softMS,
                       (unsigned long)self.budgetViolationCount]];
        if (self.budgetViolationCount >= kA2PluginJSBudgetThreshold) {
            self.isCrashDisabled = YES;
            [self logLine:[NSString stringWithFormat:
                           @"已停用 %@：连续 %lu 次超过软预算",
                           self.pluginId, (unsigned long)self.budgetViolationCount]];
        }
    }

    id resultValue = nil;
    if (value != nil && !value.isUndefined) {
        @try {
            resultValue = value.isNull ? NSNull.null : [value toObject];
        } @catch (NSException *exception) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                   @"%@ 的返回值无法桥接：%@", callback,
                                   exception.reason ?: exception.name);
            }
            [self noteFailureForCallback:callback];
            return NO;
        }
    }

    NSError *resultError = nil;
    if (!A2JSValidateJSONResult(resultValue, &resultError)) {
        if (error) *error = resultError;
        self.lastErrorCode = A2JSErrorCode(resultError);
        self.lastErrorMessage = resultError.localizedDescription;
        [self noteFailureForCallback:callback];
        return NO;
    }

    [self clearFailureForCallback:callback];
    self.lastErrorCode = nil;
    self.lastErrorMessage = nil;
    if (result != NULL) *result = resultValue;
    return YES;
#endif
}

- (BOOL)evaluateInstanceGuardEvent:(NSString *)event
                          instance:(NSDictionary<NSString *, id> *)instance
                           changes:(NSDictionary<NSString *, id> *)changes
                             allow:(BOOL *)allow
                           message:(NSString * _Nullable * _Nullable)message
                             error:(NSError **)error {
    if (allow) *allow = YES;
    if (message) *message = nil;
    if (![self.grantedPermissions containsObject:@"instance.guard"]) return YES;
    if (![self.pluginDefinition isKindOfClass:JSValue.class]) return YES;
    JSValue *callback = self.pluginDefinition[event];
    if (callback == nil || callback.isUndefined || callback.isNull) return YES;

    NSArray *arguments = changes != nil ? @[ instance, changes ] : @[ instance ];
    id result = nil;
    NSError *callbackError = nil;
    BOOL ok = [self invokeCallbackNamed:event
                               arguments:arguments
                                  result:&result
                                   error:&callbackError];
    if (!ok) {
        // 超时 / 异常一律按允许（PLUGIN-SECURITY：guard 不能把启动锁死）。
        [self logLine:[NSString stringWithFormat:
                       @"[A2-PLUGIN-JS] instance.guard %@ error=%@ %@ ⇒ allow（按允许）",
                       event,
                       callbackError.userInfo[A2PluginErrorCodeKey] ?: @"E_UNKNOWN",
                       callbackError.localizedDescription ?: @"未知原因"]];
        return YES;
    }
    BOOL allowed = YES;
    NSString *reason = nil;
    if ([result isKindOfClass:NSDictionary.class]) {
        NSDictionary *dict = (NSDictionary *)result;
        id allowValue = dict[@"allow"];
        if ([allowValue isKindOfClass:NSNumber.class]) allowed = [allowValue boolValue];
        id messageValue = dict[@"message"];
        if ([messageValue isKindOfClass:NSString.class]) reason = messageValue;
    } else if ([result isKindOfClass:NSNumber.class]) {
        allowed = [result boolValue];
    }
    if (allow) *allow = allowed;
    if (message) *message = reason;
    [self logLine:[NSString stringWithFormat:
                   @"[A2-PLUGIN-JS] instance.guard %@ id=%@ allow=%d reason=%@",
                   event, instance[@"id"] ?: @"?", allowed ? 1 : 0, reason ?: @"-"]];
    return YES;
}

- (NSUInteger)noteFailureForCallback:(NSString *)callback {
    NSUInteger count = [self.callbackFailureCounts[callback] unsignedIntegerValue] + 1;
    self.callbackFailureCounts[callback] = @(count);
    self.consecutiveFailureCount = count;
    if (count >= kA2PluginJSFailureThreshold) {
        self.isCrashDisabled = YES;
        [self logLine:[NSString stringWithFormat:
                       @"已停用 %@：%@ 连续 %lu 次抛异常",
                       self.pluginId, callback, (unsigned long)count]];
    }
    return count;
}

- (void)clearFailureForCallback:(NSString *)callback {
    [self.callbackFailureCounts removeObjectForKey:callback ?: @""];
    self.consecutiveFailureCount = 0;
}

#pragma mark - 启动参数 / UI 写入

static BOOL A2JSHasCommandFlag(NSString *argument, NSString *flag) {
    for (NSString *rawToken in [argument componentsSeparatedByCharactersInSet:
                                NSCharacterSet.whitespaceAndNewlineCharacterSet]) {
        NSString *token = [rawToken lowercaseString];
        if (token.length == 0) continue;
        NSString *name = [token componentsSeparatedByString:@"="].firstObject ?: @"";
        if ([name isEqualToString:flag]) return YES;
    }
    return NO;
}

static BOOL A2JSContainsDangerousProperty(NSString *argument) {
    NSString *lower = [argument lowercaseString];
    NSRange range = [lower rangeOfString:@"-dminecraft.api."];
    if (range.location == NSNotFound) return NO;
    return [lower rangeOfString:@".host"].location != NSNotFound;
}

- (NSDictionary<NSString *, id> *)launchStateSnapshot {
    @synchronized(self) {
        return @{
            @"schemaVersion": @1,
            @"pluginId": self.pluginId ?: @"",
            @"properties": [self.pendingProperties copy] ?: @{},
            @"jvmArgs": [self.pendingJVMArgs copy] ?: @[],
            @"gameArgs": [self.pendingGameArgs copy] ?: @[],
            @"advancedArgs": [self.pendingAdvancedArgs copy] ?: @[],
            @"agents": [self.pendingAgents copy] ?: @[],
            @"classPathEntries": [self.pendingClassPathEntries copy] ?: @[],
            @"env": @{},
        };
    }
}

- (NSDictionary<NSString *, id> *)pendingLaunchState {
    return [self launchStateSnapshot];
}

- (void)publishLaunchState {
    A2PluginJSLaunchStateSink sink = self.launchStateSink;
    if (sink == nil) return;
    NSDictionary *snapshot = [self launchStateSnapshot];
    @try {
        sink(snapshot);
    } @catch (NSException *exception) {
        [self logLine:[NSString stringWithFormat:
                       @"launchStateSink 抛出异常（已隔离）：%@",
                       exception.reason ?: exception.name]];
    }
}

- (BOOL)applyLaunchPropertyNamed:(id)nameValue
                           value:(id)valueValue
                           error:(NSError **)error {
    if (![self.grantedPermissions containsObject:@"launch.properties"]) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_NOT_GRANTED",
                               @"没有 launch.properties 权限");
        }
        return NO;
    }
    NSString *name = A2JSSafeString(nameValue);
    NSString *value = A2JSSafeString(valueValue);
    if (name.length == 0 || name.length > 128 ||
        [name rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location != NSNotFound ||
        [name containsString:@"="] || [name containsString:@"\0"]) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                               @"属性名必须是 1～128 字符、不能含空白或等号");
        }
        return NO;
    }
    NSArray<NSString *> *prefixes = @[ @"fml.", @"forge.", @"neoforge.", @"mixin.",
                                       @"fabric.", @"quilt.", @"iris.", @"sodium." ];
    BOOL allowed = NO;
    for (NSString *prefix in prefixes) {
        if ([name hasPrefix:prefix]) { allowed = YES; break; }
    }
    if (!allowed) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                               @"属性名不在 mod 加载器前缀白名单内：%@", name);
        }
        return NO;
    }
    if (value == nil) value = @"";
    NSData *valueData = [value dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    if (valueData.length > kA2PluginJSLaunchPropertyValueMaxBytes ||
        [value containsString:@"\0"] ||
        [value rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                               @"属性值超过 2 KB 或含换行 / NUL");
        }
        return NO;
    }
    @synchronized(self) {
        if (self.pendingProperties[name] == nil &&
            self.pendingProperties.count >= kA2PluginJSLaunchPropertyMaxCount) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                                   @"启动属性最多 %lu 条",
                                   (unsigned long)kA2PluginJSLaunchPropertyMaxCount);
            }
            return NO;
        }
        NSUInteger totalBytes = 0;
        for (NSString *key in self.pendingProperties) {
            totalBytes += [key dataUsingEncoding:NSUTF8StringEncoding].length;
            totalBytes += [self.pendingProperties[key] dataUsingEncoding:NSUTF8StringEncoding].length;
        }
        NSUInteger delta = name.length + valueData.length;
        if (totalBytes + delta > kA2PluginJSLaunchTotalMaxBytes) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                                   @"启动属性总量超过 16 KB");
            }
            return NO;
        }
        self.pendingProperties[name] = value;
    }
    return YES;
}

- (BOOL)appendLaunchArgument:(id)argumentValue
                        kind:(NSString *)kind
                 destination:(NSMutableArray<NSString *> *)destination
                   error:(NSError **)error {
    NSString *required = [kind isEqualToString:@"jvm"] ? @"launch.args" : @"launch.gameArgs";
    if (![self.grantedPermissions containsObject:required]) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_NOT_GRANTED",
                               @"没有 %@ 权限", required);
        }
        return NO;
    }
    NSString *argument = A2JSSafeString(argumentValue);
    NSData *argumentData = [argument dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    if (argument.length == 0 || argumentData.length > kA2PluginJSLaunchArgMaxBytes ||
        [argument containsString:@"\0"] ||
        [argument rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                               @"参数必须非空、≤ 2 KB，且不能含换行 / NUL");
        }
        return NO;
    }

    NSString *lower = [argument lowercaseString];
    NSArray<NSString *> *protectedFlags = @[ @"--gamedir", @"--assetsdir", @"--version",
                                             @"--username", @"--uuid", @"--accesstoken",
                                             @"--assetindex", @"--userproperties" ];
    for (NSString *flag in protectedFlags) {
        if (A2JSHasCommandFlag(lower, flag)) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                   @"受保护参数不允许插件写入：%@", flag);
            }
            return NO;
        }
    }
    if (A2JSContainsDangerousProperty(argument)) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                               @"-Dminecraft.api.*.host 永远禁止插件写入");
        }
        return NO;
    }
    if ([kind isEqualToString:@"jvm"]) {
        if (![argument hasPrefix:@"-D"] || [argument rangeOfString:@"="].location == NSNotFound) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                   @"普通 addArg 只接受 -Dname=value；其它 flag 走 addAdvancedArg");
            }
            return NO;
        }
        if ([lower rangeOfString:@"-xbootclasspath"].location != NSNotFound ||
            [lower rangeOfString:@"--patch-module"].location != NSNotFound) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                   @"启动链注入类 / 模块参数在 P3b 不允许");
            }
            return NO;
        }
        BOOL classpathFlag = A2JSHasCommandFlag(lower, @"-cp") ||
                             A2JSHasCommandFlag(lower, @"-classpath") ||
                             A2JSHasCommandFlag(lower, @"--class-path");
        if (classpathFlag && ![self.grantedPermissions containsObject:@"launch.classpath"]) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                   @"写 classpath 另需 launch.classpath 权限");
            }
            return NO;
        }
        if (([lower rangeOfString:@"-javaagent"].location != NSNotFound ||
             [lower rangeOfString:@"-agentlib"].location != NSNotFound ||
             [lower rangeOfString:@"-agentpath"].location != NSNotFound ||
             [lower rangeOfString:@"-xrunjdwp"].location != NSNotFound) &&
            ![self.grantedPermissions containsObject:@"java.agent"]) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                   @"注入 agent 另需 java.agent 权限");
            }
            return NO;
        }
    }

    @synchronized(self) {
        if (destination.count >= kA2PluginJSLaunchArgsMaxCount) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                                   @"单类启动参数最多 %lu 条",
                                   (unsigned long)kA2PluginJSLaunchArgsMaxCount);
            }
            return NO;
        }
        NSUInteger totalBytes = argumentData.length;
        for (NSString *item in self.pendingJVMArgs) {
            totalBytes += [item dataUsingEncoding:NSUTF8StringEncoding].length;
        }
        for (NSString *item in self.pendingGameArgs) {
            totalBytes += [item dataUsingEncoding:NSUTF8StringEncoding].length;
        }
        if (totalBytes > kA2PluginJSLaunchTotalMaxBytes) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                                   @"启动参数总量超过 16 KB");
            }
            return NO;
        }
        [destination addObject:argument];
    }
    return YES;
}

- (NSUInteger)launchStateBytes {
    NSUInteger total = 0;
    for (NSString *key in self.pendingProperties) {
        total += [key dataUsingEncoding:NSUTF8StringEncoding].length;
        total += [self.pendingProperties[key] dataUsingEncoding:NSUTF8StringEncoding].length;
    }
    for (NSArray<NSString *> *list in @[ self.pendingJVMArgs, self.pendingGameArgs,
                                          self.pendingAdvancedArgs ]) {
        for (NSString *item in list) {
            total += [item dataUsingEncoding:NSUTF8StringEncoding].length;
        }
    }
    for (NSDictionary<NSString *, id> *item in self.pendingAgents) {
        total += [item[@"path"] dataUsingEncoding:NSUTF8StringEncoding].length;
        total += [item[@"options"] dataUsingEncoding:NSUTF8StringEncoding].length;
    }
    for (NSDictionary<NSString *, id> *item in self.pendingClassPathEntries) {
        total += [item[@"path"] dataUsingEncoding:NSUTF8StringEncoding].length;
    }
    return total;
}

- (BOOL)appendAdvancedLaunchArgument:(id)argumentValue error:(NSError **)error {
    if (![self.grantedPermissions containsObject:@"launch.args"] ||
        ![self.grantedPermissions containsObject:@"launch.args.advanced"]) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_NOT_GRANTED",
                               @"高级 JVM 参数需要同时具备 launch.args 与 launch.args.advanced");
        }
        return NO;
    }

    NSString *argument = A2JSSafeString(argumentValue);
    NSData *data = [argument dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    if (argument.length == 0 || data.length > kA2PluginJSLaunchAdvancedArgMaxBytes ||
        [argument containsString:@"\0"] ||
        [argument rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location != NSNotFound) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                               @"高级 JVM 参数必须非空、≤ 1 KB，且不能含空白 / NUL");
        }
        return NO;
    }

    static NSSet<NSString *> *allowed = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        allowed = [NSSet setWithArray:@[
            @"-ea", @"-enableassertions", @"-da", @"-disableassertions",
            @"-verbose:class", @"-verbose:gc", @"-verbose:jni",
            @"-Xcheck:jni", @"-Xrs", @"-Xshare:off", @"-Xshare:auto",
        ]];
    });
    if (![allowed containsObject:argument]) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                               @"高级 JVM 参数只接受宿主白名单内的诊断 / 断言开关：%@", argument);
        }
        return NO;
    }

    @synchronized(self) {
        if (self.pendingAdvancedArgs.count >= kA2PluginJSLaunchAdvancedMaxCount) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                                   @"高级 JVM 参数最多 %lu 条",
                                   (unsigned long)kA2PluginJSLaunchAdvancedMaxCount);
            }
            return NO;
        }
        if ([self.pendingAdvancedArgs containsObject:argument]) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                   @"高级 JVM 参数重复：%@", argument);
            }
            return NO;
        }
        if ([self launchStateBytes] + data.length > kA2PluginJSLaunchTotalMaxBytes) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                                   @"启动参数总量超过 16 KB");
            }
            return NO;
        }
        [self.pendingAdvancedArgs addObject:argument];
    }
    return YES;
}

- (BOOL)appendAgentAtPath:(id)pathValue options:(id)optionsValue error:(NSError **)error {
    if (![self.grantedPermissions containsObject:@"java.agent"]) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_NOT_GRANTED",
                               @"没有 java.agent 权限");
        }
        return NO;
    }
    NSString *scopedPath = A2JSSafeString(pathValue);
    if (![scopedPath hasPrefix:@"plugin:"]) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                               @"agent 只能引用本插件包内文件（plugin: 前缀）");
        }
        return NO;
    }
    NSString *options = A2JSSafeString(optionsValue) ?: @"";
    NSData *optionsData = [options dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    if (optionsData.length > kA2PluginJSLaunchAgentOptionsMaxBytes ||
        [options containsString:@"\0"] ||
        [options rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                               @"agent 选项必须 ≤ 256 字节，且不能含换行 / NUL");
        }
        return NO;
    }

    NSError *fileError = nil;
    NSDictionary *resolved = [A2PluginLaunchFileResolver resolveScopedPath:scopedPath
                                                               pluginRoot:self.rootDirectory
                                                                  gameDir:nil
                                                                 manifest:self.manifest
                                                           expectedSHA256:nil
                                                             expectedSize:nil
                                                       allowedExtensions:@[ @"jar" ]
                                                                maxBytes:kA2PluginJSLaunchFileMaxBytes
                                                                   error:&fileError];
    if (resolved == nil) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                               @"agent 文件校验失败：%@", fileError.localizedDescription ?: @"未知原因");
        }
        return NO;
    }

    @synchronized(self) {
        if (self.pendingAgents.count >= kA2PluginJSLaunchAgentMaxCount) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                                   @"agent 最多 %lu 个",
                                   (unsigned long)kA2PluginJSLaunchAgentMaxCount);
            }
            return NO;
        }
        for (NSDictionary *item in self.pendingAgents) {
            if ([item[@"path"] isEqualToString:resolved[@"path"]]) {
                if (error) {
                    *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                       @"agent 重复：%@", resolved[@"path"]);
                }
                return NO;
            }
        }
        NSUInteger delta = [resolved[@"path"] dataUsingEncoding:NSUTF8StringEncoding].length +
                           optionsData.length;
        if ([self launchStateBytes] + delta > kA2PluginJSLaunchTotalMaxBytes) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                                   @"启动参数总量超过 16 KB");
            }
            return NO;
        }
        [self.pendingAgents addObject:@{
            @"path": resolved[@"path"],
            @"scope": resolved[@"scope"],
            @"sha256": resolved[@"sha256"],
            @"size": resolved[@"size"],
            @"options": options,
        }];
    }
    return YES;
}

- (BOOL)appendClassPathEntry:(id)pathValue error:(NSError **)error {
    if (![self.grantedPermissions containsObject:@"launch.classpath"]) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_NOT_GRANTED",
                               @"没有 launch.classpath 权限");
        }
        return NO;
    }
    NSString *scopedPath = A2JSSafeString(pathValue);
    if (![A2PluginLaunchFileResolver isSafeScopedPath:scopedPath]) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                               @"classpath 条目必须是 plugin: 或 game: 下的安全相对路径");
        }
        return NO;
    }

    NSDictionary *resolved = nil;
    if ([scopedPath hasPrefix:@"plugin:"]) {
        NSError *fileError = nil;
        resolved = [A2PluginLaunchFileResolver resolveScopedPath:scopedPath
                                                      pluginRoot:self.rootDirectory
                                                         gameDir:nil
                                                        manifest:self.manifest
                                                  expectedSHA256:nil
                                                    expectedSize:nil
                                              allowedExtensions:@[ @"jar" ]
                                                       maxBytes:kA2PluginJSLaunchFileMaxBytes
                                                          error:&fileError];
        if (resolved == nil) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                   @"classpath 文件校验失败：%@",
                                   fileError.localizedDescription ?: @"未知原因");
            }
            return NO;
        }
    } else {
        NSString *relative = [scopedPath substringFromIndex:5];
        if (![[relative.pathExtension lowercaseString] isEqualToString:@"jar"]) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                   @"classpath 条目只接受 .jar 文件");
            }
            return NO;
        }
        // 游戏目录由启动链在消费快照时重新校验；运行时只固定 scope/path 形状。
        resolved = @{ @"scope": @"game", @"path": relative, @"sha256": @"", @"size": @0 };
    }

    @synchronized(self) {
        if (self.pendingClassPathEntries.count >= kA2PluginJSLaunchClassPathMaxCount) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                                   @"classpath 条目最多 %lu 条",
                                   (unsigned long)kA2PluginJSLaunchClassPathMaxCount);
            }
            return NO;
        }
        for (NSDictionary *item in self.pendingClassPathEntries) {
            if ([item[@"scope"] isEqualToString:resolved[@"scope"]] &&
                [item[@"path"] isEqualToString:resolved[@"path"]]) {
                if (error) {
                    *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                       @"classpath 条目重复：%@", scopedPath);
                }
                return NO;
            }
        }
        NSUInteger delta = [resolved[@"path"] dataUsingEncoding:NSUTF8StringEncoding].length;
        if ([self launchStateBytes] + delta > kA2PluginJSLaunchTotalMaxBytes) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                                   @"启动参数总量超过 16 KB");
            }
            return NO;
        }
        [self.pendingClassPathEntries addObject:@{
            @"path": resolved[@"path"],
            @"scope": resolved[@"scope"],
            @"sha256": resolved[@"sha256"] ?: @"",
            @"size": resolved[@"size"] ?: @0,
        }];
    }
    return YES;
}

- (BOOL)toastMessage:(id)messageValue error:(NSError **)error {
    NSString *message = A2JSSafeString(messageValue) ?: @"";
    message = [message stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSData *data = [message dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    if (message.length == 0 || data.length > kA2PluginJSToastMaxBytes) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                               @"toast 文案必须非空且 ≤ 512 字节");
        }
        return NO;
    }
    message = [message stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    message = [message stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    A2PluginJSToastSink sink = self.toastSink;
    if (sink != nil) {
        @try {
            sink(message);
        } @catch (NSException *exception) {
            [self logLine:[NSString stringWithFormat:
                           @"toastSink 抛出异常（已隔离）：%@",
                           exception.reason ?: exception.name]];
        }
    } else {
        [self logLine:[NSString stringWithFormat:@"toast：%@", message]];
    }
    return YES;
}

#pragma mark - 能力桥

#if A2_PLUGIN_HAS_JSCORE
- (JSValue *)bridgeReplyForOperation:(JSValue *)operation
                             payload:(JSValue *)payload
                             context:(JSContext *)context {
    NSString *op = operation.isString ? operation.toString : @"";
    id payloadObject = nil;
    @try {
        payloadObject = payload.isUndefined || payload.isNull ? nil : [payload toObject];
    } @catch (NSException *exception) {
        payloadObject = nil;
    }
    NSDictionary *arguments = A2JSPayloadDictionary(payloadObject);

    NSError *error = nil;
    id value = [self valueForOperation:op arguments:arguments error:&error];
    if (error != nil) {
        NSDictionary *reply = @{
            @"ok": @NO,
            @"error": @{
                @"code": A2JSErrorCode(error),
                @"message": error.localizedDescription ?: @"插件 API 调用失败",
            },
        };
        return [JSValue valueWithObject:reply inContext:context];
    }
    NSDictionary *reply = @{
        @"ok": @YES,
        @"value": value ?: NSNull.null,
    };
    return [JSValue valueWithObject:reply inContext:context];
}

- (nullable id)valueForOperation:(NSString *)operation
                       arguments:(NSDictionary<NSString *, id> *)arguments
                           error:(NSError **)error {
    if ([operation isEqualToString:@"log"]) {
        NSString *message = A2JSSafeString(arguments[@"message"]) ?: @"";
        [self logLine:message];
        return NSNull.null;
    }
    if ([operation isEqualToString:@"ui.toast"]) {
        return [self toastMessage:arguments[@"message"] error:error] ? NSNull.null : nil;
    }
    if ([operation isEqualToString:@"i18n.t"]) {
        NSString *key = A2JSSafeString(arguments[@"key"]) ?: @"";
        NSDictionary *params = A2JSPayloadDictionary(arguments[@"params"]);
        return [self localizedStringForKey:key params:params];
    }
    if ([operation isEqualToString:@"settings.get"]) {
        NSString *key = A2JSSafeString(arguments[@"key"]);
        if (key.length == 0 || key.length > 128) {
            if (error) {
                *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                   @"settings.get 的 key 必须是 1～128 字符");
            }
            return nil;
        }
        A2PluginJSSettingsValueProvider provider = self.settingsValueProvider;
        if (provider == nil) return NSNull.null;
        id value = provider(self.pluginId, key);
        return value ?: NSNull.null;
    }
    if ([operation isEqualToString:@"storage.get"]) {
        NSString *key = [self storageKeyFromArguments:arguments error:error];
        if (!key) return nil;
        [self loadStorageIfNeeded];
        return self.storage[key] ?: NSNull.null;
    }
    if ([operation isEqualToString:@"storage.set"]) {
        NSString *key = [self storageKeyFromArguments:arguments error:error];
        if (!key) return nil;
        return [self storeValue:arguments[@"value"] forKey:key error:error] ? NSNull.null : nil;
    }
    if ([operation isEqualToString:@"storage.remove"]) {
        NSString *key = [self storageKeyFromArguments:arguments error:error];
        if (!key) return nil;
        return [self removeStorageValueForKey:key error:error] ? NSNull.null : nil;
    }
    if ([operation isEqualToString:@"storage.keys"]) {
        [self loadStorageIfNeeded];
        return [self.storage.allKeys sortedArrayUsingSelector:@selector(compare:)];
    }
    if ([operation isEqualToString:@"crypto.digest"]) {
        return [self digestString:arguments[@"algo"] data:arguments[@"data"] error:error];
    }
    if ([operation isEqualToString:@"crypto.randomBytes"]) {
        return [self randomBytesWithCount:arguments[@"count"] error:error];
    }
    if ([operation isEqualToString:@"paths.token"]) {
        NSString *kind = A2JSSafeString(arguments[@"kind"]) ?: @"";
        NSString *name = A2JSSafeString(arguments[@"name"]) ?: @"";
        return [self tokenForKind:kind name:name error:error] ?: nil;
    }
    if ([operation isEqualToString:@"files.list"]) {
        return [self listToken:A2JSSafeString(arguments[@"token"]) error:error];
    }
    if ([operation isEqualToString:@"files.stat"]) {
        return [self statToken:A2JSSafeString(arguments[@"token"]) error:error];
    }
    if ([operation isEqualToString:@"files.read"]) {
        return [self readToken:A2JSSafeString(arguments[@"token"])
                      encoding:A2JSSafeString(arguments[@"encoding"]) ?: @"utf8"
                         error:error];
    }
    if ([operation isEqualToString:@"files.remove"]) {
        return [self removeToken:A2JSSafeString(arguments[@"token"]) error:error]
                   ? NSNull.null : nil;
    }
    if ([operation isEqualToString:@"files.writeGame"]) {
        return [self writeGameToken:A2JSSafeString(arguments[@"token"])
                               data:A2JSSafeString(arguments[@"data"])
                           encoding:A2JSSafeString(arguments[@"encoding"]) ?: @"utf8"
                              error:error] ? NSNull.null : nil;
    }
    if ([operation isEqualToString:@"files.export"]) {
        return [self exportToken:A2JSSafeString(arguments[@"token"])
                    suggestedName:A2JSSafeString(arguments[@"suggestedName"])
                             mime:A2JSSafeString(arguments[@"mime"])
                            error:error] ? NSNull.null : nil;
    }
    if ([operation isEqualToString:@"archive.list"]) {
        return [self archiveListToken:A2JSSafeString(arguments[@"token"]) error:error];
    }
    if ([operation isEqualToString:@"archive.extract"]) {
        return [self archiveExtractToken:A2JSSafeString(arguments[@"token"])
                               entryName:A2JSSafeString(arguments[@"entryName"])
                               destToken:A2JSSafeString(arguments[@"destToken"])
                               overwrite:[arguments[@"overwrite"] boolValue]
                                   error:error] ? NSNull.null : nil;
    }
    if ([operation isEqualToString:@"archive.create"]) {
        return [self archiveCreateWithArguments:arguments error:error];
    }
    if ([operation isEqualToString:@"net.request"]) {
        return [self networkRequestWithArguments:arguments error:error];
    }
    if ([operation isEqualToString:@"download.addSource"]) {
        return [self addDownloadSourceWithArguments:arguments error:error];
    }
    if ([operation isEqualToString:@"download.fetchToFile"]) {
        return [self fetchToFileWithArguments:arguments error:error];
    }
    if ([operation isEqualToString:@"download.cancel"]) {
        return [self cancelDownloadJob:A2JSSafeString(arguments[@"jobId"])
                                 error:error] ? NSNull.null : nil;
    }
    if ([operation isEqualToString:@"download.listJobs"]) {
        return [self downloadJobList];
    }
    if ([operation isEqualToString:@"instance.list"]) {
        return [self.dataProvider a2_instanceList] ?: @[];
    }
    if ([operation isEqualToString:@"instance.get"]) {
        NSString *identifier = A2JSSafeString(arguments[@"id"]) ?: @"";
        return [self.dataProvider a2_instanceWithId:identifier] ?: NSNull.null;
    }
    if ([operation isEqualToString:@"version.list"]) {
        return [self.dataProvider a2_versionList] ?: @[];
    }
    if ([operation isEqualToString:@"version.current"]) {
        return [self.dataProvider a2_currentVersion] ?: NSNull.null;
    }
    if ([operation isEqualToString:@"version.get"]) {
        NSString *identifier = A2JSSafeString(arguments[@"id"]) ?: @"";
        NSArray<NSDictionary<NSString *, id> *> *versions =
            [self.dataProvider a2_versionList] ?: @[];
        for (NSDictionary *item in versions) {
            if ([item[@"id"] isEqual:identifier]) return item;
        }
        return NSNull.null;
    }
    if ([operation isEqualToString:@"launch.isGranted"]) {
        NSString *permission = A2JSSafeString(arguments[@"id"]) ?: @"";
        return @([self.grantedPermissions containsObject:permission]);
    }
    if ([operation isEqualToString:@"launch.state"]) {
        NSArray *permissions =
            [self.grantedPermissions.allObjects sortedArrayUsingSelector:@selector(compare:)];
        NSDictionary *pending = [self launchStateSnapshot];
        return @{
            @"permissions": permissions,
            @"pending": @{
                @"properties": pending[@"properties"] ?: @{},
                @"jvmArgs": pending[@"jvmArgs"] ?: @[],
                @"gameArgs": pending[@"gameArgs"] ?: @[],
                @"advancedArgs": pending[@"advancedArgs"] ?: @[],
                @"agents": pending[@"agents"] ?: @[],
                @"classPathEntries": pending[@"classPathEntries"] ?: @[],
                @"env": @{},
            },
        };
    }
    if ([operation isEqualToString:@"launch.setProperty"]) {
        if (![self applyLaunchPropertyNamed:arguments[@"name"]
                                      value:arguments[@"value"]
                                      error:error]) {
            return nil;
        }
        [self publishLaunchState];
        return NSNull.null;
    }
    if ([operation isEqualToString:@"launch.addArg"]) {
        if (![self appendLaunchArgument:arguments[@"arg"]
                                   kind:@"jvm"
                            destination:self.pendingJVMArgs
                                  error:error]) {
            return nil;
        }
        [self publishLaunchState];
        return NSNull.null;
    }
    if ([operation isEqualToString:@"launch.addGameArg"]) {
        if (![self appendLaunchArgument:arguments[@"arg"]
                                   kind:@"game"
                            destination:self.pendingGameArgs
                                  error:error]) {
            return nil;
        }
        [self publishLaunchState];
        return NSNull.null;
    }
    if ([operation isEqualToString:@"launch.addAdvancedArg"]) {
        if (![self appendAdvancedLaunchArgument:arguments[@"arg"] error:error]) {
            return nil;
        }
        [self publishLaunchState];
        return NSNull.null;
    }
    if ([operation isEqualToString:@"launch.addAgent"]) {
        if (![self appendAgentAtPath:arguments[@"path"]
                             options:arguments[@"options"]
                               error:error]) {
            return nil;
        }
        [self publishLaunchState];
        return NSNull.null;
    }
    if ([operation isEqualToString:@"launch.addClassPathEntry"]) {
        if (![self appendClassPathEntry:arguments[@"path"] error:error]) {
            return nil;
        }
        [self publishLaunchState];
        return NSNull.null;
    }

    if (error) {
        *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_NOT_SUPPORTED",
                           @"P3a 不提供 air2.%s：%@", operation.UTF8String,
                           @"写操作 / 网络 / 页面模型留到后续里程碑");
    }
    return nil;
}
#endif

#pragma mark - 只读数据 / 存储 / 文件

- (NSString *)localizedStringForKey:(NSString *)key params:(NSDictionary *)params {
    [self loadLocaleIfNeeded];
    NSString *value = self.localeTable[key];
    if (![value isKindOfClass:NSString.class]) return key ?: @"";
    if (![params isKindOfClass:NSDictionary.class]) return value;
    NSMutableString *result = [value mutableCopy];
    for (NSString *name in params) {
        id replacement = params[name];
        NSString *text = [replacement isKindOfClass:NSString.class]
            ? (NSString *)replacement : [replacement description];
        [result replaceOccurrencesOfString:[NSString stringWithFormat:@"{%@}", name]
                                withString:text ?: @""
                                   options:0
                                     range:NSMakeRange(0, result.length)];
    }
    return result;
}

- (void)loadLocaleIfNeeded {
    if (self.localeLoaded) return;
    self.localeLoaded = YES;
    self.localeTable = @{};
    NSDictionary<NSString *, NSString *> *locales = self.manifest.locales;
    if (locales.count == 0) return;

    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    NSString *preferred = NSLocale.preferredLanguages.firstObject;
    if (preferred.length > 0) {
        [candidates addObject:preferred];
        NSArray *parts = [preferred componentsSeparatedByString:@"-"];
        if (parts.count > 1) {
            [candidates addObject:[parts[0] stringByAppendingFormat:@"-%@", parts[1]]];
        }
        if (parts.count > 0) [candidates addObject:parts[0]];
    }
    [candidates addObject:@"en"];
    for (NSString *tag in locales) [candidates addObject:tag];

    for (NSString *candidate in candidates) {
        NSString *path = nil;
        for (NSString *tag in locales) {
            if ([tag caseInsensitiveCompare:candidate] == NSOrderedSame ||
                [tag hasPrefix:[candidate stringByAppendingString:@"-"]]) {
                path = locales[tag];
                break;
            }
        }
        if (path == nil) continue;
        if (A2PluginInspectPackagePath(path, 255) != A2PluginPathVerdictOK) continue;
        NSString *full = [self.rootDirectory stringByAppendingPathComponent:path];
        NSData *data = [NSData dataWithContentsOfFile:full];
        if (data.length == 0) continue;
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if ([json isKindOfClass:NSDictionary.class]) {
            self.localeTable = (NSDictionary *)json;
            return;
        }
    }
}

- (NSString *)storageFilePath {
    return [[self.rootDirectory stringByAppendingPathComponent:@"data"]
            stringByAppendingPathComponent:@"storage.json"];
}

- (void)loadStorageIfNeeded {
    if (self.storageLoaded) return;
    self.storageLoaded = YES;
    self.storage = [NSMutableDictionary dictionary];
    NSData *data = [NSData dataWithContentsOfFile:self.storageFilePath];
    if (data.length == 0) return;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if ([json isKindOfClass:NSDictionary.class]) {
        self.storage = [(NSDictionary *)json mutableCopy];
    }
}

- (nullable NSString *)storageKeyFromArguments:(NSDictionary *)arguments error:(NSError **)error {
    NSString *key = A2JSSafeString(arguments[@"key"]);
    if (key.length == 0 || key.length > 256) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                               @"storage 的 key 必须是 1～256 字符的字符串");
        }
        return nil;
    }
    return key;
}

- (BOOL)saveStorageWithError:(NSError **)error {
    NSError *jsonError = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:self.storage
                                                   options:NSJSONWritingSortedKeys
                                                     error:&jsonError];
    if (data == nil) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                               @"storage 值无法序列化：%@",
                               jsonError.localizedDescription ?: @"未知原因");
        }
        return NO;
    }
    if (data.length > kA2PluginJSStorageTotalMaxBytes) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                               @"storage 总量 %lu 字节，超过 1 MB", (unsigned long)data.length);
        }
        return NO;
    }
    NSString *directory = [self.storageFilePath stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    NSError *writeError = nil;
    if (![data writeToFile:self.storageFilePath options:NSDataWritingAtomic error:&writeError]) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorEntry, @"E_IO",
                               @"storage 写盘失败：%@",
                               writeError.localizedDescription ?: @"未知原因");
        }
        return NO;
    }
    return YES;
}

- (BOOL)storeValue:(id)value forKey:(NSString *)key error:(NSError **)error {
    id safeValue = value ?: NSNull.null;
    if (!A2JSIsJSONValue(safeValue)) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                               @"storage 只接受 JSON 值");
        }
        return NO;
    }
    NSError *jsonError = nil;
    NSData *valueData = [NSJSONSerialization dataWithJSONObject:safeValue
                                                       options:NSJSONWritingFragmentsAllowed
                                                         error:&jsonError];
    if (valueData == nil || valueData.length > kA2PluginJSStorageKeyMaxBytes) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                               @"storage 单键超过 64 KB 或无法序列化");
        }
        return NO;
    }
    [self loadStorageIfNeeded];
    NSMutableDictionary *candidate = [self.storage mutableCopy];
    candidate[key] = safeValue;
    self.storage = candidate;
    if (![self saveStorageWithError:error]) {
        self.storageLoaded = NO;
        self.storage = nil;
        return NO;
    }
    return YES;
}

- (BOOL)removeStorageValueForKey:(NSString *)key error:(NSError **)error {
    [self loadStorageIfNeeded];
    NSMutableDictionary *candidate = [self.storage mutableCopy];
    [candidate removeObjectForKey:key];
    self.storage = candidate;
    if (![self saveStorageWithError:error]) {
        self.storageLoaded = NO;
        self.storage = nil;
        return NO;
    }
    return YES;
}

- (nullable NSString *)digestString:(id)algoValue data:(id)dataValue error:(NSError **)error {
    NSString *algo = A2JSSafeString(algoValue) ?: @"sha256";
    NSString *data = A2JSSafeString(dataValue) ?: @"";
    NSData *bytes = [data dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    unsigned char digest[CC_SHA512_DIGEST_LENGTH];
    CC_LONG length = 0;
    if ([algo isEqualToString:@"sha1"]) {
        CC_SHA1(bytes.bytes, (CC_LONG)bytes.length, digest);
        length = CC_SHA1_DIGEST_LENGTH;
    } else if ([algo isEqualToString:@"sha256"]) {
        CC_SHA256(bytes.bytes, (CC_LONG)bytes.length, digest);
        length = CC_SHA256_DIGEST_LENGTH;
    } else if ([algo isEqualToString:@"sha512"]) {
        CC_SHA512(bytes.bytes, (CC_LONG)bytes.length, digest);
        length = CC_SHA512_DIGEST_LENGTH;
    } else {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                               @"crypto.digest 只支持 sha1 / sha256 / sha512");
        }
        return nil;
    }
    NSMutableString *hex = [NSMutableString stringWithCapacity:length * 2];
    for (CC_LONG i = 0; i < length; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

- (nullable NSString *)randomBytesWithCount:(id)countValue error:(NSError **)error {
    NSInteger count = [countValue respondsToSelector:@selector(integerValue)]
        ? [countValue integerValue] : -1;
    if (count < 0 || count > 64) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                               @"crypto.randomBytes 的 n 必须在 0～64 之间");
        }
        return nil;
    }
    if (count == 0) return @"";
    uint8_t buffer[64];
    if (SecRandomCopyBytes(kSecRandomDefault, (size_t)count, buffer) != errSecSuccess) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorEntry, @"E_IO",
                               @"crypto.randomBytes 取随机数失败");
        }
        return nil;
    }
    NSData *data = [NSData dataWithBytes:buffer length:(NSUInteger)count];
    return [data base64EncodedStringWithOptions:0];
}

#pragma mark - 文件 token

/// 安全相对路径：空串表示根；拒绝绝对路径 / 反斜杠 / 控制字符 / `.` / `..` / 空段。
static BOOL A2PluginSafeRelativePath(NSString *path) {
    if (![path isKindOfClass:NSString.class]) return NO;
    if (path.length == 0) return YES;
    if (path.length > 512) return NO;
    if ([path hasPrefix:@"/"] || [path hasPrefix:@"~"]) return NO;
    if ([path containsString:@"\\"]) return NO;
    for (NSString *part in [path componentsSeparatedByString:@"/"]) {
        if (part.length == 0) return NO;
        if ([part isEqualToString:@"."] || [part isEqualToString:@".."]) return NO;
        if ([part rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location
            != NSNotFound) {
            return NO;
        }
        if ([part hasSuffix:@" "] || [part hasSuffix:@"."]) return NO;
    }
    return YES;
}

static BOOL A2PluginPathStartsWith(NSString *path, NSString *prefix) {
    return [path isEqualToString:prefix] ||
           [path hasPrefix:[prefix stringByAppendingString:@"/"]];
}

static BOOL A2PluginGameReadPathAllowed(NSString *relative) {
    if (relative.length == 0) return YES;
    NSString *first = [relative componentsSeparatedByString:@"/"].firstObject;
    static NSSet<NSString *> *allowed = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        allowed = [NSSet setWithArray:@[@"options.txt", @"config", @"logs", @"mods",
                                        @"resourcepacks", @"shaderpacks", @"saves",
                                        @"schematics"]];
    });
    return [allowed containsObject:first];
}

static BOOL A2PluginGameConfigPathAllowed(NSString *relative) {
    if (relative.length == 0) return NO;
    if ([relative isEqualToString:@"options.txt"] ||
        [relative isEqualToString:@"servers.dat"]) return YES;
    if (A2PluginPathStartsWith(relative, @"config")) return YES;
    if (A2PluginPathStartsWith(relative, @"mods")) {
        if ([relative isEqualToString:@"mods"]) return YES;   // 目录 token：用于建目录
        return [relative.pathExtension.lowercaseString isEqualToString:@"toml"];
    }
    return NO;
}

static BOOL A2PluginGameContentPathAllowed(NSString *relative) {
    if (relative.length == 0) return NO;
    NSString *first = [relative componentsSeparatedByString:@"/"].firstObject;
    static NSSet<NSString *> *allowed = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        allowed = [NSSet setWithArray:@[@"mods", @"resourcepacks", @"shaderpacks",
                                        @"saves", @"schematics"]];
    });
    return [allowed containsObject:first];
}

/// 把目录条目拼到目标 token 根下（entryName 已经过 A2PluginSafeRelativePath）。
static NSString *A2PluginArchiveEntryPath(NSString *destRoot, NSString *entryName) {
    return entryName.length ? [destRoot stringByAppendingPathComponent:entryName] : destRoot;
}

- (NSString *)registerTokenWithRoot:(NSString *)root
                           relative:(NSString *)relative
                               kind:(NSString *)kind
                         canWriteIt:(BOOL)canWriteIt
                        writeCategory:(NSString *)writeCategory
                          exportable:(BOOL)exportable {
    A2PluginPathToken *entry = [A2PluginPathToken new];
    entry.rootPath = root ?: @"";
    entry.relative = relative ?: @"";
    entry.kind = kind ?: @"";
    entry.canRead = YES;
    entry.canWrite = canWriteIt;
    entry.writeCategory = writeCategory;
    entry.exportable = exportable;
    NSString *handle = [@"tok:" stringByAppendingString:
                        NSUUID.UUID.UUIDString.lowercaseString];
    self.fileTokens[handle] = entry;
    return handle;
}

- (nullable A2PluginPathToken *)tokenEntryForHandle:(NSString *)token {
    if (token.length == 0) return nil;
    return self.fileTokens[token];
}

- (NSString *)pluginTemporaryDirectory {
    return [[NSTemporaryDirectory() stringByAppendingPathComponent:@"Air2PluginTmp"]
            stringByAppendingPathComponent:self.pluginId];
}

- (NSDictionary<NSString *, NSString *> *)basePathTokensDictionary {
    NSDictionary<NSString *, NSString *> *roots = @{
        @"pluginData": [self.rootDirectory stringByAppendingPathComponent:@"data"],
        @"pluginCache": [self.rootDirectory stringByAppendingPathComponent:@"cache"],
        @"pluginAsset": [self.rootDirectory stringByAppendingPathComponent:@"assets"],
        @"tmp": [self pluginTemporaryDirectory],
    };
    for (NSString *kind in roots) {
        if (self.basePathTokens[kind].length > 0) continue;
        BOOL writable = ![kind isEqualToString:@"pluginAsset"];
        self.basePathTokens[kind] =
            [self registerTokenWithRoot:roots[kind] relative:@"" kind:kind
                             canWriteIt:writable writeCategory:nil exportable:YES];
    }
    return [self.basePathTokens copy];
}

- (nullable NSString *)pathForTokenEntry:(A2PluginPathToken *)entry
                                   error:(NSError **)error {
    if (entry == nil || entry.rootPath.length == 0) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                               @"无效的文件 token");
        }
        return nil;
    }
    NSString *root = [entry.rootPath stringByStandardizingPath];
    NSString *candidate = entry.relative.length > 0
        ? [root stringByAppendingPathComponent:entry.relative] : root;
    candidate = [candidate stringByStandardizingPath];
    if (!A2PluginPathStartsWith(candidate, root)) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                               @"文件 token 跑出了目标根目录");
        }
        return nil;
    }
    NSString *resolvedRoot = [root stringByResolvingSymlinksInPath];
    NSString *resolvedCandidate = [candidate stringByResolvingSymlinksInPath];
    if (!A2PluginPathStartsWith(resolvedCandidate, resolvedRoot)) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                               @"文件 token 指向了符号链接逃逸路径");
        }
        return nil;
    }
    return candidate;
}

- (nullable NSString *)pathForToken:(NSString *)token
                         requireRead:(BOOL)requireRead
                        requireWrite:(BOOL)requireWrite
                              error:(NSError **)error {
    A2PluginPathToken *entry = [self tokenEntryForHandle:token];
    if (entry == nil) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                               @"无效的文件 token（不是本插件实例生成的）");
        }
        return nil;
    }
    if (requireRead && !entry.canRead) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                               @"该 token 没有读权限");
        }
        return nil;
    }
    if (requireWrite && !entry.canWrite) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                               @"该 token 没有写权限");
        }
        return nil;
    }
    return [self pathForTokenEntry:entry error:error];
}

- (nullable NSString *)tokenForKind:(NSString *)kind
                               name:(NSString *)name
                              error:(NSError **)error {
    if (kind.length == 0) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                      @"paths.token 缺 kind");
        return nil;
    }
    NSString *relative = name ?: @"";
    if (!A2PluginSafeRelativePath(relative)) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                      @"路径 token 参数不合法（绝对路径 / .. / 反斜杠）");
        return nil;
    }

    NSDictionary<NSString *, NSString *> *base = [self basePathTokensDictionary];
    if ([kind isEqualToString:@"pluginData"] ||
        [kind isEqualToString:@"pluginCache"] ||
        [kind isEqualToString:@"pluginAsset"] ||
        [kind isEqualToString:@"tmp"]) {
        if (relative.length == 0) return base[kind];
        A2PluginPathToken *root = self.fileTokens[base[kind]];
        if (root == nil) return nil;
        return [self registerTokenWithRoot:root.rootPath relative:relative kind:kind
                                canWriteIt:root.canWrite writeCategory:nil exportable:YES];
    }

    BOOL gameRead = [self.grantedPermissions containsObject:@"files.game.read"];
    BOOL configWrite = [self.grantedPermissions containsObject:@"files.game.write.config"];
    BOOL contentWrite = [self.grantedPermissions containsObject:@"files.game.write.content"];
    BOOL exportPermission = [self.grantedPermissions containsObject:@"files.export"];

    if ([kind isEqualToString:@"gameRead"]) {
        if (!gameRead) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                          @"缺少 files.game.read");
            return nil;
        }
        if (!A2PluginGameReadPathAllowed(relative)) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                          @"该路径不在 files.game.read 白名单");
            return nil;
        }
        if (self.gameDirectory.length == 0) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_NOT_SUPPORTED",
                                          @"宿主没有提供当前游戏目录");
            return nil;
        }
        return [self registerTokenWithRoot:self.gameDirectory relative:relative
                                      kind:kind canWriteIt:NO writeCategory:nil exportable:YES];
    }
    if ([kind isEqualToString:@"gameDir"]) {
        if (!gameRead && !configWrite && !contentWrite) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                          @"缺少游戏目录权限");
            return nil;
        }
        if (self.gameDirectory.length == 0) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_NOT_SUPPORTED",
                                          @"宿主没有提供当前游戏目录");
            return nil;
        }
        return [self registerTokenWithRoot:self.gameDirectory relative:@"" kind:kind
                                canWriteIt:NO writeCategory:nil exportable:YES];
    }
    if ([kind isEqualToString:@"gameConfig"] || [kind isEqualToString:@"gameContent"]) {
        BOOL isConfig = [kind isEqualToString:@"gameConfig"];
        if (isConfig ? !configWrite : !contentWrite) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                          isConfig ? @"缺少 files.game.write.config"
                                                   : @"缺少 files.game.write.content");
            return nil;
        }
        BOOL allowed = isConfig ? A2PluginGameConfigPathAllowed(relative)
                                : A2PluginGameContentPathAllowed(relative);
        if (!allowed) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                          @"该路径不在对应游戏文件写白名单");
            return nil;
        }
        if (self.gameDirectory.length == 0) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_NOT_SUPPORTED",
                                          @"宿主没有提供当前游戏目录");
            return nil;
        }
        return [self registerTokenWithRoot:self.gameDirectory relative:relative kind:kind
                                canWriteIt:YES
                             writeCategory:(isConfig ? @"config" : @"content")
                               exportable:YES];
    }
    if ([kind isEqualToString:@"instanceDir"]) {
        if (!gameRead && !configWrite && !contentWrite) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                          @"缺少实例目录权限");
            return nil;
        }
        NSString *root = self.instanceDirectoryResolver ? self.instanceDirectoryResolver(relative) : nil;
        if (root.length == 0) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_NOT_SUPPORTED",
                                          @"宿主没有提供该实例目录");
            return nil;
        }
        return [self registerTokenWithRoot:root relative:@"" kind:kind
                                canWriteIt:NO writeCategory:nil exportable:YES];
    }
    if ([kind isEqualToString:@"export"]) {
        if (!exportPermission) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                          @"缺少 files.export");
            return nil;
        }
        NSString *root = [[NSTemporaryDirectory()
                           stringByAppendingPathComponent:@"Air2PluginExport"]
                          stringByAppendingPathComponent:self.pluginId];
        [[NSFileManager defaultManager] createDirectoryAtPath:root
                                  withIntermediateDirectories:YES attributes:nil error:NULL];
        return [self registerTokenWithRoot:root relative:relative kind:kind
                                canWriteIt:YES writeCategory:nil exportable:YES];
    }

    if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                  @"未知 paths.token kind：%@", kind);
    return nil;
}


- (BOOL)writeGameToken:(NSString *)token
                  data:(NSString *)data
              encoding:(NSString *)encoding
                 error:(NSError **)error {
    A2PluginPathToken *entry = [self tokenEntryForHandle:token];
    if (entry == nil) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                      @"无效的文件 token");
        return NO;
    }
    if (!entry.canWrite || entry.writeCategory.length == 0) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                      @"该 token 不是游戏写入 token");
        return NO;
    }
    NSString *permission = [@"files.game.write." stringByAppendingString:entry.writeCategory];
    if (![self.grantedPermissions containsObject:permission]) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                      @"缺少 %@", permission);
        return NO;
    }
    if (![encoding isEqualToString:@"utf8"] && ![encoding isEqualToString:@"base64"]) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                      @"编码只支持 utf8 / base64");
        return NO;
    }
    NSData *bytes = nil;
    if ([encoding isEqualToString:@"base64"]) {
        bytes = [[NSData alloc] initWithBase64EncodedString:data ?: @""
                                                     options:0];
        if (bytes == nil) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                          @"base64 数据不合法");
            return NO;
        }
    } else {
        bytes = [data ?: @"" dataUsingEncoding:NSUTF8StringEncoding];
        if (bytes == nil) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                          @"不是 UTF-8 字符串");
            return NO;
        }
    }
    unsigned long long limit = [entry.writeCategory isEqualToString:@"config"]
        ? kA2PluginJSGameConfigWriteMaxBytes : kA2PluginJSGameContentWriteMaxBytes;
    if (bytes.length > limit) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                                      @"写入 %lu 字节，超过上限 %llu 字节",
                                      (unsigned long)bytes.length, limit);
        return NO;
    }
    NSString *path = [self pathForTokenEntry:entry error:error];
    if (path == nil) return NO;
    BOOL isDir = NO;
    if ([[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir] && isDir) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                      @"写入目标是目录：%@", entry.relative);
        return NO;
    }
    NSString *parent = path.stringByDeletingLastPathComponent;
    [[NSFileManager defaultManager] createDirectoryAtPath:parent
                              withIntermediateDirectories:YES attributes:nil error:NULL];
    // 写入前再做一次符号链接复核（父目录可能在 token 创建后才被换成链接）。
    NSString *resolvedRoot = [entry.rootPath stringByResolvingSymlinksInPath];
    NSString *resolvedParent = [parent stringByResolvingSymlinksInPath];
    if (!A2PluginPathStartsWith(resolvedParent, resolvedRoot)) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                      @"写入路径发生符号链接逃逸");
        return NO;
    }
    NSError *writeError = nil;
    if (![bytes writeToFile:path options:NSDataWritingAtomic error:&writeError]) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorEntry, @"E_IO",
                                      @"写游戏文件失败：%@",
                                      writeError.localizedDescription ?: @"未知原因");
        return NO;
    }
    [self logLine:[NSString stringWithFormat:
                   @"[A2-PLUGIN-JS] files.writeGame kind=%@ bytes=%lu",
                   entry.writeCategory, (unsigned long)bytes.length]];
    return YES;
}

- (BOOL)exportToken:(NSString *)token
       suggestedName:(NSString *)suggestedName
                mime:(NSString *)mime
               error:(NSError **)error {
    NSString *path = [self pathForToken:token requireRead:YES requireWrite:NO error:error];
    if (path == nil) return NO;
    if (![self.grantedPermissions containsObject:@"files.export"]) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                      @"缺少 files.export");
        return NO;
    }
    NSDictionary<NSFileAttributeKey, id> *attributes =
        [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL];
    if (attributes == nil || [attributes[NSFileType] isEqual:NSFileTypeDirectory]) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                      @"只能导出普通文件");
        return NO;
    }
    unsigned long long size = [attributes[NSFileSize] unsignedLongLongValue];
    if (size > kA2PluginJSExportMaxBytes) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                                      @"导出文件超过 512 MB");
        return NO;
    }
    A2PluginJSExportSink sink = self.exportSink;
    if (sink == nil) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_NOT_SUPPORTED",
                                      @"当前宿主没有提供系统分享面板");
        return NO;
    }
    NSString *name = suggestedName.length > 0
        ? suggestedName.lastPathComponent : path.lastPathComponent;
    if (!A2PluginSafeRelativePath(name) || name.length == 0) name = @"export.bin";
    sink(path, name, mime ?: @"application/octet-stream");
    return YES;
}


- (NSDictionary *)metadataForPath:(NSString *)path
                            token:(NSString *)token
                         relative:(NSString *)relative {
    NSDictionary<NSFileAttributeKey, id> *attributes =
        [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
    if (attributes == nil) return nil;
    BOOL isDirectory = [attributes[NSFileType] isEqual:NSFileTypeDirectory];
    NSDate *mtime = attributes[NSFileModificationDate];
    return @{
        @"name": relative.lastPathComponent ?: @"",
        @"token": token ?: @"",
        @"size": @([attributes[NSFileSize] unsignedLongLongValue]),
        @"isDir": @(isDirectory),
        @"mtime": @(mtime ? mtime.timeIntervalSince1970 : 0),
    };
}

- (nullable NSArray *)listToken:(NSString *)token error:(NSError **)error {
    A2PluginPathToken *entry = [self tokenEntryForHandle:token];
    NSString *path = [self pathForToken:token requireRead:YES requireWrite:NO error:error];
    if (path == nil || entry == nil) return nil;
    NSFileManager *manager = NSFileManager.defaultManager;
    BOOL isDirectory = NO;
    if (![manager fileExistsAtPath:path isDirectory:&isDirectory] || !isDirectory) {
        return @[];
    }
    NSArray<NSString *> *names = [manager contentsOfDirectoryAtPath:path error:NULL] ?: @[];
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:names.count];
    for (NSString *name in [names sortedArrayUsingSelector:@selector(compare:)]) {
        NSString *childPath = [path stringByAppendingPathComponent:name];
        NSString *childRelative = entry.relative.length > 0
            ? [entry.relative stringByAppendingPathComponent:name] : name;
        if (!A2PluginSafeRelativePath(childRelative)) continue;
        NSString *childToken = [self registerTokenWithRoot:entry.rootPath
                                                  relative:childRelative
                                                      kind:entry.kind
                                                canWriteIt:entry.canWrite
                                               writeCategory:entry.writeCategory
                                                 exportable:entry.exportable];
        NSDictionary *meta = [self metadataForPath:childPath token:childToken relative:name];
        if (meta) [result addObject:meta];
    }
    return result;
}

- (nullable NSDictionary *)statToken:(NSString *)token error:(NSError **)error {
    NSString *path = [self pathForToken:token requireRead:YES requireWrite:NO error:error];
    if (path == nil) return nil;
    A2PluginPathToken *entry = [self tokenEntryForHandle:token];
    return [self metadataForPath:path token:token relative:entry.relative.lastPathComponent ?: @""];
}

- (nullable NSString *)readToken:(NSString *)token
                        encoding:(NSString *)encoding
                           error:(NSError **)error {
    if (![encoding isEqualToString:@"utf8"] && ![encoding isEqualToString:@"base64"]) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                               @"编码只支持 utf8 / base64");
        }
        return nil;
    }
    NSString *path = [self pathForToken:token requireRead:YES requireWrite:NO error:error];
    if (path == nil) return nil;
    NSDictionary<NSFileAttributeKey, id> *attributes =
        [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
    if (attributes == nil || [attributes[NSFileType] isEqual:NSFileTypeDirectory]) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorEntry, @"E_IO",
                               @"读不到文件 token：%@", token ?: @"(nil)");
        }
        return nil;
    }
    unsigned long long size = [attributes[NSFileSize] unsignedLongLongValue];
    if (size > kA2PluginJSFileReadMaxBytes) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                               @"文件 %llu 字节，超过单次读取 8 MB", size);
        }
        return nil;
    }
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data == nil) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorEntry, @"E_IO",
                               @"读不到文件 token：%@", token ?: @"(nil)");
        }
        return nil;
    }
    if ([encoding isEqualToString:@"base64"]) {
        A2PluginPathToken *entry = [self tokenEntryForHandle:token];
        [self logLine:[NSString stringWithFormat:
                       @"[A2-PLUGIN-JS] files.read kind=%@ bytes=%lu encoding=base64",
                       entry.kind ?: @"?", (unsigned long)data.length]];
        return [data base64EncodedStringWithOptions:0];
    }
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (text == nil) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                               @"文件不是 UTF-8，请用 base64 读取");
        }
        return nil;
    }
    A2PluginPathToken *entry = [self tokenEntryForHandle:token];
    [self logLine:[NSString stringWithFormat:
                   @"[A2-PLUGIN-JS] files.read kind=%@ bytes=%lu encoding=utf8",
                   entry.kind ?: @"?", (unsigned long)data.length]];
    return text;
}

- (BOOL)removeToken:(NSString *)token error:(NSError **)error {
    A2PluginPathToken *entry = [self tokenEntryForHandle:token];
    if (entry == nil) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                               @"无效的文件 token");
        }
        return NO;
    }
    NSString *path = [self pathForToken:token requireRead:NO requireWrite:YES error:error];
    if (path == nil) return NO;
    NSError *removeError = nil;
    if (![[NSFileManager defaultManager] removeItemAtPath:path error:&removeError]) {
        if (error) {
            *error = A2JSError(A2PluginJSRuntimeErrorEntry, @"E_IO",
                               @"删除文件失败：%@",
                               removeError.localizedDescription ?: @"未知原因");
        }
        return NO;
    }
    return YES;
}

#pragma mark - P4 archive

static void A2PluginZipAppendU16(NSMutableData *data, uint16_t value) {
    uint8_t bytes[2] = {(uint8_t)(value & 0xFF), (uint8_t)((value >> 8) & 0xFF)};
    [data appendBytes:bytes length:2];
}

static void A2PluginZipAppendU32(NSMutableData *data, uint32_t value) {
    uint8_t bytes[4] = {(uint8_t)(value & 0xFF), (uint8_t)((value >> 8) & 0xFF),
                        (uint8_t)((value >> 16) & 0xFF), (uint8_t)((value >> 24) & 0xFF)};
    [data appendBytes:bytes length:4];
}

/// 只写 stored zip（不加密、不 zip64、不多卷）；名称必须是安全相对路径。
static NSData *A2PluginBuildStoredZip(NSArray<NSDictionary *> *entries,
                                      NSError **error) {
    NSMutableData *out = [NSMutableData data];
    NSMutableData *central = [NSMutableData data];
    NSMutableArray<NSNumber *> *offsets = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSDictionary *entry in entries) {
        NSString *name = [entry[@"name"] isKindOfClass:NSString.class] ? entry[@"name"] : @"";
        NSData *payload = [entry[@"data"] isKindOfClass:NSData.class] ? entry[@"data"] : [NSData data];
        if (!A2PluginSafeRelativePath(name) || name.length == 0 ||
            [name hasSuffix:@"/"] || [seen containsObject:name]) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                          @"归档条目名不合法或重复：%@", name);
            return nil;
        }
        [seen addObject:name];
        if (payload.length > kA2PluginJSArchiveEntryMaxBytes) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                                          @"归档条目超过 32 MB：%@", name);
            return nil;
        }
        NSData *nameData = [name dataUsingEncoding:NSUTF8StringEncoding];
        uint32_t crc = (uint32_t)crc32(0, payload.bytes, (uInt)payload.length);
        uint32_t offset = (uint32_t)out.length;
        [offsets addObject:@(offset)];

        A2PluginZipAppendU32(out, 0x04034b50);
        A2PluginZipAppendU16(out, 20);
        A2PluginZipAppendU16(out, 0x0800);   // UTF-8
        A2PluginZipAppendU16(out, 0);        // stored
        A2PluginZipAppendU16(out, 0);
        A2PluginZipAppendU16(out, 0);
        A2PluginZipAppendU32(out, crc);
        A2PluginZipAppendU32(out, (uint32_t)payload.length);
        A2PluginZipAppendU32(out, (uint32_t)payload.length);
        A2PluginZipAppendU16(out, (uint16_t)nameData.length);
        A2PluginZipAppendU16(out, 0);
        [out appendData:nameData];
        [out appendData:payload];
    }
    uint32_t centralOffset = (uint32_t)out.length;
    for (NSUInteger i = 0; i < entries.count; i++) {
        NSDictionary *entry = entries[i];
        NSString *name = entry[@"name"];
        NSData *payload = entry[@"data"];
        NSData *nameData = [name dataUsingEncoding:NSUTF8StringEncoding];
        uint32_t crc = (uint32_t)crc32(0, payload.bytes, (uInt)payload.length);
        A2PluginZipAppendU32(central, 0x02014b50);
        A2PluginZipAppendU16(central, (3u << 8) | 20u);
        A2PluginZipAppendU16(central, 20);
        A2PluginZipAppendU16(central, 0x0800);
        A2PluginZipAppendU16(central, 0);
        A2PluginZipAppendU16(central, 0);
        A2PluginZipAppendU16(central, 0);
        A2PluginZipAppendU32(central, crc);
        A2PluginZipAppendU32(central, (uint32_t)payload.length);
        A2PluginZipAppendU32(central, (uint32_t)payload.length);
        A2PluginZipAppendU16(central, (uint16_t)nameData.length);
        A2PluginZipAppendU16(central, 0);
        A2PluginZipAppendU16(central, 0);
        A2PluginZipAppendU16(central, 0);
        A2PluginZipAppendU16(central, 0);
        A2PluginZipAppendU32(central, 0);
        A2PluginZipAppendU32(central, offsets[i].unsignedIntValue);
        [central appendData:nameData];
    }
    [out appendData:central];
    A2PluginZipAppendU32(out, 0x06054b50);
    A2PluginZipAppendU16(out, 0);
    A2PluginZipAppendU16(out, 0);
    A2PluginZipAppendU16(out, (uint16_t)entries.count);
    A2PluginZipAppendU16(out, (uint16_t)entries.count);
    A2PluginZipAppendU32(out, (uint32_t)central.length);
    A2PluginZipAppendU32(out, centralOffset);
    A2PluginZipAppendU16(out, 0);
    return out;
}

- (nullable NSArray *)archiveListToken:(NSString *)token error:(NSError **)error {
    NSString *path = [self pathForToken:token requireRead:YES requireWrite:NO error:error];
    if (path == nil) return nil;
    A2ZipReader *reader = [[A2ZipReader alloc] initWithPath:path];
    if (reader == nil) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                      @"不是可读的 zip：%@", path.lastPathComponent);
        return nil;
    }
    if (reader.hasUnsupportedFeatures) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_NOT_SUPPORTED",
                                      @"不支持 zip64 / 加密 / 多卷归档");
        return nil;
    }
    NSMutableArray *result = [NSMutableArray array];
    for (A2ZipEntryInfo *info in reader.entryInfos) {
        [result addObject:@{
            @"name": info.name ?: @"",
            @"size": @(info.uncompressedSize),
            @"compressedSize": @(info.compressedSize),
            @"isDir": @(info.isDirectory),
        }];
    }
    return result;
}

- (BOOL)archiveExtractToken:(NSString *)token
                  entryName:(NSString *)entryName
                  destToken:(NSString *)destToken
                  overwrite:(BOOL)overwrite
                      error:(NSError **)error {
    if (!A2PluginSafeRelativePath(entryName) || entryName.length == 0) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                      @"归档条目名不合法");
        return NO;
    }
    NSString *sourcePath = [self pathForToken:token requireRead:YES requireWrite:NO error:error];
    if (sourcePath == nil) return NO;
    A2ZipReader *reader = [[A2ZipReader alloc] initWithPath:sourcePath];
    if (reader == nil || reader.hasUnsupportedFeatures) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_NOT_SUPPORTED",
                                      @"不支持 zip64 / 加密 / 多卷归档");
        return NO;
    }
    A2ZipEntryInfo *target = nil;
    for (A2ZipEntryInfo *info in reader.entryInfos) {
        if ([info.name isEqualToString:entryName]) { target = info; break; }
    }
    if (target == nil) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                      @"归档里没有条目：%@", entryName);
        return NO;
    }
    if (target.isSymbolicLink || !A2PluginSafeRelativePath(target.name)) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                      @"归档条目是符号链接或路径不合法");
        return NO;
    }
    A2PluginPathToken *destEntry = [self tokenEntryForHandle:destToken];
    if (destEntry == nil || !destEntry.canWrite) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                      @"目标 token 没有写权限");
        return NO;
    }
    NSString *destRoot = [self pathForToken:destToken requireRead:NO requireWrite:YES error:error];
    if (destRoot == nil) return NO;
    BOOL destIsDir = NO;
    BOOL destExists = [[NSFileManager defaultManager] fileExistsAtPath:destRoot
                                                           isDirectory:&destIsDir];
    if (!destExists) {
        destIsDir = destEntry.relative.length == 0 ||
                    [destEntry.kind isEqualToString:@"gameDir"] ||
                    [destEntry.kind isEqualToString:@"instanceDir"];
    }
    NSString *finalPath = destIsDir
        ? A2PluginArchiveEntryPath(destRoot, entryName) : destRoot;
    finalPath = finalPath.stringByStandardizingPath;
    if (!A2PluginPathStartsWith(finalPath, destRoot.stringByStandardizingPath)) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                      @"归档条目跑出了目标目录");
        return NO;
    }
    if (target.isDirectory) {
        [[NSFileManager defaultManager] createDirectoryAtPath:finalPath
                                  withIntermediateDirectories:YES attributes:nil error:NULL];
        return YES;
    }
    if ([[NSFileManager defaultManager] fileExistsAtPath:finalPath] && !overwrite) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                      @"目标已存在，且没有 overwrite");
        return NO;
    }
    unsigned long long limit = [destEntry.writeCategory isEqualToString:@"config"]
        ? kA2PluginJSGameConfigWriteMaxBytes
        : ([destEntry.writeCategory isEqualToString:@"content"]
            ? kA2PluginJSGameContentWriteMaxBytes : kA2PluginJSArchiveEntryMaxBytes);
    NSData *payload = [reader dataForEntry:target.name maxBytes:limit];
    if (payload == nil) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_IO",
                                      @"解压条目失败或超过目标上限：%@", target.name);
        return NO;
    }
    NSString *parent = finalPath.stringByDeletingLastPathComponent;
    [[NSFileManager defaultManager] createDirectoryAtPath:parent
                              withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *resolvedRoot = [destEntry.rootPath stringByResolvingSymlinksInPath];
    NSString *resolvedParent = [parent stringByResolvingSymlinksInPath];
    if (!A2PluginPathStartsWith(resolvedParent, resolvedRoot)) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                      @"解压目标发生符号链接逃逸");
        return NO;
    }
    NSError *writeError = nil;
    if (![payload writeToFile:finalPath options:NSDataWritingAtomic error:&writeError]) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_IO",
                                      @"解压写盘失败：%@",
                                      writeError.localizedDescription ?: @"未知原因");
        return NO;
    }
    return YES;
}

- (nullable NSString *)archiveCreateWithArguments:(NSDictionary *)arguments
                                            error:(NSError **)error {
    NSString *format = [arguments[@"format"] isKindOfClass:NSString.class]
        ? arguments[@"format"] : @"";
    if (![format isEqualToString:@"zip"] && ![format isEqualToString:@"mrpack"]) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                      @"archive.create 只支持 zip / mrpack");
        return nil;
    }
    NSArray *inputEntries = [arguments[@"entries"] isKindOfClass:NSArray.class]
        ? arguments[@"entries"] : nil;
    if (inputEntries == nil || inputEntries.count > kA2PluginJSArchiveMaxEntries) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                      @"archive.create 的 entries 不合法");
        return nil;
    }
    NSMutableArray<NSDictionary *> *zipEntries = [NSMutableArray array];
    NSMutableSet<NSString *> *names = [NSMutableSet set];
    unsigned long long total = 0;
    for (NSDictionary *item in inputEntries) {
        if (![item isKindOfClass:NSDictionary.class]) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                          @"entries 条目必须是对象");
            return nil;
        }
        NSString *name = [item[@"name"] isKindOfClass:NSString.class] ? item[@"name"] : @"";
        NSString *token = [item[@"token"] isKindOfClass:NSString.class] ? item[@"token"] : @"";
        if (!A2PluginSafeRelativePath(name) || name.length == 0 ||
            [name hasSuffix:@"/"] || [names containsObject:name]) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                          @"archive.create 条目名不合法或重复：%@", name);
            return nil;
        }
        NSString *path = [self pathForToken:token requireRead:YES requireWrite:NO error:error];
        if (path == nil) return nil;
        NSDictionary<NSFileAttributeKey, id> *attrs =
            [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL];
        if (attrs == nil || [attrs[NSFileType] isEqual:NSFileTypeDirectory]) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                          @"archive.create 只能打包普通文件：%@", name);
            return nil;
        }
        unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
        total += size;
        if (size > kA2PluginJSArchiveEntryMaxBytes ||
            total > kA2PluginJSArchiveTotalMaxBytes) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                                          @"archive.create 超过大小上限");
            return nil;
        }
        NSData *payload = [NSData dataWithContentsOfFile:path];
        if (payload == nil) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_IO",
                                          @"读不到归档条目：%@", name);
            return nil;
        }
        [names addObject:name];
        [zipEntries addObject:@{ @"name": name, @"data": payload }];
    }

    if ([format isEqualToString:@"mrpack"]) {
        id manifest = arguments[@"manifest"];
        if (![manifest isKindOfClass:NSDictionary.class]) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                          @"mrpack 需要 manifest 对象");
            return nil;
        }
        if ([names containsObject:@"modrinth.index.json"]) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                          @"entries 不能覆盖 modrinth.index.json");
            return nil;
        }
        NSError *jsonError = nil;
        NSData *json = [NSJSONSerialization dataWithJSONObject:manifest
                                                       options:NSJSONWritingSortedKeys
                                                         error:&jsonError];
        if (json == nil) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                          @"manifest 不是有效 JSON：%@",
                                          jsonError.localizedDescription ?: @"未知原因");
            return nil;
        }
        [zipEntries insertObject:@{ @"name": @"modrinth.index.json", @"data": json }
                         atIndex:0];
    }

    NSData *zip = A2PluginBuildStoredZip(zipEntries, error);
    if (zip == nil) return nil;
    NSString *archiveRoot = [[self pluginTemporaryDirectory]
                             stringByAppendingPathComponent:@"archives"];
    [[NSFileManager defaultManager] createDirectoryAtPath:archiveRoot
                              withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *filename = [NSString stringWithFormat:@"%@.%@", NSUUID.UUID.UUIDString.lowercaseString,
                          [format isEqualToString:@"mrpack"] ? @"mrpack" : @"zip"];
    NSString *path = [archiveRoot stringByAppendingPathComponent:filename];
    NSError *writeError = nil;
    if (![zip writeToFile:path options:NSDataWritingAtomic error:&writeError]) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_IO",
                                      @"归档写盘失败：%@",
                                      writeError.localizedDescription ?: @"未知原因");
        return nil;
    }
    [self logLine:[NSString stringWithFormat:
                   @"[A2-PLUGIN-JS] archive.create format=%@ entries=%lu bytes=%lu",
                   format, (unsigned long)zipEntries.count, (unsigned long)zip.length]];
    return [self registerTokenWithRoot:archiveRoot relative:filename kind:@"archive"
                            canWriteIt:NO writeCategory:nil exportable:YES];}

#pragma mark - P4 network

static BOOL A2PluginHostLooksPrivate(NSString *host) {
    NSString *h = host.lowercaseString;
    if (h.length == 0) return YES;
    if ([h isEqualToString:@"localhost"] || [h hasSuffix:@".local"]) return YES;
    if ([h containsString:@":"] || [h hasPrefix:@"["]) return YES;   // IPv6 字面量
    NSArray<NSString *> *parts = [h componentsSeparatedByString:@"."];
    if (parts.count == 4) {
        BOOL numeric = YES;
        for (NSString *part in parts) {
            if (part.length == 0 ||
                [part rangeOfCharacterFromSet:
                 [NSCharacterSet decimalDigitCharacterSet].invertedSet].location != NSNotFound) {
                numeric = NO;
                break;
            }
        }
        if (numeric) return YES;   // 任何 IP 字面量都不允许（域名必须在 manifest 声明）
    }
    if ([h hasPrefix:@"10."] || [h hasPrefix:@"127."] ||
        [h hasPrefix:@"169.254."] || [h hasPrefix:@"192.168."]) return YES;
    if ([h hasPrefix:@"172."]) {
        NSArray *p = [h componentsSeparatedByString:@"."];
        if (p.count >= 2) {
            NSInteger second = [p[1] integerValue];
            if (second >= 16 && second <= 31) return YES;
        }
    }
    return NO;
}

- (BOOL)networkHostAllowed:(NSString *)host {
    if (host.length == 0 || A2PluginHostLooksPrivate(host)) return NO;
    NSString *normalized = host.lowercaseString;
    if ([normalized hasSuffix:@"."]) {
        normalized = [normalized substringToIndex:normalized.length - 1];
    }
    return [self.manifest.networkDomains containsObject:normalized];
}

- (nullable NSDictionary *)networkRequestWithArguments:(NSDictionary *)arguments
                                                 error:(NSError **)error {
    if (![self.grantedPermissions containsObject:@"network.http"] ||
        self.manifest.networkDomains.count == 0) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                      @"缺少 network.http 或 manifest 没有声明域名");
        return nil;
    }
    NSString *method = [arguments[@"method"] isKindOfClass:NSString.class]
        ? [(NSString *)arguments[@"method"] uppercaseString] : @"GET";
    if (![method isEqualToString:@"GET"] && ![method isEqualToString:@"POST"]) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                      @"air2.net 只支持 GET / POST");
        return nil;
    }
    NSString *urlString = [arguments[@"url"] isKindOfClass:NSString.class]
        ? arguments[@"url"] : @"";
    NSURL *url = [NSURL URLWithString:urlString];
    if (url == nil || url.host.length == 0 ||
        !(([url.scheme.lowercaseString isEqualToString:@"https"]) ||
          ([url.scheme.lowercaseString isEqualToString:@"http"]))) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                      @"url 必须是 http(s) 绝对地址");
        return nil;
    }
    if (![self networkHostAllowed:url.host]) {
        [self logLine:[NSString stringWithFormat:
                       @"[A2-PLUGIN-JS] net deny host=%@ reason=not-declared", url.host]];
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                      @"域名不在 manifest.network.domains：%@", url.host);
        return nil;
    }

    NSInteger timeoutMs = [arguments[@"timeoutMs"] respondsToSelector:@selector(integerValue)]
        ? [arguments[@"timeoutMs"] integerValue] : 15000;
    if (timeoutMs <= 0) timeoutMs = 15000;
    timeoutMs = MIN(MAX(timeoutMs, 1000), 60000);

    unsigned long long maxBytes =
        [arguments[@"maxBytes"] respondsToSelector:@selector(unsignedLongLongValue)]
        ? [arguments[@"maxBytes"] unsignedLongLongValue] : kA2PluginJSFileReadMaxBytes;
    if (maxBytes == 0) maxBytes = kA2PluginJSFileReadMaxBytes;
    maxBytes = MIN(maxBytes, kA2PluginJSFileReadMaxBytes);

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = method;
    request.timeoutInterval = (NSTimeInterval)timeoutMs / 1000.0;
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;

    id headersValue = arguments[@"headers"];
    if ([headersValue isKindOfClass:NSString.class] && [(NSString *)headersValue length] > 0) {
        NSData *headerData = [(NSString *)headersValue dataUsingEncoding:NSUTF8StringEncoding];
        id parsed = headerData ? [NSJSONSerialization JSONObjectWithData:headerData
                                                                 options:0 error:NULL] : nil;
        headersValue = [parsed isKindOfClass:NSDictionary.class] ? parsed : nil;
        if (headersValue == nil) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                          @"headers 不是合法 JSON 对象");
            return nil;
        }
    } else if (![headersValue isKindOfClass:NSDictionary.class]) {
        headersValue = nil;
    }
    if (headersValue != nil) {
        NSDictionary *headers = (NSDictionary *)headersValue;
        if (headers.count > 16) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                                          @"请求头最多 16 个");
            return nil;
        }
        for (id key in headers) {
            id value = headers[key];
            if (![key isKindOfClass:NSString.class] || ![value isKindOfClass:NSString.class]) {
                if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                              @"headers 的键和值必须是字符串");
                return nil;
            }
            NSString *name = key;
            NSString *headerValue = value;
            if (name.length == 0 || name.length > 64 ||
                headerValue.length > 1024 ||
                [name rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound ||
                [headerValue rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound) {
                if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                              @"请求头不合法：%@", name);
                return nil;
            }
            [request setValue:headerValue forHTTPHeaderField:name];
        }
    }

    if ([method isEqualToString:@"POST"]) {
        NSString *body = [arguments[@"body"] isKindOfClass:NSString.class]
            ? arguments[@"body"] : @"";
        NSString *bodyEncoding = [arguments[@"bodyEncoding"] isKindOfClass:NSString.class]
            ? arguments[@"bodyEncoding"] : @"utf8";
        NSData *bodyData = nil;
        if ([bodyEncoding isEqualToString:@"base64"]) {
            bodyData = [[NSData alloc] initWithBase64EncodedString:body options:0];
            if (bodyData == nil) {
                if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                              @"POST body 不是合法 base64");
                return nil;
            }
        } else if ([bodyEncoding isEqualToString:@"utf8"]) {
            bodyData = [body dataUsingEncoding:NSUTF8StringEncoding];
        } else {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                          @"bodyEncoding 只支持 utf8 / base64");
            return nil;
        }
        if (bodyData.length > kA2PluginJSFileReadMaxBytes) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                                          @"POST body 超过 8 MB");
            return nil;
        }
        request.HTTPBody = bodyData;
    }

    A2PluginJSNetworkRequester requester = self.networkRequester;
    if (requester == nil) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_NOT_SUPPORTED",
                                      @"当前宿主没有提供网络传输");
        return nil;
    }

    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSData *data = nil;
    __block NSURLResponse *response = nil;
    __block NSError *transportError = nil;
    requester(request, self.manifest.networkDomains,
              ^(NSData *d, NSURLResponse *r, NSError *e) {
        data = [d copy];
        response = r;
        transportError = e;
        dispatch_semaphore_signal(done);
    });
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)((timeoutMs + 1000) * NSEC_PER_MSEC)));
    if (transportError != nil) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorEntry, @"E_IO",
                                      @"网络请求失败：%@",
                                      transportError.localizedDescription ?: @"未知原因");
        return nil;
    }
    if (response == nil) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_TIMEOUT",
                                      @"网络请求超时");
        return nil;
    }
    if (data.length > maxBytes) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                                      @"响应超过 %llu 字节", maxBytes);
        return nil;
    }
    NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class]
        ? (NSHTTPURLResponse *)response : nil;
    NSString *encoding = [arguments[@"encoding"] isKindOfClass:NSString.class]
        ? arguments[@"encoding"] : @"utf8";
    NSString *body = nil;
    if ([encoding isEqualToString:@"base64"]) {
        body = [data base64EncodedStringWithOptions:0] ?: @"";
    } else if ([encoding isEqualToString:@"utf8"]) {
        body = [[NSString alloc] initWithData:data ?: [NSData data]
                                     encoding:NSUTF8StringEncoding];
        if (body == nil) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                          @"响应不是 UTF-8，请用 base64");
            return nil;
        }
    } else {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                      @"responseEncoding 只支持 utf8 / base64");
        return nil;
    }
    [self logLine:[NSString stringWithFormat:
                   @"[A2-PLUGIN-JS] net %@ host=%@ status=%@ bytes=%lu",
                   method, url.host, http ? @(http.statusCode) : @0,
                   (unsigned long)data.length]];
    return @{
        @"status": @(http ? http.statusCode : 0),
        @"url": response.URL.absoluteString ?: url.absoluteString,
        @"headers": http.allHeaderFields ?: @{},
        @"body": body ?: @"",
        @"encoding": encoding,
    };
}

- (NSArray<NSDictionary<NSString *, id> *> *)pendingDownloadSources {
    @synchronized(self) {
        return [self.downloadSources copy];
    }
}

- (nullable NSDictionary *)addDownloadSourceWithArguments:(NSDictionary *)arguments
                                                    error:(NSError **)error {
    if (![self.grantedPermissions containsObject:@"download.source"]) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                      @"缺少 download.source");
        return nil;
    }
    NSString *name = [arguments[@"name"] isKindOfClass:NSString.class] ? arguments[@"name"] : @"";
    NSString *urlTemplate = [arguments[@"urlTemplate"] isKindOfClass:NSString.class]
        ? arguments[@"urlTemplate"] : @"";
    NSInteger priority = [arguments[@"priority"] respondsToSelector:@selector(integerValue)]
        ? [arguments[@"priority"] integerValue] : 50;
    NSURL *url = [NSURL URLWithString:urlTemplate];
    if (name.length == 0 || name.length > 64 ||
        urlTemplate.length < 8 || urlTemplate.length > 512 ||
        url == nil || ![url.scheme.lowercaseString isEqualToString:@"https"] ||
        url.host.length == 0 ||
        priority < 0 || priority > 100) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                      @"download.addSource 需要 { name, urlTemplate(https), priority 0..100 }");
        return nil;
    }
    NSDictionary *source = @{ @"name": name, @"urlTemplate": urlTemplate,
                              @"priority": @(priority) };
    @synchronized(self) {
        [self.downloadSources addObject:source];
    }
    return source;
}

- (nullable NSString *)fetchToFileWithArguments:(NSDictionary *)arguments
                                          error:(NSError **)error {
    if (![self.grantedPermissions containsObject:@"download.fetch"] ||
        ![self.grantedPermissions containsObject:@"network.http"] ||
        self.manifest.networkDomains.count == 0) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                      @"download.fetchToFile 需要 download.fetch + network.http + domains");
        return nil;
    }
    NSString *urlString = [arguments[@"url"] isKindOfClass:NSString.class]
        ? arguments[@"url"] : @"";
    NSURL *url = [NSURL URLWithString:urlString];
    if (url == nil || url.host.length == 0 ||
        !(([url.scheme.lowercaseString isEqualToString:@"https"]) ||
          ([url.scheme.lowercaseString isEqualToString:@"http"]))) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                      @"下载 url 必须是 http(s) 绝对地址");
        return nil;
    }
    if (![self networkHostAllowed:url.host]) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                      @"下载域名不在 manifest.network.domains：%@", url.host);
        return nil;
    }
    NSString *destToken = [arguments[@"destToken"] isKindOfClass:NSString.class]
        ? arguments[@"destToken"] : @"";
    A2PluginPathToken *destEntry = [self tokenEntryForHandle:destToken];
    if (destEntry == nil || !destEntry.canWrite ||
        (![destEntry.kind isEqualToString:@"pluginCache"] &&
         ![destEntry.kind isEqualToString:@"tmp"])) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                      @"destToken 必须是可写的 pluginCache / tmp token");
        return nil;
    }
    NSString *destPath = [self pathForToken:destToken requireRead:NO requireWrite:YES error:error];
    if (destPath == nil) return nil;
    NSString *sha256 = [arguments[@"sha256"] isKindOfClass:NSString.class]
        ? [(NSString *)arguments[@"sha256"] lowercaseString] : nil;
    if (sha256.length > 0) {
        NSCharacterSet *hex = [NSCharacterSet characterSetWithCharactersInString:
                               @"0123456789abcdef"];
        if (sha256.length != 64 ||
            [sha256 rangeOfCharacterFromSet:hex.invertedSet].location != NSNotFound) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                          @"sha256 必须是 64 位 hex");
            return nil;
        }
    }
    unsigned long long maxBytes =
        [arguments[@"maxBytes"] respondsToSelector:@selector(unsignedLongLongValue)]
        ? [arguments[@"maxBytes"] unsignedLongLongValue] : 512ULL * 1024ULL * 1024ULL;
    if (maxBytes == 0) maxBytes = 512ULL * 1024ULL * 1024ULL;
    maxBytes = MIN(maxBytes, 512ULL * 1024ULL * 1024ULL);

    A2PluginJSDownloadScheduler scheduler = self.downloadScheduler;
    if (scheduler == nil) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_NOT_SUPPORTED",
                                      @"当前宿主没有提供下载调度器");
        return nil;
    }
    @synchronized(self) {
        if (self.activeDownloadCount >= 3) {
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                                          @"单插件并发下载最多 3 个");
            return nil;
        }
        self.activeDownloadCount++;
    }
    @synchronized([A2PluginJSRuntime class]) {
        if (gA2PluginJSActiveDownloads >= 8) {
            @synchronized(self) {
                if (self.activeDownloadCount > 0) self.activeDownloadCount--;
            }
            if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_BUDGET",
                                          @"全局并发下载最多 8 个");
            return nil;
        }
        gA2PluginJSActiveDownloads++;
    }
    NSString *jobId = NSUUID.UUID.UUIDString.lowercaseString;
    NSMutableDictionary *job = [@{
        @"jobId": jobId,
        @"url": urlString,
        @"destToken": destToken,
        @"received": @0,
        @"total": @-1,
        @"state": @"running",
    } mutableCopy];
    @synchronized(self) {
        self.downloadJobs[jobId] = job;
    }

    __weak A2PluginJSRuntime *weakSelf = self;
    A2PluginJSDownloadCancel cancel =
        scheduler(url, self.manifest.networkDomains, destPath, sha256.length ? sha256 : nil,
                  maxBytes,
                  ^(int64_t receivedBytes, int64_t totalBytes) {
        A2PluginJSRuntime *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        @synchronized(strongSelf) {
            NSMutableDictionary *current = strongSelf.downloadJobs[jobId];
            if (current == nil) return;
            current[@"received"] = @(MAX((int64_t)0, receivedBytes));
            current[@"total"] = @(totalBytes);
        }
        dispatch_async(strongSelf.queue, ^{
            [strongSelf invokeCallbackNamed:@"onDownloadProgress"
                                  arguments:@[ jobId, @(MAX((int64_t)0, receivedBytes)),
                                                @(totalBytes) ]
                                     result:NULL
                                      error:NULL];
        });
    },
                  ^(BOOL success, NSError *transportError) {
        A2PluginJSRuntime *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        @synchronized(strongSelf) {
            [strongSelf.downloadJobs removeObjectForKey:jobId];
            if (strongSelf.activeDownloadCount > 0) strongSelf.activeDownloadCount--;
        }
        @synchronized([A2PluginJSRuntime class]) {
            if (gA2PluginJSActiveDownloads > 0) gA2PluginJSActiveDownloads--;
        }
        NSDictionary<NSFileAttributeKey, id> *attrs =
            [NSFileManager.defaultManager attributesOfItemAtPath:destPath error:NULL];
        unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
        NSMutableDictionary *result = [@{
            @"ok": @(success),
            @"token": destToken,
            @"size": @(size),
        } mutableCopy];
        if (sha256.length) result[@"sha256"] = sha256;
        if (!success) result[@"error"] = transportError.localizedDescription ?: @"下载失败";
        [strongSelf logLine:[NSString stringWithFormat:
                             @"[A2-PLUGIN-JS] download job=%@ state=%@ size=%llu%@",
                             jobId, success ? @"completed" : @"failed", size,
                             success ? @"" : [NSString stringWithFormat:@" error=%@",
                                              result[@"error"] ?: @"?"]]];
        dispatch_async(strongSelf.queue, ^{
            [strongSelf invokeCallbackNamed:@"onDownloadComplete"
                                  arguments:@[ jobId, result ]
                                     result:NULL
                                      error:NULL];
        });
    });
    if (cancel == nil) {
        @synchronized(self) {
            [self.downloadJobs removeObjectForKey:jobId];
            if (self.activeDownloadCount > 0) self.activeDownloadCount--;
        }
        @synchronized([A2PluginJSRuntime class]) {
            if (gA2PluginJSActiveDownloads > 0) gA2PluginJSActiveDownloads--;
        }
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_NOT_SUPPORTED",
                                      @"下载调度器未返回可取消任务");
        return nil;
    }
    @synchronized(self) {
        self.downloadJobs[jobId][@"cancel"] = [cancel copy];
    }
    [self logLine:[NSString stringWithFormat:
                   @"[A2-PLUGIN-JS] download job=%@ state=running host=%@ maxBytes=%llu",
                   jobId, url.host, maxBytes]];
    return jobId;
}

- (BOOL)cancelDownloadJob:(NSString *)jobId error:(NSError **)error {
    if (![self.grantedPermissions containsObject:@"download.fetch"]) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_FORBIDDEN_ARG",
                                      @"缺少 download.fetch");
        return NO;
    }
    A2PluginJSDownloadCancel cancel = nil;
    @synchronized(self) {
        cancel = self.downloadJobs[jobId][@"cancel"];
        if (cancel != nil) self.downloadJobs[jobId][@"state"] = @"cancelled";
    }
    if (cancel == nil) {
        if (error) *error = A2JSError(A2PluginJSRuntimeErrorResult, @"E_INVALID_ARG",
                                      @"未知 jobId");
        return NO;
    }
    cancel();
    [self logLine:[NSString stringWithFormat:
                   @"[A2-PLUGIN-JS] download job=%@ state=cancelled cleanup=engine", jobId]];
    return YES;
}

- (NSArray<NSDictionary<NSString *, id> *> *)downloadJobList {
    NSMutableArray *out = [NSMutableArray array];
    @synchronized(self) {
        for (NSString *jobId in self.downloadJobs) {
            NSMutableDictionary *copy = [self.downloadJobs[jobId] mutableCopy];
            [copy removeObjectForKey:@"cancel"];
            [out addObject:copy];
        }
    }
    return out;
}

#pragma mark - 卸载

- (void)unload {
    if (self.isUnloaded) return;
    if (self.isLoaded && !self.isCrashDisabled) {
        NSError *unloadError = nil;
        (void)[self invokeCallbackNamed:@"onUnload" arguments:@[] result:NULL error:&unloadError];
        if (unloadError != nil) {
            [self logLine:[NSString stringWithFormat:
                           @"onUnload 未正常完成（%@）：%@",
                           A2JSErrorCode(unloadError),
                           unloadError.localizedDescription ?: @"未知原因"]];
        }
    }
    self.isUnloaded = YES;
    self.isLoaded = NO;
    self.isBooted = NO;
    self.pluginDefinition = nil;
    self.context = nil;
    [self.fileTokens removeAllObjects];
    [self.basePathTokens removeAllObjects];
    @synchronized(self) {
        for (NSMutableDictionary *job in self.downloadJobs.allValues) {
            A2PluginJSDownloadCancel cancel = job[@"cancel"];
            if (cancel != nil) cancel();
        }
        [self.downloadJobs removeAllObjects];
        [self.downloadSources removeAllObjects];
        self.activeDownloadCount = 0;
    }
    [self logLine:[NSString stringWithFormat:@"已卸载 %@", self.pluginId]];
}

@end
