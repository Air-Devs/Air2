//
//  A2LaunchSession.m
//  Air2
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  编排实现。★所有取值都在本层解析完，交给 Natives 的只有「已解析参数」★。
//

#include <dlfcn.h>
#include <math.h>
#import "A2LaunchSession.h"
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>   // 启动失败界面（UIAlertController / UIWindowScene）
#import "A2LaunchPlan.h"
#import "A2LaunchOverlay.h"
#import "A2LaunchRunner.h"
#import "A2LaunchChain.h"            // ①→②→③ 的顺序与状态（★单一真相源★）
#import "A2LaunchFailure.h"          // 失败分类 / 判据行 / 用户文案（Player 纯逻辑）
#import "A2LaunchAlertPresenter.h"   // 顶层宿主查找（失败页用；10 次免责确认已迁到插件安装）
#import "A2Toast.h"
#import "A2JITReadinessProbe.h"       // ② 的结论枚举（verdict；判据实现见 A2JITEnabler）
#import "A2JITScriptDelivery.h"      // ① 下发脚本（Bridge → Natives 的下发原语）
#import "A2LaunchContract.h"
#import "A2LaunchMemory.h"          // Utils 叶子层 —— ★内存预算★（安全堆顶 / 档位 / GC 档判据）
#import "A2VersionManager.h"
#import "A2AccountManager.h"
#import "A2Account.h"
#import "A2Settings.h"
#import "A2RendererCatalog.h"       // Core/Renderer —— 渲染后端候选表 + 包内存在性（[RENDER-SEL]）
#import "A2RenderScaleCatalog.h"    // Core/Renderer —— 渲染分辨率倍率候选表 + 归一化（[FRAME-PERF]）
#import "A2JavaRuntimeCatalog.h"    // Core/Version —— Java 运行时候选表 + 可用性（[JRE-SEL]）
#import "A2VersionIsolation.h"      // Core/Path —— A2GamePath：实例路径的唯一计算处（[A2-INSTANCE]）
#import "A2RuntimeStrings.h"        // Player 同层 —— 四语文案（阻断文案 + 判据行的「源」）
#import "A2LegacyProfile.h"
#import "A2IntegrityChecker.h"
#import "A2JITEnabler.h"
#import "A2JITEnvironment.h"
#import "A2LegacyJITGate.h"            // Natives/Support —— JIT 闸门的唯一实现（判据→申请→等待）
#import "a2_gl2_shim.h"             // Natives/Renderer —— ★[A2-GL2] 自研固定管线档位判据（默认关）★
#import "A2AnalogInput.h"           // Natives/Input —— 无极摇杆共享区（Java agent 读同一份）
#import "a2_launch.h"               // Natives/Context —— 进程内 JVM 是否已建（重启判据）
#import "A2LegacyAssetsMapper.h"    // Core/Version —— 远古资源映射（virtual / map_to_resources）
#import "A2ModScanner.h"            // Core/Addons —— ★[A2-SFPEW] 兼容层的 FPE 模组检测（读 mods 目录的 mod id）★
#import "A2LocalMod.h"              // Core/Addons —— 同上（modID / isEnabled）
#import "A2PluginBootGuard.h"       // ★插件 P1 第⑤块★ 启动看门狗（marker 写在建 VM 之前、首帧到了才清）
#import "A2PluginLaunchMerge.h"     // ★P3c-2★ 插件启动参数合并结果 / 注入开关（默认 ON）
#import "A2PluginLaunchStateStore.h" // ★P3c-1★ launchStateSink 快照 + 启用/权限资格过滤
#import "A2PluginInstaller.h"       // P3c-3 agent / classpath 文件按已装 manifest 复核
#import "A2PluginRegistry.h"        // 启动时重新读一次启用集（禁用/卸载/撤权立即排除）
#import "A2ShaderpackPrefs.h"       // 光影包偏好键（与设置页共用同一常量，避免字符串副本）
#import "A2Log.h"

// ② 的判据 / 闰门全部落在 Natives/Support/A2LegacyJITGate（老 Air 原样移植）：
//   本文件不再持有探测预算常量 —— 判据自己有 2s 限流与缓存，不再由调用方给预算。

@interface A2LaunchSessionResult ()

@property (nonatomic, assign, readwrite) BOOL started;
@property (nonatomic, assign, readwrite) NSInteger returnCode;
@property (nonatomic, copy, readwrite) NSString *message;

@end


// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
//  ★2026-11-14 帧率解锁（对齐老 Air：tree510/PojavLauncher.java:69-146）★
//   MC 的 options.txt 是 `key:value` 格式（不是 key=value）。
//   写：enableVsync:false / maxFps:260 / maxFramerate:260 / framerateLimit:260
//       inactivityFpsLimit:minimized
//   依据：maxFps 有效范围 10..260，写 0 会被忽略；>=260 才当"无限制"；
//        1.21.8+ 的 inactivityFpsLimit 默认 afk，不操作即降到 30。
//   调用点：与 pauseOnLostFocus 同一处（启动前写 options.txt）。
// ---------------------------------------------------------------------------
/**
 修复 shaderpack 首选路径。

 iOS 每次重装/覆盖安装后 App 容器 UUID 会变，`A2ShaderpackPath` 里存的是
 绝对路径；旧路径失效时，旧逻辑会静默回退到「搜索目录里排序第一个 zip」——
 用户明明选了 Complementary，实际加载的却是 Bliss。

 规则：
 - 存路径仍存在 ⇒ 原样返回；
 - 否则按 lastPathComponent 在当前搜索目录里找同名 zip（容器 UUID 变了也能找回）；
 - 找不到 ⇒ nil，由调用方决定是否回退第一个 zip。
 */
static NSString *A2ResolveStaleShaderpackPath(NSString *storedPath,
                                              NSArray<NSString *> *dirs)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    if (storedPath.length > 0 && [fm fileExistsAtPath:storedPath]) {
        return storedPath;
    }
    NSString *name = storedPath.lastPathComponent;
    if (name.length == 0) {
        return nil;
    }
    for (NSString *dir in dirs) {
        NSString *candidate = [dir stringByAppendingPathComponent:name];
        if ([fm fileExistsAtPath:candidate]) {
            return candidate;
        }
    }
    return nil;
}

static void A2ApplyFramerateUnlockAtPath(NSString *optPath)
{
    if (optPath.length == 0) return;
    NSMutableString *txt = nil;
    if ([[NSFileManager defaultManager] fileExistsAtPath:optPath]) {
        txt = [NSMutableString stringWithContentsOfFile:optPath encoding:NSUTF8StringEncoding error:NULL];
    }
    if (txt == nil) txt = [NSMutableString string];

    NSArray<NSString *> *keys = @[@"enableVsync", @"maxFps", @"maxFramerate", @"framerateLimit", @"inactivityFpsLimit"];
    NSArray<NSString *> *vals = @[@"false", @"260", @"260", @"260", @"minimized"];
    for (NSUInteger i = 0; i < keys.count; i++) {
        NSString *key = keys[i];
        NSString *line = [NSString stringWithFormat:@"%@:%@", key, vals[i]];
        NSString *pattern = [NSString stringWithFormat:@"(?m)^%@:.*$", key];
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
        NSRange all = NSMakeRange(0, txt.length);
        if ([re numberOfMatchesInString:txt options:0 range:all] > 0) {
            [re replaceMatchesInString:txt options:0 range:all withTemplate:line];
        } else {
            if (txt.length > 0 && ![txt hasSuffix:@"\n"]) [txt appendString:@"\n"];
            [txt appendFormat:@"%@\n", line];
        }
    }
    NSError *err = nil;
    if ([txt writeToFile:optPath atomically:YES encoding:NSUTF8StringEncoding error:&err]) {
        [A2Log criterion:@"[A2-FPS] 帧率解锁已写入：enableVsync:false maxFps/maxFramerate/framerateLimit:260 inactivityFpsLimit:minimized（%@）", optPath];
    } else {
        [A2Log log:@"[A2-FPS] 写 options.txt 失败（不阻断启动）：%@", err.localizedDescription];
    }
}

@implementation A2LaunchSessionResult

+ (instancetype)resultWithStarted:(BOOL)started
                       returnCode:(NSInteger)returnCode
                          message:(NSString *)message {
    A2LaunchSessionResult *r = [[A2LaunchSessionResult alloc] init];
    r.started = started;
    r.returnCode = returnCode;
    r.message = message ?: @"";
    return r;
}

@end

// 包内首个 name 以 prefix 开头的子目录（用于 libs/lwjgl-<ver>、java_runtimes/<ver> 的版本无关解析）。
static NSString *A2LaunchFirstSubdirectory(NSString *parent, NSString *prefix) {
    NSArray<NSString *> *entries =
        [NSFileManager.defaultManager contentsOfDirectoryAtPath:parent error:nil];
    NSArray<NSString *> *sorted = [entries sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *name in sorted) {
        if ([name hasPrefix:prefix]) {
            BOOL isDir = NO;
            NSString *full = [parent stringByAppendingPathComponent:name];
            if ([NSFileManager.defaultManager fileExistsAtPath:full isDirectory:&isDir] && isDir) {
                return full;
            }
        }
    }
    return nil;
}

/// ★[A2-SFPEW] 兼容层：这台渲染器自己就带固定管线 ⇒ 禁止叠加★
///   叠两层翻译器（SFPEW 的 `glBegin`→GLSL 再喂给 gl4es/KW 的 FPE）会互相打架，
///   与 ZL2「FPE 家族声明 supportsSfpewByDefault = false」是同一条约束。
/// ★判据只认标识（纯字符串，不碰文件 / 不 dlopen）★：
///   · `libgl4es_114.dylib` / `libnggl4es.dylib` / `libnggl4es_kw.dylib` —— gl4es 与 NG-GL4ES / KW；
///   · 自研 GL2 层（`a2_gl2_shim`，环境变量 `A2_GL2_SHIM=1` 时生效）—— 它本身就是固定管线实现，
///     且不体现为渲染器标识 ⇒ 单独判一次。
/// ★故意不在此列（无自带 FPE，可叠加）★：`libmobileglues.dylib`（core-profile 翻译）、
///   `libmetallum.dylib`（Metal）、`libeagl.dylib`（EGL 是本二进制的假 EGL，GL 层是 MG）、
///   `libtinygl4angle.dylib`（A2LegacyProfile 的静态判据写明「ANGLE 只提供 ES/GL3+ 语义，没有固定管线」）、
///   `libMoltenVK.dylib`（Vulkan）、`libSimpleFPEWrapper.dylib`（它自己就是 SFPEW，另有一条判断）。
///
/// @return 命中的「自带 FPE」的名字（渲染器标识，或自研 GL2 层名）；nil = 可以叠加
static NSString *A2LaunchFixedPipelineOwnerForRenderer(NSString *rendererID) {
    static NSSet<NSString *> *ownFixedPipeline = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        ownFixedPipeline = [NSSet setWithObjects:
                            @"libgl4es_114.dylib",     // 老线 GL4ES（glBegin 家族自带 FPE）
                            @"libnggl4es.dylib",       // NG-GL4ES
                            @"libnggl4es_kw.dylib",    // NG-GL4ES / KW（Krypton Wrapper）
                            nil];
    });
    if (rendererID.length > 0 && [ownFixedPipeline containsObject:rendererID]) return rendererID;
    if (a2_gl2_shim_enabled()) return @"A2_GL2_SHIM（自研 GL2 固定管线层）";
    return nil;
}

/// ★[A2-SFPEW] 兼容层：该实例已启用的 FPE 模拟模组（mod id = `angelica` / `actinium`）★
/// 名单与判定口径同 ZL2 `detectFpeEmulatorMods`：只看**已启用**（无 `.disabled` 后缀）的模组。
/// ★只在开关打开时调用★：扫一遍 mods 目录要读每个 jar 的元数据，默认关的实例一分钱不花。
/// @return 命中的第一个 mod id；nil = 没命中 / 没有 mods 目录 / 扫描失败（失败已记日志，不猜）
/// ★A2-FIX 2026-12-12★ 1.13–1.15 创建世界时 integrated server 的 UserCache
/// 读 `<gameDir>/usercache.json`，Gson 期望顶层是数组；该文件被写成对象时
/// 会抛 "Expected BEGIN_ARRAY but was BEGIN_OBJECT at line 1 column 2 path $"，
/// 三个版本共用同一个 gameDir ⇒ 一起闪退。这里启动前检查：
///   顶层第一个非空白字符是 '{' ⇒ 备份为 usercache.json.bad-<时间戳> 并重置为 []。
/// 同时修 ops/whitelist/banned-* 四个服务器列表（同样必须是数组）。
/// 只改这些缓存/列表文件，不碰存档。
static BOOL A2VersionIsModern(NSString *version) {
    if (version.length == 0) return NO;
    NSArray<NSString *> *parts = [version componentsSeparatedByString:@"."];
    const NSInteger major = parts.count > 0 ? parts[0].integerValue : 0;
    const NSInteger minor = parts.count > 1 ? parts[1].integerValue : 0;
    if (major >= 26) return YES;
    return major == 1 && minor >= 13;
}

static void A2RepairJsonListFiles(NSString *gameDir, BOOL modern) {
    if (!modern || gameDir.length == 0) return;
    NSArray<NSString *> *names = @[
        @"usercache.json", @"ops.json", @"whitelist.json",
        @"banned-players.json", @"banned-ips.json"
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in names) {
        NSString *path = [gameDir stringByAppendingPathComponent:name];
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (data.length == 0) continue;
        const uint8_t *bytes = (const uint8_t *)data.bytes;
        NSUInteger n = data.length, i = 0;
        if (n >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) i = 3;
        while (i < n) {
            const uint8_t c = bytes[i];
            if (c == ' ' || c == '\t' || c == '\n' || c == '\r') { i++; continue; }
            break;
        }
        if (i >= n || bytes[i] == '[') continue;   // 已经是数组：不动；空/对象/字符串才修
        NSString *bak = [path stringByAppendingFormat:@".bad-%lld",
                         (long long)[[NSDate date] timeIntervalSince1970]];
        NSError *err = nil;
        if (![fm moveItemAtPath:path toPath:bak error:&err]) {
            [A2Log criterion:@"[A2-FIX] %@ 修复失败：%@", name, err.localizedDescription];
            continue;
        }
        NSError *writeErr = nil;
        [@"[]\n" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&writeErr];
        if (writeErr == nil) {
            [A2Log criterion:@"[A2-FIX] %@ 顶层不是数组（UserCache/列表期望数组）⇒ 已备份 %@ 并重置为 []",
             name, bak.lastPathComponent];
        } else {
            [A2Log criterion:@"[A2-FIX] %@ 备份后写回失败：%@", name, writeErr.localizedDescription];
        }
    }
}

static NSString *A2LaunchDetectFpeEmulatorMod(NSString *gameDir) {
    if (gameDir.length == 0) return nil;
    NSString *modsDir = [gameDir stringByAppendingPathComponent:@"mods"];
    BOOL isDir = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:modsDir isDirectory:&isDir] || !isDir) {
        [A2Log log:@"[A2-SFPEW] 兼容层：该实例没有 mods 目录（%@）⇒ 不做 FPE 模组检测", modsDir];
        return nil;
    }
    NSError *scanError = nil;
    A2ModScanner *scanner = [[A2ModScanner alloc] initWithModsDirectory:modsDir error:&scanError];
    if (scanner == nil) {
        [A2Log log:@"[A2-SFPEW] 兼容层：mods 目录不可读（%@；%@）⇒ 不做 FPE 模组检测",
         modsDir, scanError.localizedDescription ?: @"原因未知"];
        return nil;
    }
    NSArray<A2LocalMod *> *mods = [scanner scanMods:&scanError];
    if (mods == nil) {
        [A2Log log:@"[A2-SFPEW] 兼容层：mods 扫描失败（%@）⇒ 不做 FPE 模组检测",
         scanError.localizedDescription ?: @"原因未知"];
        return nil;
    }
    NSSet<NSString *> *fpeModIDs = [NSSet setWithObjects:@"angelica", @"actinium", nil];
    for (A2LocalMod *mod in mods) {
        if (mod.isEnabled && [fpeModIDs containsObject:mod.modID]) return mod.modID;
    }
    return nil;
}

// ★2026-12-12 JNA 自动选择★
// 26.3 的 JNA 5.13 原生 API = 6.1.6；26.4 的 JNA 5.17 原生 API = 7.0.4。
// 包内同时放 Frameworks/jna/6.1.6 与 Frameworks/jna/7.0.4，按实例实际 jar 选择；
// 找不到匹配目录时回退根 Frameworks（6.1.6），并由 patchjna_agent 做版本串兼容。
static NSComparisonResult A2CompareJnaVersion(NSString *a, NSString *b) {
    NSArray<NSString *> *pa = [a componentsSeparatedByString:@"."];
    NSArray<NSString *> *pb = [b componentsSeparatedByString:@"."];
    NSUInteger n = MAX(pa.count, pb.count);
    for (NSUInteger i = 0; i < n; i++) {
        NSInteger va = i < pa.count ? pa[i].integerValue : 0;
        NSInteger vb = i < pb.count ? pb[i].integerValue : 0;
        if (va != vb) return va < vb ? NSOrderedAscending : NSOrderedDescending;
    }
    return NSOrderedSame;
}

static NSString *A2SelectJnaNativeDirectory(NSString *gameDir,
                                            NSString *gameHome,
                                            NSString **outJarVersion,
                                            BOOL *outNeedsLegacyPatch) {
    NSString *frameworks = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks"];
    NSString *fallback = frameworks;
    if (outJarVersion) *outJarVersion = nil;
    if (outNeedsLegacyPatch) *outNeedsLegacyPatch = NO;
    if (gameDir.length == 0) return fallback;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *libraryRoots = [NSMutableArray array];
    if (gameDir.length > 0) {
        [libraryRoots addObject:[gameDir stringByAppendingPathComponent:@"libraries"]];
    }
    if (gameHome.length > 0) {
        [libraryRoots addObject:[gameHome stringByAppendingPathComponent:@"libraries"]];
    }
    // versions/<id> ⇒ minecraft/libraries（全局库）
    NSString *minecraftRoot = [[gameDir stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
    if (minecraftRoot.length > 0) {
        [libraryRoots addObject:[minecraftRoot stringByAppendingPathComponent:@"libraries"]];
    }
    NSString *best = nil;
    for (NSString *libraryRoot in libraryRoots) {
        NSString *jnaRoot = [libraryRoot stringByAppendingPathComponent:@"net/java/dev/jna/jna"];
        NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:jnaRoot error:NULL];
        for (NSString *entry in entries) {
            if (entry.length == 0 || [entry hasPrefix:@"."]) continue;
            NSString *jar = [[jnaRoot stringByAppendingPathComponent:entry]
                             stringByAppendingPathComponent:[NSString stringWithFormat:@"jna-%@.jar", entry]];
            if (![fm fileExistsAtPath:jar]) continue;
            if (best == nil || A2CompareJnaVersion(entry, best) == NSOrderedDescending) {
                best = entry;
            }
        }
        if (best == nil) {
            // 兼容扁平 jars：libraries/net/java/dev/jna/jna/jna-5.17.0.jar
            NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:jnaRoot error:NULL];
            for (NSString *file in files) {
                if (![file hasPrefix:@"jna-"] || ![file hasSuffix:@".jar"]) continue;
                NSString *v = [file substringWithRange:NSMakeRange(4, file.length - 4 - 4)];
                if (best == nil || A2CompareJnaVersion(v, best) == NSOrderedDescending) {
                    best = v;
                }
            }
        }
    }

    BOOL needs7 = (best != nil && A2CompareJnaVersion(best, @"5.14.0") != NSOrderedAscending);
    NSString *nativeVersion = needs7 ? @"7.0.4" : @"6.1.6";
    NSString *dir = [frameworks stringByAppendingPathComponent:
                     [NSString stringWithFormat:@"jna/%@", nativeVersion]];
    NSString *lib = [dir stringByAppendingPathComponent:@"libjnidispatch.jnilib"];
    if (![fm fileExistsAtPath:lib]) {
        dir = fallback;
        lib = [frameworks stringByAppendingPathComponent:@"libjnidispatch.jnilib"];
        if (needs7 && outNeedsLegacyPatch) *outNeedsLegacyPatch = YES;
    }
    if (outJarVersion) *outJarVersion = best;
    return dir;
}

/// ★默认渲染器按版本推导★（用户/实例显式选择永远优先）
///   26.2 / 26.3 → metallum（当前唯一验证过的 Metal 面）
///   26.1 及其它 26.x → MobileGlues（GL3.2+ 需要它）
///   ★1.17 – 1.21.x → 系统 GLES 3.0（EAGL，`libeagl.dylib`）★ —— 2026-10-31 决定：
///     临时改成宿主自带后端（EGL = 本二进制的假 EGL → CAEAGLLayer 上屏，GL 层 = MobileGlues）；
///     MobileGlues 仍作为可选项保留（设置 → 运行环境 → 渲染器）。
///   1.13 – 1.16 → NG-GL4ES / KW（`libnggl4es.dylib`；GL 2.1 兼容档，
///     2026-12-12 真机 1.16.5 已到 Initializing game/字体探针；MG+SFPEW 在该档崩溃）
///   1.12 及更早 → NG-GL4ES / KW（GL1.x/2.x 固定管线；不可用时由调用点回退 gl4es）
///
/// ★[A2-SFPEW] 完全隔离的档位（★默认关★）★
///   只有两个条件同时成立才会改变返回值：① 该实例**显式选了** SFPEW（`instanceRenderer`）；
///   ② MC ≤ 1.16。其它任何组合（含没选、以及 1.17+/26.x）都走下面**一字未改**的既有映射。
///   ★为什么把「实例里选了什么」作为参数传进来、而不在这里读 NSUserDefaults★：
///     默认推导必须是纯函数（同一对 (major, minor) + 同一份实例设置 ⇒ 同一结果），
///     读取点仍然只有调用方那一处（唯一真相源）。
static NSString *A2DefaultRendererForVersion(NSInteger major, NSInteger minor,
                                             NSString *instanceRenderer) {
    // ★SFPEW 档位（默认关）★：`glBegin`/矩阵栈/光照这批固定管线调用 → GLSL。
    //   ★只管 ≤1.16★：1.13–1.16 与 1.12 及以下都是固定管线为主的老版本；1.17+ 一律不接
    //   （它们的现代 GL 3.2+ 路径由既有渲染器负责，本档位不许沾边）。
    if (major == 1 && minor <= 16 &&
        [instanceRenderer isEqualToString:A2RendererSFPEWDylibName]) {
        return A2RendererSFPEWDylibName;
    }
    if (major >= 26) {
        // ★2026-12-12 26.4★ metallum_agent v16 是 mc26.4-family：
        //   26.4 时 agent 会走 classes263 类集并启用 Vulkan→Metal swap
        //   （metallum.mc264.vulkanSwap 默认开），绕过 26.3 的
        //   SPIRV-Cross/Vulkan pipeline 编译失败。26.4 也用 metallum。
        if (major == 26 && minor >= 2 && minor <= 4) return @"libmetallum.dylib";
        return @"libmobileglues.dylib";
    }
    // ★EAGL 已移除（2026-11-08）★：1.17+ 的默认渲染器改为 MobileGlues（GL 3.2+ 翻译到宿主 GLES）。
    if (major == 1 && minor >= 17) return @"libmobileglues.dylib";
    // ★2026-12-12 lastlog-213/202/203/205★ 1.13–1.16 是 GL 2.1 兼容档（仍有固定管线）：
    //   MG+SFPEW 在 1.16.5 真机崩在 SFPEW→ANGLE 客户端数组（memmove），
    //   而同一批真机里 NG-GL4ES/KW（libnggl4es.dylib）能到 Initializing game/字体探针，
    //   报 “GL version 3.1 Krypton Wrapper / Using VBOs: Yes”。
    //   ⇒ 1.13–1.16 默认用 KW；1.17+ 才回到 MG（GL 3.2 core）。
    // mode32：MG+SFPEW 已修通，恢复 1.13–1.16 默认 MG；KW 只保留 ≤1.12.2/手动选择。
    if (major == 1 && minor >= 13) return @"libmobileglues.dylib";
    if (major == 1 && minor <= 12) {
        // ★[A2-GL2] 自研固定管线档位（★默认关★）★
        //   判据只有一个：`a2_gl2_shim_enabled()`（环境变量 A2_GL2_SHIM，值 "0"/空/未设 ⇒ 关）。
        //   开启后「固定管线实现者」从渲染器 dylib 换成本进程的 a2_gl2_shim：
        //     立即模式（glBegin/glEnd）、矩阵栈、客户端顶点数组 → GLES3 VBO + 着色器绘制。
        //   两处入口已接（见 a2_gl2_shim.h 文件头）：`a2_gl_bridge_gles_getprocaddress`
        //   与假 EGL 的 `eglGetProcAddress`。
        //   ★本轮边界（如实）★：包内还没有独立的 `liba2gl2.dylib` ⇒ 这一档**不换 dylib**，
        //   仍取 KW（它提供 EGL 门面 + ES3 上下文）；本层只承担固定管线语义。
        //   关闭时（默认）本分支与接入前完全等价。
        if (a2_gl2_shim_enabled()) {
            [A2Log criterion:@"[A2-GL2] 档位=自研固定管线：MC %ld.%ld ⇒ 固定管线入口由本进程 "
                              @"a2_gl2_shim 承担（判据 A2_GL2_SHIM=1）；dylib 仍取 %@（EGL 门面 + ES3 上下文）",
             (long)major, (long)minor, A2RendererNGGL4ESKWDylibName];
        }
        return A2RendererNGGL4ESKWDylibName;
    }
    return @"libgl4es_114.dylib";   // 远古轨道（classic/Alpha/Beta，major=0）仍走老线兼容底
}

/// 从目录名取 LWJGL 版本号：lwjgl-341 → 341，lwjgl-2 → 200（便于比较大小）
static NSInteger A2LwjglVersionNumber(NSString *dirName) {
    NSString *s = [dirName stringByReplacingOccurrencesOfString:@"lwjgl-" withString:@""];
    NSMutableString *digits = [NSMutableString string];
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c >= '0' && c <= '9') [digits appendFormat:@"%C", c];
        else break;
    }
    if (digits.length == 0) return 0;
    NSInteger v = digits.integerValue;
    return (digits.length <= 2) ? v * 100 : v;   // "2"/"29" → 200/2900 量级修正
}

/// ★按 MC 版本挑 LWJGL★ 1.12.2 及更早用 LWJGL 2.x，1.13+ 用 3.x 里最高的那套。
/// 只有一套时直接用它（现状），将来多套并pack 时不会错配。
static NSString *A2LaunchPickLWJGLDir(NSString *libsRoot, NSInteger mcMajor, NSInteger mcMinor) {
    NSArray<NSString *> *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:libsRoot error:nil];
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    for (NSString *name in entries) {
        if (![name hasPrefix:@"lwjgl-"]) continue;
        BOOL isDir = NO;
        NSString *full = [libsRoot stringByAppendingPathComponent:name];
        if ([NSFileManager.defaultManager fileExistsAtPath:full isDirectory:&isDir] && isDir) {
            [dirs addObject:name];
        }
    }
    if (dirs.count == 0) return nil;

    // ★2026-12-05 lastlog-134 / 老 Air latestlog-9★
    //   1.12.2 不能再用 lwjgl-2 + a2_gl2_shim：shim 把世界帧拆成几十万次
    //   4 顶点 draw，整帧画不完（lastlog-134 只 swap 1 次）。
    //   老 Air 的已验证路径是 LWJGL 3.3.3 + lwjgl-lwjglx.jar + KW gl4es；
    //   1.7.10 / 1.8.9 同档。
    // ★2026-12-06 回滚：1.0–1.5.2 仍用 333★
    //   lastlog-209：lwjgl-2 fat jar 的 GL11.glLoadIdentity 直接进
    //   ANGLE `gl::GLES1State::loadMatrix` ⇒ SIGBUS。lwjgl-2 不再用于游戏。
    BOOL wantsLWJGL2 = NO;
    NSMutableArray<NSString *> *preferred = [NSMutableArray array];
    for (NSString *name in dirs) {
        NSInteger v = A2LwjglVersionNumber(name);
        BOOL is2 = (v < 300);
        if (is2 == wantsLWJGL2) [preferred addObject:name];
    }
    if (preferred.count == 0) preferred = dirs;   // 没有对口档位 ⇒ 用现有的（并如实提示）

    // ★2026-10-31 26.3 的 LWJGL 档位★
    //   真机证据（iPhone X / 26.3）：启动卡在 org.lwjgl.sdl.SDLKeyboard$Functions 类初始化。
    //   26.3 的版本 JSON 按 LWJGL 3.4.3 声明（含 lwjgl-sdl），而 3.4.1 的 classpath 上
    //   根本没有 org.lwjgl.sdl.*（SDL 模块 3.4.0 才引入）。包内同时带 341/343：
    //     26.2 → 341（GLFW 路径）
    //     26.3+ → 343（SDL3 路径）
    //   其余版本仍沿用「取最大 3.x」的旧口径。
    NSInteger wantedVer = 0;
    if (mcMajor >= 26) {
        // ★26.3 iOS 的已验证栈是 LWJGL 3.4.1（合并 jar 自带 512 个 SDL 类）★
        //   包内 `liblwjgl.dylib` 只有 3.4.1 一套（325,888 B）。3.4.3 的 core jar
        //   在 MemoryUtil.<clinit> 调 `ngetPageSize()`，3.4.1 native 没有这个 JNI，
        //   26.3 会在 NativeLibrariesBootstrap 直接 UnsatisfiedLinkError 闪退。
        //   26.2 / 26.3 都走 341；26.4+ 才保留 343 入口（等 3.4.3 iOS native 落地）。
        // ?2026-12-12 26.4? ???? 3.4.1 ? liblwjgl.dylib?301K??
        //   3.4.3 core ? MemoryUtil.<clinit> ? ngetPageSize?3.4.1 native ???
        //   ? UnsatisfiedLinkError?26.4 ?? 341??? jar ?? 512 ? SDL ???
        //   ? 3.4.3 iOS native ???? 343?
        wantedVer = 341;
    } else if (mcMajor == 1 && mcMinor >= 21) {
        wantedVer = 341;
    } else if (mcMajor == 1 && mcMinor <= 12) {
        // 老 Air 同款：1.12.2 / 1.7.10 / 1.8.9 都走 LWJGL 3.3.3 + LWJGLX。
        // 配套的主二进制 JNI 桥（ThreadLocalUtil.nsetupEnvData）见
        // Natives/Renderer/a2_gl2_jni_bind.m 末尾。
        wantedVer = 333;
    } else if (mcMajor == 1 && mcMinor >= 13) {
        // ★2026-11-01 1.19.2 真机证据★ 这些版本按 LWJGL 3.3.1 声明并调用
        //   STBIIOCallbacks.mallocStack(MemoryStack)，3.4.1 已删掉该方法 ⇒
        //   NoSuchMethodError 导致 Rendering overlay 崩溃。1.13–1.20 一律用 331。
        wantedVer = 331;
    }
    if (wantedVer > 0 && !wantsLWJGL2) {
        NSString *exact = nil, *above = nil;
        NSInteger aboveVer = 0;
        for (NSString *name in preferred) {
            NSInteger v = A2LwjglVersionNumber(name);
            if (v == wantedVer) { exact = name; break; }
            if (v > wantedVer && (above == nil || v < aboveVer)) { above = name; aboveVer = v; }
        }
        if (exact) {
            [A2Log criterion:@"[A2-LWJGL] 档位命中：MC %ld.%ld ⇒ 期望 %ld，选 %@",
             (long)mcMajor, (long)mcMinor, (long)wantedVer, exact];
            preferred = [@[exact] mutableCopy];
        } else if (above) {
            [A2Log criterion:@"[A2-LWJGL] ⚠ 无 %ld 档位，退到最近的更高档 %@（MC %ld.%ld）",
             (long)wantedVer, above, (long)mcMajor, (long)mcMinor];
            preferred = [@[above] mutableCopy];
        } else {
            [A2Log criterion:@"[A2-LWJGL] ⚠ 无 %ld 及以上档位 ⇒ 继续用现有最大档（MC %ld.%ld）",
             (long)wantedVer, (long)mcMajor, (long)mcMinor];
        }
    }

    [preferred sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [@(A2LwjglVersionNumber(a)) compare:@(A2LwjglVersionNumber(b))];
    }];
    NSString *chosen = preferred.lastObject;

    [A2Log criterion:@"[A2-LWJGL] 选择 %@（MC %ld.%ld ⇒ 需要 LWJGL %@；可选：%@）",
     chosen, (long)mcMajor, (long)mcMinor, wantsLWJGL2 ? @"2.x" : @"3.x",
     [dirs componentsJoinedByString:@","]];
    if (preferred.count != dirs.count && preferred.count > 0) {
        // 有对口档位就行；下面的兜底提示只在完全没对上时出现
    }
    return [libsRoot stringByAppendingPathComponent:chosen];
}

@interface A2LaunchSession ()
/// 启动失败页（finish() 在定义之前调用 ⇒ 需要前置声明）
+ (void)a2_presentLaunchFailureWithMessage:(NSString *)message returnCode:(NSInteger)rc;
@end

@implementation A2LaunchSession

+ (BOOL)runtimeChainEnabled {
    return [A2LaunchRunner runtimeChainEnabled];
}

+ (BOOL)jvmAlreadyCreated {
    return a2_launch_jvm_created() != 0;
}

+ (void)startCurrentVersionWithCompletion:(void (^)(A2LaunchSessionResult *))completion {
    if (completion == nil) return;

    // ★2026-11-01 声音★ 真机：画面已出、OpenAL initialized、Sound engine started，但没有任何声音。
    //   原因是没有把 AVAudioSession 设成 playback 并激活 —— OpenAL 能初始化，输出却被系统静音。
    //   这里在启动链最开始显式激活一次（失败只记日志，不阻断启动）。
    {
        NSError *a2AudioErr = nil;
        AVAudioSession *a2Session = AVAudioSession.sharedInstance;
        [a2Session setCategory:AVAudioSessionCategoryPlayback
                          mode:AVAudioSessionModeDefault
                       options:0
                         error:&a2AudioErr];
        [a2Session setActive:YES error:&a2AudioErr];
        [A2Log criterion:@"[A2-AUDIO] 会话激活 category=playback active=YES err=%@",
         a2AudioErr.localizedDescription ?: @"(none)"];

        // ★2026-11-01 无声音★ 设备初始化成功（CoreAudio Default）但没有任何输出，
        //   需要 openal-soft 自己的日志才能判断是后端没出音还是源没播放。
        //   ALSOFT_LOGLEVEL=3（debug）+ 日志落 Documents，随 lastlog 一起导出。
        NSString *alDir = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        NSString *alLog = [NSString stringWithFormat:@"%@/openal.log", alDir ?: NSTemporaryDirectory()];
        setenv("ALSOFT_LOGLEVEL", "3", 1);
        setenv("ALSOFT_LOGFILE", alLog.UTF8String, 1);
        [A2Log criterion:@"[A2-AUDIO] openal 日志已开启 path=%@", alLog];

        // ★老 Air 口径★：不默认打开 GL2 探针/接管；KW 自己的 FPE 负责固定管线。
        //   需要取证时显式设 A2_GL2_PROBE=1 / A2_GL2_SHIM=1。
    }

    void (^finish)(BOOL, NSInteger, NSString *) = ^(BOOL started, NSInteger rc, NSString *message) {
        A2LaunchSessionResult *r = [A2LaunchSessionResult resultWithStarted:started
                                                                 returnCode:rc
                                                                    message:message];
        dispatch_async(dispatch_get_main_queue(), ^{
            // ★崩溃界面（用户要求 2026-10-18）★ 启动失败时不要只是闪退：
            //   弹一个可读的失败页，写清「停在哪一步 / 失败码 / 怎么下一步」，
            //   并提供「打开日志」直接看 lastlog。成功路径完全不受影响。
            if (!started) {
                [A2LaunchOverlay hide];   // 遮罩先收，失败页才看得见
                [A2LaunchSession a2_presentLaunchFailureWithMessage:message returnCode:rc];
            }
            completion(r);
        });
    };

    if (![self runtimeChainEnabled]) {
        // ★开关=关的判据行★（默认关 ⇒ 与旧版零行为差异）
        [A2Log log:@"[A2-CHAIN] 开关=关（debug.rt_p1_runtime / RT_P1_RUNTIME / 标志文件）⇒ 零副作用返回，行为与旧版一致"];
        // ★[A2-JITVM] 判据行（gate 步）★：属于「未就绪路径」—— 还没走到判据
        //   （verdict=Unknown）且 enable=0，与「失败路径」（判据跑过、不合格）在 verdict/reason 两处分得开。
        [A2Log log:@"%@", [A2LaunchFailure jitvmLineWithStep:@"gate"
                                                      verdict:A2JITReadinessVerdictUnknown
                                                    enableJIT:NO
                                                   reasonText:@"自研启动链未启用（开关=关）"
                                                     evidence:nil]];
        finish(NO, 0, @"自研启动链未启用（设置 → 诊断 → 运行环境 · 启动链）");
        return;
    }
    // ★开关=开的判据行★
    // ========================================================================
    // ★JIT 闸门（启动链的唯一入口）★
    // ------------------------------------------------------------------------
    // 判据 → 申请 → 等待 → 回调，全部在 Natives/Support 的一处（A2JITEnabler；
    // 移植自老 Air 的 invokeAfterJITEnabled: 机制）。本层只做两件事：
    //   · 已就绪 ⇒ 放行（26.2 上「JIT 已就绪」的行为与之前逐字一致，只多一行判据）；
    //   · 未就绪 ⇒ ★本次启动到此为止★（不写计划、不建 VM、不往下走一步），
    //     由模块先弹「正在等待 JIT」再拉起使能器；回调里成功才重新进入启动链。
    // ★为什么必须是「无条件 return」★：无 JIT 建 VM = HotSpot 首帧取指 SIGBUS
    //   （直接闪退，连失败页都没有）—— 这条分支里任何一个能继续往下的缝隙都不允许存在。
    // ========================================================================
    // ★在途护栏★ 等待期间再点一次「启动」不许叠第二条启动请求
    //   （叠了会在回调里跑两次启动 ⇒ 两个 VM）。标记只在主线程读写：本方法的所有调用点
    //   （首页启动按钮 / AppDelegate 的「重挂后自动继续」）都在主线程。
    static BOOL sWaitingForJIT = NO;
    if (sWaitingForJIT) {
        [A2Log criterion:@"[A2-JIT-ENABLER] 仍等待中，本次启动已终止（上一条请求还在等 JIT，不叠第二次启动）"];
        // 这不是失败（有别的启动请求在等）⇒ 不弹失败页，只把「本次没启动」如实带回去。
        dispatch_async(dispatch_get_main_queue(), ^{
            completion([A2LaunchSessionResult resultWithStarted:NO
                                                     returnCode:0
                                                        message:@"正在等待 JIT：本次启动已终止（请先处理「正在等待 JIT」窗口里的提示）"]);
        });
        return;
    }

    // ★老 Air 口径★ isJITEnabled 为真（entitlement / CS_DEBUGGED）就**直接启动**，
    //   不再走自造的握手/尺寸等待；只有它也为假才去拉起使能器并等待。
    if (!A2JITIsEnabled(0) && ![A2JITEnabler isJITReadyNow]) {
        [A2Log criterion:@"[A2-JIT-ENABLER] 未就绪 ⇒ 中止启动（不建 VM）（先弹等待窗 → 再拉起使能器 → 拿到 JIT 才重新启动）"];
        // ★2026-11-01 UX★ 真机反馈：卡在等待窗时界面没有任何说明，用户不知道在等什么。
        //   这里在主线程给一条明确提示（不阻断流程，拿到 JIT 后照常继续）。
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *top = [A2LaunchAlertPresenter topViewController];
            // ★提示文案按 JIT 来源分两种★
            //   内建 StikJIT：不需要用户去别的 App 操作，说"内建引擎正在开"即可；
            //   外部工具：才提示保持 StikDebug 在前台完成授权。
            NSString *jitPref = [NSUserDefaults.standardUserDefaults stringForKey:@"a2jit.preferredSource"];
            BOOL builtinJIT = [jitPref isEqualToString:@"builtin"];
            NSString *hint = builtinJIT
                ? @"正在等待 JIT：内建引擎正在开启，完成后会自动继续"
                : @"正在等待 JIT：请保持 StikDebug 在前台并完成授权，之后会自动继续";
            [A2Toast show:hint
                    inView:top.view ?: [A2LaunchAlertPresenter topWindow]];
        });
        sWaitingForJIT = YES;
        __block BOOL resumed = NO;   // ★重入护栏★：同一次等待只认第一次回调
        [A2JITEnabler ensureJITThen:^(BOOL ok) {
            if (resumed) {
                [A2Log criterion:@"[A2-JIT-ENABLER] 仍等待中，本次启动已终止（重复回调已忽略）"];
                return;
            }
            resumed = YES;
            sWaitingForJIT = NO;
            if (!ok) {
                NSString *why = [A2JITEnabler lastFailureReason] ?: @"原因未知";
                [A2Log criterion:@"[A2-JIT] 没拿到 JIT ⇒ 出失败页（不建 VM）：%@", why];
                finish(NO, 0, [NSString stringWithFormat:
                               @"没有拿到 JIT：%@。\n请按提示为 Air2 开启 JIT 后重试（安装源与所走路径见日志 [A2-JIT-SRC] 行）。", why]);
                return;
            }
            // ★回调说「已就绪」也要现场再问一次判据★：判据只在一处，回调只是信号；
            //   两者不一致时以判据为准（宁可停，也不带着可疑状态进链）。
            if (![A2JITEnabler isJITReadyNow]) {
                NSString *why = [A2JITEnabler lastFailureReason] ?: @"现场判据仍未通过";
                [A2Log criterion:@"[A2-JIT-ENABLER] 仍等待中，本次启动已终止（回调称已就绪，现场判据仍否：%@）", why];
                finish(NO, 0, [NSString stringWithFormat:
                               @"没有拿到 JIT：%@。\n请按提示为 Air2 开启 JIT 后重试（安装源与所走路径见日志 [A2-JIT-SRC] 行）。", why]);
                return;
            }
            [A2Log criterion:@"[A2-JIT] 已拿到 JIT ⇒ 重新进入启动链（第二轮判据即就绪）"];
            // ★把调用方的 completion 一路带下去★：否则外层调用者永远等不到结果
            //   （首页的加载态会一直转，90s 看门狗再补一句「没返回」）。
            [A2LaunchSession startCurrentVersionWithCompletion:completion];
        }];
        return;   // ★回调不在本调用栈里发生★（模块保证异步）；本次启动到此为止
    }
    [A2Log log:@"[A2-JIT] 已就绪 ⇒ 直接启动（判据明细见上一条 [A2-JIT-ENABLER] 行）"];

    [A2Log log:@"[A2-CHAIN] 开关=开 ⇒ 走自研链（① 下发 JIT 脚本 → ② 探测 JIT → ③ 建 VM）"];

    A2Version *version = A2VersionManager.shared.currentVersion;
    if (version == nil) {
        finish(NO, 0, @"还没有选中版本");
        return;
    }

    NSString *bundle = NSBundle.mainBundle.bundlePath;
    NSString *gameHome = A2VersionManager.shared.gameHome ?: @"";
    NSString *gameDir = version.gameDirectory ?: gameHome;
    A2RepairJsonListFiles(gameDir, A2VersionIsModern(version.name));
    // ★实例路径的唯一计算处（[A2-INSTANCE]）★
    //   libraries/ 与 assets/ 也由 A2GamePath 给出 —— 安装侧的落点（同一对象的
    //   librariesHome/assetsHome）就是这么算的；此前这里手拼了同一对字符串，
    //   虽与本处取值相同，但那是「同一知识的两份拷贝」⇒ 收敛到一处。
    A2GamePath *canonicalPath = [A2GamePath pathWithGameHome:gameHome];
    NSString *librariesDir = [canonicalPath librariesHome];
    NSString *assetsDir = [canonicalPath assetsHome];
    NSString *versionJar = [version.versionPath stringByAppendingPathComponent:
                            [version.name stringByAppendingPathExtension:@"jar"]];
    NSString *javaJarDir = [bundle stringByAppendingPathComponent:@"Java"];
    NSString *entryJar = [javaJarDir stringByAppendingPathComponent:A2LaunchJavaEntryJarName];
    NSString *patchJar = [javaJarDir stringByAppendingPathComponent:A2LaunchJavaPatchJarName];
    NSString *frameworks = [bundle stringByAppendingPathComponent:@"Frameworks"];
    // ★按版本挑 LWJGL 目录★（原来恒定取第一个，多套并pack 时会错配）
    NSInteger a2McMajor = 0, a2McMinor = 0;
    [A2LegacyProfile parseNumericVersionID:version.name major:&a2McMajor minor:&a2McMinor];

    // ★[A2-GL2] 固定管线层：只处理 1.12 及以下的客户端数组/立即模式★
    //   ★2026-12-05 lastlog-66★：KW/gl4es 的固定管线在这条 iOS 链路上并不完整：
    //   GL11.glLoadIdentity 走 liblwjgl_opengl 的 JNI 中继（不经过任何按名解析器），
    //   最终落到 ANGLE 的 GLES1State::loadMatrix / ContextPrivateLoadIdentity ⇒ SIGBUS。
    //   因此 1.12 及以下默认启用自研 GL2 JNI 抢占（A2Gl2Gl11Bind → a2_gl2_shim），
    //   把 7 个固定管线入口在 native 入口层换掉。
    //   实例 gl2FixedPipeline 显式设置仍优先；显式关可回退 KW 自带 FPE 做对照。
    //   只设环境变量，不改 libname；GL2 层通过 JNI 抢占 org.lwjgl.opengl.GL11。
    // 1.16.5 明确不走固定管线：只允许 1.12 及以下（且尊重实例关闭）。
    BOOL a2GL2Eligible = (a2McMajor == 1 && a2McMinor > 0 && a2McMinor <= 12);

    // ★2026-12-05 lastlog-134★ 1.12 改回老 Air 的 LWJGL333+KW 后，GL2 shim
    //   必须关：它只接管 lwjgl-2 的 GL11/GL11C 入口；而且世界帧会被拆成
    //   几十万次 4 顶点 draw（lastlog-134 只 swap 1 次）。实例里的旧开关
    //   保留但不再对 1.12 生效，避免把这次 KW 对照又带回 shim。
    BOOL a2WantGL2 = NO;
    if (a2GL2Eligible && version.isolation.gl2FixedPipelineSet) {
        [A2Log criterion:@"[A2-GL2] 实例固定管线层=开，但 1.12 已切回 LWJGL333+KW，忽略该开关"];
    }
    NSString *a2GL2Source = !a2GL2Eligible
        ? @"1.16 专用 FBO 上屏（GL2 关闭）"
        : @"1.12 及以下 KW 自带固定管线（GL2 不叠加）";
    if (a2WantGL2) {
        setenv("A2_GL2_SHIM", "1", 1);
        [A2Log criterion:@"[A2-GL2] 固定管线层=开（MC %ld.%ld，来源=%@）",
         (long)a2McMajor, (long)a2McMinor, a2GL2Source];
    } else {
        unsetenv("A2_GL2_SHIM");
        [A2Log criterion:@"[A2-GL2] 固定管线层=关（MC %ld.%ld，来源=%@）",
         (long)a2McMajor, (long)a2McMinor, a2GL2Source];
    }

    // ★2026-12-05 lastlog-136/137★ 1.12 暂不启用 A2InputRouter=1：
    //   用户实测 GL2=关（LWJGL333+KW）时旧直投路径触摸是好的；新路由
    //   只在 GL2 开的老包上出问题。这里保持旧路径，避免为了查黑屏
    //   又把触摸弄坏。需要 A/B 时再用环境变量显式开。
    //
    // ★2026-12-05 lastlog-144★ KW 的 FPE 用 glVertexAttribPointer 传客户端
    //   堆指针（buf=0、stride/type 都合法），但 ES3 下 ANGLE 仍以
    //   0x502 拒绝整次 draw。老 Air 的 egl_bridge 走的是 ES2 客户端数组；
    //   这里对 1.12 强制 A2KWContextMode=es2 做一次对照（键由
    //   a2_gl_bridge.m 的 ⑥ 读取；不在设置页暴露，测完可删）。
    if (a2McMajor == 1 && a2McMinor > 0 && a2McMinor <= 12) {
        // raw resolver 对照：回到老 Air 的 ES3 config/context。
        // 注意：上一版把 NSUserDefaults 写成 es2 会持久化，这里必须显式改回 es3。
        [NSUserDefaults.standardUserDefaults setObject:@"es3" forKey:@"A2KWContextMode"];
        [NSUserDefaults.standardUserDefaults synchronize];
        [A2Log criterion:@"[A2-KW] 1.12 raw 对照：A2KWContextMode=es3（老 Air 同档）"];
    }

    NSString *libsRoot = [bundle stringByAppendingPathComponent:@"libs"];
    NSString *lwjglDir = A2LaunchPickLWJGLDir(libsRoot, a2McMajor, a2McMinor);
    if (lwjglDir.length == 0) {
        lwjglDir = A2LaunchFirstSubdirectory(libsRoot, @"lwjgl-");
    }

    // ========================================================================
    // ★[RENDER-SEL] 渲染后端：用户选择 → 已解析的 dylib 名★
    // ------------------------------------------------------------------------
    // 取值来源：Air2 自己的 NSUserDefaults（键 A2SelectedRendererPrefKey，写点唯一 =
    // A2RuntimeSettings 的渲染器行）。缺省 ⇒ 主推（自研 Metal）。
    // ★判据行★ `[A2-RENDERER] chosen=…(源: 用户选择; source=user)` ——
    //   中文与稳定 tag 并存：真机换语言也能 grep 到（source=user / source=default）。
    // ★选到未内置的 ⇒ 如实阻断★（不给 VM，不静默换一个渲染器）。
    // ========================================================================
    // ★实例级覆盖优先★：实例设置 → 启动配置 → 渲染器（写点 = A2VersionSettingsViewController）。
    //   实例没选（空）⇒ 落回全局设置 → 缺省值；source 字段区分三种来源。
    // ★按版本自动选择渲染器★：≤1.12 KW；1.13–1.16 MG(+SFPEW)；1.17–26.1 MG；26.2+ metallum。
    NSString *instanceRenderer = nil;
    NSString *selRenderer = [A2RendererCatalog defaultIdentifierForMajor:a2McMajor minor:a2McMinor];
    BOOL rendererFromUser = NO;
    NSString *autoRendererID = selRenderer;
    A2Renderer *renderer = [A2RendererCatalog candidateForIdentifier:selRenderer]
        ?: [A2RendererCatalog defaultCandidate];

    // ★[A2-SFPEW] ★隔离档位启用★（唯一的启用判据行）★
    //   走到这里 ⇒ 版本闸门已过（上面的越界拦截）+ 选择来源已定（实例/全局）。
    //   ★这一行只在本档位命中时出现★：不选它时整段代码一行日志都不打（不影响其它版本的日志证据）。
    if ([renderer.identifier isEqualToString:A2RendererSFPEWDylibName]) {
        [A2Log criterion:@"[A2-SFPEW] ★隔离档位启用★ MC %ld.%ld ⇒ 走 SFPEW（不影响其它版本）",
         (long)a2McMajor, (long)a2McMinor];
    }

    // ★默认推导的回退（只对「没人显式选过」生效）★
    //   ≤1.12 的默认项是 NG-GL4ES / KW；它不在包内（或文件在但 dlopen 不起来）⇒ 退到同一家族
    //   的老线 gl4es（同一份选择逻辑里回退，不是在下游偷偷换后端）。
    //   用户/实例显式选了它 ⇒ 不走这里：下面 isBundled 闸门会如实阻断并给出原因。
    if (!rendererFromUser && [renderer.identifier isEqualToString:A2RendererNGGL4ESKWDylibName]) {
        NSString *fallbackWhy = [A2RendererCatalog bundleDiagnosisForCandidate:renderer
                                                              frameworksPath:frameworks];
        A2Renderer *compatFallback = [A2RendererCatalog candidateForIdentifier:@"libgl4es_114.dylib"];
        if (fallbackWhy != nil && compatFallback != nil) {
            [A2Log criterion:@"[A2-RENDERER] 回退 gl4es：默认项 %@ 不可用（%@）⇒ %@",
             renderer.identifier, fallbackWhy, compatFallback.identifier];
            renderer = compatFallback;
        }
    }

    NSString *rendererSource = @"version";
    NSString *rendererSourceWord = @"版本";
    if (!rendererFromUser) {
        [A2Log criterion:@"[A2-RENDERER] 默认按版本推导：MC %ld.%ld ⇒ %@",
         (long)a2McMajor, (long)a2McMinor, renderer.identifier];
    }
    [A2Log log:@"[A2-RENDERER] chosen=%@(源: %@; source=%@)",
                 renderer.identifier, rendererSourceWord, rendererSource];

    if (![A2RendererCatalog isBundled:renderer frameworksPath:frameworks]) {
        NSString *nameKey = [A2RendererCatalog nameLocalizationKeyForIdentifier:renderer.identifier];
        NSString *name = [A2RuntimeStrings stringForKey:nameKey];
        if ([name isEqualToString:nameKey]) name = renderer.identifier;   // 缺 key ⇒ 技术名兜底
        // ★判据行带原因★：未内置有两种（缺文件 / 文件在但 dlopen 失败），分开写清
        NSString *why = [A2RendererCatalog bundleDiagnosisForCandidate:renderer
                                                      frameworksPath:frameworks] ?: @"原因未知";
        [A2Log criterion:@"[A2-COMPAT] ❌ 渲染器 %@ 未内置（%@）⇒ 阻断", renderer.identifier, why];
        finish(NO, 0, [NSString stringWithFormat:
                       @"%@\n（%@）",
                       [NSString stringWithFormat:[A2RuntimeStrings stringForKey:@"runtime.blocked.renderer"],
                        name, renderer.identifier],
                       why]);
        return;
    }

    // ========================================================================
    // ★[A2-SFPEW] 兼容层（默认关；按实例保存；本块只判「这一次启动用不用」）★
    // ------------------------------------------------------------------------
    // 语义对齐 ZL2 `isSfpewEnabledFor`：开关打开 ≠ 一定生效，先过三道闸门（逐条都在日志里留证）：
    //   ① 渲染器自己带固定管线（gl4es / NG-GL4ES / KW / 自研 GL2 层）⇒ ★禁止叠加★
    //      （两层翻译器互相打架；名单见 A2LaunchFixedPipelineOwnerForRenderer）；
    //   ② 该实例 mods 里已有 FPE 模拟模组（angelica / actinium）⇒ 关掉避免冲突；
    //   ③ 已选 SFPEW 独立档位 ⇒ 不叠第二层（那会把同一份 SFPEW 装两遍）。
    // ★开关值本身一字不改★：闸门只决定「本次启动是否生效」，用户勾了什么就还存什么。
    // ★关（默认）⇒ 一行「与之前一致」+ 一个纯 BOOL，启动参数与 GL 解析全部原样★。
    // ========================================================================
    BOOL sfpewCompat = NO;
    BOOL a2IntegratedSfpew = (a2McMajor == 1 && a2McMinor >= 13 && a2McMinor <= 16);
    if (a2IntegratedSfpew) {
        sfpewCompat = YES;
        [A2Log criterion:@"[A2-SFPEW] 1.13–1.16 集成 SFPEW+MG ⇒ 兼容层强制开"];
    } else if (!version.isolation.sfpewCompatLayer) {
        // ★默认路径★：开关关着 ⇒ 只留一行证词，下面所有启动参数与 GL 解析原样。
        [A2Log criterion:@"[A2-SFPEW] 兼容层开关=关 ⇒ 与之前一致"];
    } else if ([renderer.identifier isEqualToString:A2RendererSFPEWDylibName]) {
        // ★已选独立档位★：渲染器本身就是 SFPEW，再叠一层就是把同一份实现装两遍。
        [A2Log criterion:@"[A2-SFPEW] 兼容层开关=开（实例=%@，渲染器=%@）⇒ 已选 SFPEW 独立档位，不叠加兼容层",
         version.name, renderer.identifier];
    } else {
        // ★两道闸门并列判定、各打一行★：任一命中都强制不生效，但两条都要留证 ——
        //   写成 if/else 会让「渲染器自带 FPE」把「已装 FPE 模组」这条原因整段盖掉，
        //   真机上只能看到一半原因，正是最难定位的那种日志。
        NSString *fixedPipelineOwner = A2LaunchFixedPipelineOwnerForRenderer(renderer.identifier);
        if (fixedPipelineOwner.length > 0) {
            [A2Log criterion:@"[A2-SFPEW] ⛔ 渲染器 %s 自带固定管线 ⇒ 不叠加",
             fixedPipelineOwner.UTF8String];
        }
        NSString *fpeModID = A2LaunchDetectFpeEmulatorMod(gameDir);
        if (fpeModID.length > 0) {
            [A2Log criterion:@"[A2-SFPEW] ⛔ 检测到 FPE 模组 %s ⇒ 不启用", fpeModID.UTF8String];
        }
        if (fixedPipelineOwner.length == 0 && fpeModID.length == 0) {
            sfpewCompat = YES;
            [A2Log criterion:@"[A2-SFPEW] 兼容层开关=开（实例=%@，渲染器=%@）",
             version.name, renderer.identifier];
        }
    }

    // ========================================================================
    // ★[JRE-SEL] Java 运行时：用户选择 → 启动计划的 javaHome★
    // ------------------------------------------------------------------------
    // 取值来源：同一个 NSUserDefaults（键 A2SelectedJavaRuntimePrefKey，写点唯一 =
    // A2RuntimeSettings 的 Java 运行时行）。缺省 ⇒ 主推档（java-25-openjdk）。
    // ★判据行★ `[A2-JRE] chosen=…(源: 用户选择; source=user)`。
    // ★选到未内置/不完整的 ⇒ 如实阻断★（不自动换档）。
    // ========================================================================
    NSString *runtimesDir = [bundle stringByAppendingPathComponent:
                             [A2JavaRuntimeCatalog javaRuntimesDirectoryName]];
    // ★实例级覆盖优先★：实例设置 → 启动配置 → Java 运行时；空 ⇒ 全局 → 主推档。
    // ★按版本自动选择 JRE★：26.x→25；1.17–1.21→21；1.13–1.16→17；≤1.12→8。
    NSString *jreDir = [A2JavaRuntimeCatalog defaultDirectoryNameForMajor:a2McMajor minor:a2McMinor];
    NSString *javaHome = [runtimesDir stringByAppendingPathComponent:jreDir];
    NSString *jreSource = @"version";
    NSString *jreSourceWord = @"版本";
    [A2Log log:@"[A2-JRE] chosen=%@(源: %@; source=%@)", jreDir, jreSourceWord, jreSource];

    // ========================================================================
    // ★[FRAME-PERF] 渲染分辨率倍率：用户选择 → 启动链的表面尺寸★
    // ------------------------------------------------------------------------
    // 取值来源：同一个 NSUserDefaults（键 A2SelectedRenderScalePrefKey，写点唯一 =
    // A2RuntimeSettings 的渲染分辨率行）。缺省/非法 ⇒ 默认档（1.0，原生像素）。
    // ★判据行★ `[A2-RENDER] chosen=…(源: 用户选择; source=user)` —— 与
    //   [A2-RENDERER]/[A2-JRE] 同形；实际落到帧上的值另由 `[FRAME] scale=… px=…x…` 证明。
    // 语义：drawable 像素 = 表面像素 × 倍率（★逻辑尺寸/点不变★）。
    // ========================================================================
    NSString *selScale = [NSUserDefaults.standardUserDefaults stringForKey:A2SelectedRenderScalePrefKey];
    double renderScale = [A2RenderScaleCatalog normalizedScaleForStoredString:selScale];
    BOOL scaleFromUser = (selScale.length > 0 &&
                          [A2RenderScaleCatalog isSupportedScale:selScale.doubleValue]);
    NSString *scaleSourceWord = [A2RuntimeStrings stringForKey:(scaleFromUser
                                                                 ? @"runtime.source.user"
                                                                 : @"runtime.source.default")];
    [A2Log log:@"[A2-RENDER] chosen=%.2f(源: %@; source=%@)",
     renderScale, scaleSourceWord, scaleFromUser ? @"user" : @"default"];

    NSString *userHome = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                             NSUserDomainMask, YES) firstObject];
    NSString *tmpDir = NSTemporaryDirectory();
    NSString *planPath = [gameDir stringByAppendingPathComponent:@"air2-launch-plan.json"];

    // ★2026-10-31 真机「黑屏 + 无声」根因之一★
    //   日志：`[A2-GLFW] 焦点变化 window=1 focused=0`；options.txt 里 `pauseOnLostFocus:true`。
    //   MC 在窗口失焦时会暂停整个游戏循环 ⇒ 既不出帧（黑屏），也不出声（sound engine 已 started 但 paused）。
    //   我们的 GLFW 宿主窗口本来就没有系统焦点概念（UIWindow 背后是游戏视图），
    //   所以这里在启动前把 MC 自己的选项改成不因失焦暂停。只动这一个键，其余原样保留。
    {
        NSString *optPath = [gameDir stringByAppendingPathComponent:@"options.txt"];
        NSMutableString *txt = nil;
        if ([[NSFileManager defaultManager] fileExistsAtPath:optPath]) {
            txt = [NSMutableString stringWithContentsOfFile:optPath
                                                   encoding:NSUTF8StringEncoding
                                                      error:NULL];
        }
        if (txt == nil) txt = [NSMutableString string];
        NSString *key = @"pauseOnLostFocus:";
        BOOL touched = NO;
        if ([txt rangeOfString:key].location != NSNotFound) {
            NSRegularExpression *re =
                [NSRegularExpression regularExpressionWithPattern:@"(?m)^pauseOnLostFocus:.*$"
                                                          options:0 error:nil];
            NSRange all = NSMakeRange(0, txt.length);
            if ([re numberOfMatchesInString:txt options:0 range:all] > 0) {
                [re replaceMatchesInString:txt options:0 range:all
                                withTemplate:@"pauseOnLostFocus:false"];
                touched = YES;
            }
        } else {
            if (txt.length > 0 && ![txt hasSuffix:@"\n"]) [txt appendString:@"\n"];
            [txt appendString:@"pauseOnLostFocus:false\n"];
            touched = YES;
        }
        if (touched) {
            NSError *wErr = nil;
            if ([txt writeToFile:optPath atomically:YES encoding:NSUTF8StringEncoding error:&wErr]) {
                [A2Log criterion:@"[A2-OPTIONS] pauseOnLostFocus 已置 false（避免失焦暂停 ⇒ 黑屏/无声）path=%@", optPath];
            } else {
                [A2Log log:@"[A2-OPTIONS] 写 options.txt 失败（不阻断启动）：%@", wErr.localizedDescription];
            }
        }
        A2ApplyFramerateUnlockAtPath(optPath);   // ★帧率解锁★（与上面同一个文件）
    }

    if (![NSFileManager.defaultManager fileExistsAtPath:entryJar]) {
        finish(NO, 0, [NSString stringWithFormat:@"包内缺启动核心 %@", A2LaunchJavaEntryJarName]);
        return;
    }
    if (![A2JavaRuntimeCatalog isUsableJavaHome:javaHome]) {
        // ★两种形态分开报，不混为一谈★：
        //   ① 一整份 java_runtimes 都没随包 ⇒ 构建问题（提示跑 stage_runtime.sh）；
        //   ② 只是**用户选的那一档**没内置 ⇒ 选项问题（如实报并让用户改选）。
        BOOL anyBundled = NO;
        for (NSString *d in [A2JavaRuntimeCatalog allDirectoryNames]) {
            if ([A2JavaRuntimeCatalog isUsableJavaHome:
                 [runtimesDir stringByAppendingPathComponent:d]]) {
                anyBundled = YES;
                break;
            }
        }
        if (!anyBundled) {
            finish(NO, 0, @"包内没有 JVM 运行时（java_runtimes/）—— 请先跑 scripts/stage_runtime.sh 再出包");
            return;
        }
        [A2Log log:@"[A2-JRE] ★阻断启动★：所选档未内置/不完整（%s）—— 期望 %s/lib/server/libjvm.dylib",
         jreDir.UTF8String, javaHome.UTF8String];
        finish(NO, 0, [NSString stringWithFormat:
                       [A2RuntimeStrings stringForKey:@"runtime.blocked.jre"], jreDir]);
        return;
    }
    if (lwjglDir.length == 0) {
        finish(NO, 0, @"包内没有 libs/lwjgl-<ver>/");
        return;
    }

    // ========================================================================
    // ★[A2-INSTANCE] 实例落位判据行（启动侧）★
    // ------------------------------------------------------------------------
    // 判据 = 安装收尾判的同一对文件，且**同一处计算**：A2GamePath 的
    //        versionJSONPath: / versionJarPath: ⇒ 写（安装落点）读（启动）
    //        两处逐字一致，不在这里另拼一份路径。
    // · pathMatch=1 ⇒ 真正交给启动计划的那条 jar（上面的 versionJar，
    //   由 version.versionPath 拼出）与落盘那条是同一字符串。
    // · ★判据为假 ⇒ 如实阻断★（不给计划、不建 VM），并说清缺的是哪一份。
    // ========================================================================
    NSString *instanceJSON = [canonicalPath versionJSONPath:version.name];
    NSString *instanceJar = [canonicalPath versionJarPath:version.name];
    BOOL instanceJSONExists = [NSFileManager.defaultManager fileExistsAtPath:instanceJSON];
    BOOL instanceJarExists = [NSFileManager.defaultManager fileExistsAtPath:instanceJar];
    BOOL instanceOK = instanceJSONExists && instanceJarExists;

    // ★可 grep 的判据行（默认可见）★
    [A2Log log:@"[A2-INSTANCE] id=%@ jar=%@ json=%@ exists=%d stage=launch pathMatch=%d assets=%@ libraries=%@",
     version.name, instanceJar, instanceJSON, instanceOK ? 1 : 0,
     [versionJar isEqualToString:instanceJar] ? 1 : 0, assetsDir, librariesDir];

    if (!instanceOK) {
        NSMutableArray<NSString *> *missing = [NSMutableArray array];
        if (!instanceJSONExists) [missing addObject:[version.name stringByAppendingPathExtension:@"json"]];
        if (!instanceJarExists) [missing addObject:[version.name stringByAppendingPathExtension:@"jar"]];
        [A2Log log:@"[A2-INSTANCE] ★阻断启动★：versions/%@ 缺 %@",
         version.name, [missing componentsJoinedByString:@"、"]];
        finish(NO, 0, [NSString stringWithFormat:
                       @"实例不完整：versions/%@ 缺 %@（请重新安装该版本）",
                       version.name, [missing componentsJoinedByString:@"、"]]);
        return;
    }

    // 账号取值（Core/Account）⇒ 纯值字典，交给 Core/Version
    A2Account *account = A2AccountManager.shared.currentAccount;
    NSMutableDictionary<NSString *, NSString *> *accountDict = [NSMutableDictionary dictionary];
    accountDict[@"username"] = account.username ?: @"Player";
    accountDict[@"accessToken"] = account.accessToken ?: @"0";
    accountDict[@"uuid"] = account.profileID ?: @"";
    switch (account.type) {
        case A2AccountTypeMicrosoft: accountDict[@"userType"] = @"msa"; break;
        case A2AccountTypeThirdParty: accountDict[@"userType"] = @"mojang"; break;
        default: accountDict[@"userType"] = @"legacy"; break;
    }

    // ★启动时的运行时事实（屏幕像素尺寸 / 系统最大帧率）★
    //   ★为什么在产出计划之前★：它要进计划（plan.runtimeFacts）⇒ 由计划落成 VM 级 -D。
    //     顺序不能反 —— 复用线覆盖层 GLFW 的静态块在「装载 GLFW 类」时就读这两个属性，
    //     晚于 VM 启动的注入（如 A2Entry 落属性）赶不上。
    //   ★为什么取在 Bridge★：Core 明文不 import UIKit（docs/ARCHITECTURE.md §Core），
    //     Player 也不感知 UIKit（同层 A2JITLocalFactsSource 把 UIKit 探测留给更上层），
    //     而 Bridge 是启动链唯一与 Natives 相邻的跨层入口 ⇒ 由它采集、本层递进计划。
    //   ★不写猜的值★：取不到就是 0/nil ⇒ 计划那步一条 -D 都不下发，让 Java 侧如实报错。
    A2LaunchRuntimeFacts *runtimeFacts = [A2LaunchRunner currentRuntimeFacts];

    // 计划产出（Core/Version）
    NSError *planError = nil;
    A2LaunchPlan *plan = [A2LaunchPlan planForVersionDirectory:version.versionPath
                                                     versionID:version.name
                                                   accountDict:accountDict
                                                       gameDir:gameDir
                                                     assetsDir:assetsDir
                                                  librariesDir:librariesDir
                                                versionJarPath:versionJar
                                                  runtimeFacts:runtimeFacts
                                                         error:&planError];
    if (plan == nil) {
        finish(NO, 0, [NSString stringWithFormat:@"启动计划产出失败：%@",
                       planError.localizedDescription ?: @"(无详情)"]);
        return;
    }
    if (![plan writeToFile:planPath error:&planError]) {
        finish(NO, 0, [NSString stringWithFormat:@"启动计划写盘失败：%@",
                       planError.localizedDescription ?: @"(无详情)"]);
        return;
    }

    // ========================================================================
    // ★[MEM] 启动内存预算：设备可用内存 → 安全堆顶 → `-Xmx`★
    // ------------------------------------------------------------------------
    // ① 探测：Bridge 的 `currentMemoryProbe`（启动链唯一与系统接口相邻的层；
    //    与上面 runtimeFacts 同一落点）→ 进程可安全申请内存 + 物理内存。
    // ② 安全顶：`A2LaunchMemory.safeHeapCeilingMBForProbe:`（纯函数，见该头文件的取值口径）。
    // ③ 档位：设置里的「自动/手动」（A2Settings.memoryMode）。★手动值仍受安全顶钳制★ ——
    //    堆超顶的后果是被 iOS jetsam 直接杀（无 Java 异常、日志凭空断），不是慢。
    // ④ 参数集：Java 档位（jreMajor）决定 GC 那一组（Java 17+ 才启用 G1 调优）。
    // ★不写猜的值★：探不到就按 A2LaunchMemory 的 default 回退，并在判据行如实标 source。
    // ========================================================================
    A2MemoryProbe *memProbe = [A2LaunchRunner currentMemoryProbe];
    NSInteger ceilingMB = [A2LaunchMemory safeHeapCeilingMBForProbe:memProbe];
    // ★2026-11-08 对齐老 Air（tree510/LauncherPreferences.m:71-96）★
    //   老 Air 的自动内存口径：拿到 increased-memory-limit（或私有 memorystatus）⇒
    //   allocation = 物理内存 × 0.5；否则 × 0.25。available-预留 那条只在"抬不了
    //   jetsam 顶"的情况下当安全网用。我们之前只用了 available-1200，entitlement 白给。
    {
        // ★2026-11-08 真机修正★ 用 csops blob 读「本进程真实持有的 entitlement」。
        //   SecTaskCreateFromSelf 那条路在未显式链接 Security 时静默失败 —— 用户 profile 里
        //   明明有 com.apple.developer.kernel.increased-memory-limit=1，日志却是 NO。
        // ★2026-11-13 对齐老 Air（tree510/LauncherPreferences.m:70-90）★
        //   它认两条抬升路径：越狱的 private.memorystatus + profile 签名的 increased-memory-limit。
        BOOL incMem = a2_process_has_entitlement("com.apple.developer.kernel.increased-memory-limit");
        BOOL extVA  = a2_process_has_entitlement("com.apple.developer.kernel.extended-virtual-addressing");
        BOOL dynCS  = a2_process_has_entitlement("dynamic-codesigning");
        BOOL gTask  = a2_process_has_entitlement("get-task-allow");
        [A2Log criterion:@"[MEM] entitlements: increased=%d extendedVA=%d get-task-allow=%d dynamic=%d",
         (int)incMem, (int)extVA, (int)gTask, (int)dynCS];
        BOOL entitled = a2_process_has_entitlement("com.apple.private.memorystatus") || incMem;
        // ★2026-11-13 真机兜底★ csops blob 里读不到（SideStore 重签常见），
        //   但内嵌描述文件里确实带着该能力时，按「已授权」处理 —— 否则大内存手机永远只有 2161MB。
        if (!entitled) {
            NSString *provPath = [NSBundle.mainBundle.bundlePath
                                  stringByAppendingPathComponent:@"embedded.mobileprovision"];
            NSData *prov = [NSData dataWithContentsOfFile:provPath];
            NSData *needle = [@"com.apple.developer.kernel.increased-memory-limit"
                              dataUsingEncoding:NSUTF8StringEncoding];
            if (prov.length > 0 && needle.length > 0 &&
                [prov rangeOfData:needle options:0 range:NSMakeRange(0, prov.length)].location != NSNotFound) {
                entitled = YES;
                [A2Log criterion:@"[MEM] csops 无该 entitlement，但内嵌 profile 含 increased-memory-limit ⇒ 按已授权处理"];
            }
        }
        if (entitled && memProbe.physicalMB > 0) {
            // 老 Air 口径：物理 × 0.50（未授权时它会用 0.25；我们未授权分支仍走 available-预留）
            NSInteger byRatio = (NSInteger)(memProbe.physicalMB * 0.50);
            NSInteger availCeil = ceilingMB;
            // ★安全钳制★ 老 Air 的做法是"只在超过安全堆顶时向下钳"：
            //   这里保留 available-预留 作为上限，绝不因为 ratio 大就把 jetsam 顶架空。
            // ★2026-11-13 真机教训★ Xmx 绝不可超过「当前可用内存」：
            //   把 5861MB 硬塞进去会直接 Native malloc 失败（hs_err: failed to allocate 2MB），
            //   随后 Metal submit 5s 超时。entitlement 抬高的是 jetsam 上限，不是可用内存。
            NSInteger safeCap = (memProbe.physicalMB > 0) ? (NSInteger)(memProbe.physicalMB * 0.60) : byRatio;
            NSInteger availCap = (availCeil > 0) ? availCeil : byRatio;   // available - 预留
            ceilingMB = MIN(byRatio, MIN(safeCap, availCap));
            [A2Log criterion:@"[MEM] increased-memory-limit=YES ⇒ 自动内存取物理×0.50 = %ldMB（available 口径 %ldMB；物理 %ldMB）",
             (long)byRatio, (long)availCeil, (long)memProbe.physicalMB];
        } else {
            [A2Log criterion:@"[MEM] increased-memory-limit=NO ⇒ 维持 available-预留 = %ldMB", (long)ceilingMB];
        }
        // ★A/B 覆盖★ 对齐老 Air 的 AMETHYST_MEM_MB：偏好键 A2MemMB / 环境 A2MEM_MB 直接指定 -Xmx
        NSInteger forced = [[NSUserDefaults.standardUserDefaults objectForKey:@"A2MemMB"] integerValue];
        const char *envMem = getenv("A2MEM_MB");
        if (envMem != NULL && envMem[0] != 0) forced = atoi(envMem);
        if (forced > 0) {
            [A2Log criterion:@"[MEM] 手动覆盖：ceiling %ldMB → %ldMB", (long)ceilingMB, (long)forced];
            ceilingMB = forced;
        }
    }
    NSInteger jreMajor = [A2JavaRuntimeCatalog majorVersionForDirectoryName:jreDir];
    A2LaunchMemoryMode memMode = A2Settings.shared.memoryMode;
    NSInteger xmxMB = [A2LaunchMemory xmxMBWithCeilingMB:ceilingMB
                                                    mode:memMode
                                             requestedMB:A2Settings.shared.ramAllocationMB];

    // ★[MEM] 判据行（默认可见）★：真机一眼判「堆上限从哪来、走了哪个档、GC 是谁」。
    [A2Log criterion:@"[MEM] ceiling=%ldMB -> -Xmx%ldMB (source=%@) mode=%@ jre=%ld gc=%@",
     (long)ceilingMB, (long)xmxMB, memProbe.source,
     (memMode == A2LaunchMemoryModeManual ? @"manual" : @"auto"),
     (long)jreMajor, [A2LaunchMemory gcNameForJavaMajorVersion:jreMajor]];

    // ========================================================================
    // ★[A2-LEGACY] 远古版本（1.0–1.6.4 / Alpha / Beta）兼容轨★
    // ------------------------------------------------------------------------
    // 三个闸门，任一不过就**如实阻断**（不静默换 JRE、不静默换渲染器）：
    //   ① JRE 档位：1.12.2 及更早只认 Java 8（版本 JSON 声明的库与字节码都按 8 编译）；
    //   ② LWJGL2 API 兼容层：1.12.2 及更早的客户端 import org.lwjgl.opengl.Display /
    //      org.lwjgl.input.* / org.lwjgl.util.glu.*，这些类只有 lwjgl-lwjglx.jar 提供
    //      （LWJGL3 的 jar 里根本没有）；缺了就必然走到 NoClassDefFoundError，
    //      与其让用户看一句裸异常，不如在这里说清缺什么；
    //   ③ 渲染器语义：1.0–1.6 是 GL 1.x 固定管线，只有 gl4es 家族能接。
    // 通过后：堆上限钳到画像给的帽值，并追加远古 VM 参数（见下方 jvmOptions）。
    // ★判定只在 A2LegacyProfile 一处★，本段只消费结果。
    // ========================================================================
    A2LegacyProfile *legacyProfile = [A2LegacyProfile profileForVersionDirectory:version.versionPath
                                                                       versionID:version.name];
    if (legacyProfile != nil && legacyProfile.isClassicGeneration) {
        [A2Log criterion:@"%@", [legacyProfile diagnosticLine]];
    }
    if (legacyProfile != nil && ![legacyProfile acceptsJavaMajorVersion:jreMajor]) {
        [A2Log criterion:@"[A2-LEGACY] ★阻断启动★：JRE=%ld 超出该版本上限 %ld（jre=%@）",
         (long)jreMajor, (long)legacyProfile.maxJavaMajor, jreDir];
        finish(NO, 0, [NSString stringWithFormat:
                       @"该版本只能用 Java %ld 启动（当前选的是 Java %ld）。"
                       @"请在「设置 → 运行环境 → Java 运行时」改选 java-8-openjdk 后重试。",
                       (long)legacyProfile.maxJavaMajor, (long)jreMajor]);
        return;
    }
    if (legacyProfile != nil && legacyProfile.requiresLWJGL2Compat) {
        NSString *compatJar = [lwjglDir stringByAppendingPathComponent:@"lwjgl-lwjglx.jar"];
        if (![NSFileManager.defaultManager fileExistsAtPath:compatJar]) {
            [A2Log criterion:@"[A2-LEGACY] ★阻断启动★：缺 LWJGL2 API 兼容层 %@", compatJar];
            finish(NO, 0, [NSString stringWithFormat:
                           @"这个版本需要 LWJGL 2 的 API（org.lwjgl.opengl.Display 等），"
                           @"但包内缺少兼容层：libs/%@/lwjgl-lwjglx.jar。"
                           @"请先把它随包内置（构建脚本见 docs/LEGACY.md）后再启动。",
                           lwjglDir.lastPathComponent]);
            return;
        }
    }
    // ========================================================================
    // ★[A2-COMPAT] 渲染器 × 版本 × JRE 三元闸门（先判后拦）★
    // ------------------------------------------------------------------------
    // 为什么要有这一段：`isBundled` 只答「文件在不在」，答不了「这个后端能不能
    // 在这个版本 + 这个 JRE 上跑」。三条静态失败组合就是从这个缺口漏下去的：
    //   ① MoltenVK 当 GL 后端（Vulkan ICD，无 EGL/gl*）⇒ 100% 闪退；
    //   ④ metallum × JRE<25（类集主版本 69）⇒ 建 VM 失败 / 黑屏；
    //   ⑥ gl4es 家族 × 1.13+（GL 上限 2.1 < 要求的 3.2 core）⇒ Unsupported GL version。
    // 判据全部来自 A2RendererCatalog 的静态元数据（一处定义），本段只消费结果。
    // ★口径★：判据不满足 ⇒ `finish(NO,…)` 出可读失败页（不闪退、不静默换后端）。
    // ========================================================================
    {
        A2RendererGLClass glClass = [A2RendererCatalog glClassForIdentifier:renderer.identifier];
        // ★2026-12-12 lastlog-213/202/203/205★ 只有 1.17+ 才要求 GL 3.2 core；
        //   1.13–1.16 是 GL 2.1 兼容档（GL2 手交文档也写明仍有固定管线），
        //   gl4es/KW 家族（GL 2.1/3.1）在这里是合法后端，不能在 1.13 就拦掉。
        BOOL wantsModernGL = (a2McMajor >= 26) || (a2McMajor == 1 && a2McMinor >= 17);

        // ① 非 GL 后端：本链只会把它写成 `-Dorg.lwjgl.opengl.libname`，
        //    而它的真实身份是 Vulkan ICD（`-Dorg.lwjgl.vulkan.libname` 已由计划无条件下发）。
        if (glClass == A2RendererGLClassNotGL) {
            [A2Log criterion:@"[A2-COMPAT] ❌ %@ 不是 GL 后端（Vulkan ICD：无 EGL、无 gl* 导出）"
             @"⇒ 阻断。它的 Vulkan 身份由 -Dorg.lwjgl.vulkan.libname 承担，不能当 opengl.libname 用",
             renderer.identifier];
            finish(NO, 0, [NSString stringWithFormat:
                           @"%@ 是 Vulkan 驱动（MoltenVK），不是 OpenGL 后端。\n"
                           @"当前启动链只支持 GL / Metal 后端，把它当作 OpenGL 库加载取不到 gl* 符号，"
                           @"必然闪退 —— 已拦下（没有建 VM）。\n\n"
                           @"请在「设置 → 运行环境 → 渲染器」改选 Metal (metallum) 或 MobileGlues 后重试。",
                           renderer.identifier]);
            return;
        }

        // ④ 渲染器 × JRE 下限（metallum：26.x 需 25、1.21.11 需 21）
        NSInteger needJRE = [A2RendererCatalog requiredJavaMajorForIdentifier:renderer.identifier
                                                                    versionID:version.name
                                                                      mcMajor:a2McMajor
                                                                      mcMinor:a2McMinor];
        if (needJRE > 0 && jreMajor > 0 && jreMajor < needJRE) {
            [A2Log criterion:@"[A2-COMPAT] ❌ %@ 需要 java-%ld（类集按 Java %ld 编译），当前 java-%ld"
             @"（%@）⇒ 阻断", renderer.identifier, (long)needJRE, (long)needJRE, (long)jreMajor, jreDir];
            finish(NO, 0, [NSString stringWithFormat:
                           @"%@ 的注入类集是用 Java %ld 编译的（class 主版本 %ld），"
                           @"当前选的是 Java %ld —— 在低版本 JRE 上它要么 premain 加载失败（建 VM 失败），"
                           @"要么一个类也 define 不上（黑屏）。\n\n"
                           @"两条出路：\n"
                           @"· 改选 Java 运行时 java-%ld-openjdk（设置 → 运行环境 → Java 运行时）；\n"
                           @"· 或改选 MobileGlues 渲染器（不挑 JRE）。",
                           renderer.identifier, (long)needJRE, (long)(needJRE + 44),
                           (long)jreMajor, (long)needJRE]);
            return;
        }

        // ⑥ 版本 × GL 能力下限（gl4es 家族：GL 1.x/2.x 固定管线 ⇒ 只接 1.12.2 及更早）
        // ★[A2-1165] 老 Air 的渲染器表把 NG-GL4ES 标成 minMC=1.16.5★：
        //   1.16.5 本身仍是固定管线 + 旧 GLSL 为主，NG-GL4ES（含 KW 变体）自带 FPE，
        //   是这条版本线上比 MobileGlues 更直接的兼容层。Air2 后来把 1.13+ 一律当
        //   "wantsModernGL" 拦掉，反而把老 Air 验证过的组合挡在门外。
        //   这里只对 1.16.5 放行 gl4es 家族，1.17+ 仍严格按现代 GL 闸门处理。
        const BOOL a2Nggl4esFor1165 =
            (a2McMajor == 1 && a2McMinor == 16) &&
            ([renderer.identifier isEqualToString:@"libnggl4es.dylib"] ||
             [renderer.identifier isEqualToString:A2RendererNGGL4ESKWDylibName]);
        if (glClass == A2RendererGLClassFixedOnly && wantsModernGL && !a2Nggl4esFor1165) {
            [A2Log criterion:@"[A2-COMPAT] ❌ %@ 的 GL 上限是 2.1（固定管线翻译层），"
             @"而 MC %@ 要求 GL 3.2+ core ⇒ 阻断（否则 GL.createCapabilities 抛 Unsupported GL version）",
             renderer.identifier, version.name];
            finish(NO, 0, [NSString stringWithFormat:
                           @"%@ 是 GL 1.x/2.x 的固定管线翻译层（对外最多报 GL 2.1），"
                           @"而 %@ 启动时要 GL 3.2+（core profile）—— 接不上，已拦下（没有建 VM）。\n\n"
                           @"请在「设置 → 运行环境 → 渲染器」改选 MobileGlues（GL 4.5）后重试。",
                           renderer.identifier, version.name]);
            return;
        }

        [A2Log criterion:@"[A2-COMPAT] ✅ %@ × %@ × java-%ld 通过闸门"
         @"（glClass=%ld needJRE=%ld wantsModernGL=%d）",
         renderer.identifier, version.name, (long)jreMajor, (long)glClass, (long)needJRE,
         wantsModernGL ? 1 : 0];

        // ⑦ metallum 类集覆盖（保持「只告警」口径：没有类集 ≠ 一定崩，但会无内容可注入）
        if ([renderer.identifier.lowercaseString containsString:@"metallum"]) {
            // ★手写 MSL 后处理（Bloom + ACES）★ 只在 metallum 真 Metal 路线生效。
            // 默认 1.0（本实验版直接开，便于真机看效果）；偏好键 A2PostFX 可覆盖，
            // 设成 "0" 即关闭。metallum 侧读环境变量 A2_POSTFX。
            NSString *pfx = [NSUserDefaults.standardUserDefaults stringForKey:@"A2PostFX"];
            if (pfx.length == 0) pfx = @"1.0";
            setenv("A2_POSTFX", pfx.UTF8String, 1);
            NSString *vig = [NSUserDefaults.standardUserDefaults stringForKey:@"A2PostFXVignette"];
            if (vig.length > 0) setenv("A2_POSTFX_VIGNETTE", vig.UTF8String, 1);
            [A2Log criterion:@"[A2-POSTFX] A2_POSTFX=%s（metallum 后处理：Bloom+ACES）", pfx.UTF8String];

            BOOL agentSupports = (a2McMajor >= 26) ||
                                 (a2McMajor == 1 && a2McMinor == 21 && [version.name hasPrefix:@"1.21.11"]);
            if (!agentSupports) {
                [A2Log criterion:@"[A2-COMPAT] ⚠️ metallum 官方类集只覆盖 1.21.11 / 26.x，"
                 @"本版本 %@ 属未验证组合（无类集可注入 ⇒ 有声音没画面的形态；仍会尝试注入）", version.name];
            }
        }
    }

    if (legacyProfile != nil && legacyProfile.isClassicGeneration &&
        ![A2LegacyProfile rendererSupportsFixedPipeline:renderer.identifier]) {
        [A2Log criterion:@"[A2-LEGACY] ★阻断启动★：渲染器 %@ 不支持 GL 1.x 固定管线", renderer.identifier];
        finish(NO, 0, [NSString stringWithFormat:
                       @"这个版本（%@）用的是 OpenGL 1.x 固定管线，"
                       @"当前渲染器 %@ 接不了。请在「设置 → 运行环境 → 渲染器」改选 gl4es 后重试。",
                       version.name, renderer.identifier]);
        return;
    }
    if (legacyProfile != nil && legacyProfile.heapCapMB > 0 && xmxMB > legacyProfile.heapCapMB) {
        [A2Log criterion:@"[A2-LEGACY] 堆上限钳制：%ldMB -> %ldMB（远古版本无需大堆）",
         (long)xmxMB, (long)legacyProfile.heapCapMB];
        xmxMB = legacyProfile.heapCapMB;
    }

    NSMutableArray<NSString *> *jvmOptions = [[plan jvmOptionsWithMemoryMB:xmxMB
                                                           javaMajorVersion:jreMajor] mutableCopy];

    // ★2026-12-12 用户指定★ 1.12 及以下 + Java 8 固定 64m/16m，不再按
    //   entitlement/available 自动降级。64m 已由自建 libjvm 的 mprotect 修复兜底，
    //   真机 lastlog-177（increased=1、available=8142MB、Requesting 64MB、无
    //   Chunk::new）验证可进。失败面由实例自定义 JVM 参数覆盖（本块之后追加）。
    if (jreMajor == 8 && a2McMajor == 1 && a2McMinor <= 12) {
        BOOL a2IncMem = a2_process_has_entitlement("com.apple.developer.kernel.increased-memory-limit");
        [jvmOptions addObject:@"-XX:ReservedCodeCacheSize=64m"];
        [jvmOptions addObject:@"-XX:InitialCodeCacheSize=16m"];
        [A2Log criterion:@"[A2-JIT] 1.%ld 及以下 + Java 8：CodeCache 固定 64m/16m（increased=%d available=%ldMB）",
         (long)a2McMinor, (int)a2IncMem, (long)memProbe.availableMB];
    }
    // ★[A2-CACIO] 1.0–1.6.4 的 AWT/Applet 启动链★
    //   1.5.2 的 Minecraft.main 会 new java.awt.Frame + MinecraftApplet；iOS 的
    //   默认 headless AWT 必抛 HeadlessException。参考老 Air / PocketJ：
    //   Java 8 + Caciocavallo CTC 提供虚拟 AWT 屏幕，Frame/Canvas 可构造，
    //   游戏随后仍由 LWJGLX 的 Display 渲染。
    if (legacyProfile != nil && legacyProfile.isClassicGeneration && jreMajor == 8) {
        // Cacio CTCScreen.<clinit> does System.getenv("LD_LIBRARY_PATH").split(":");
        // iOS leaves it null => NullPointerException before the virtual screen exists.
        setenv("LD_LIBRARY_PATH", "", 1);
        NSString *cacioDir = [[[NSBundle mainBundle] bundlePath]
                              stringByAppendingPathComponent:@"libs_caciocavallo"];
        NSArray<NSString *> *files =
            [[NSFileManager defaultManager] contentsOfDirectoryAtPath:cacioDir error:nil];
        NSMutableArray<NSString *> *jars = [NSMutableArray array];
        for (NSString *f in files) {
            if ([f hasSuffix:@".jar"]) {
                [jars addObject:[cacioDir stringByAppendingPathComponent:f]];
            }
        }
        if (jars.count > 0) {
            // ★PocketJ 同口径★：Cacio 的虚拟屏幕是 AWT 坐标（点），不是 drawable 像素。
            //   用像素值会让 Frame/Canvas 的布局坐标系与触摸/AWT 事件口径不一致。
            CGSize a2ScreenPts = UIScreen.mainScreen.bounds.size;
            NSString *screen = (a2ScreenPts.width > 0 && a2ScreenPts.height > 0)
                ? [NSString stringWithFormat:@"%ldx%ld",
                   (long) lround(a2ScreenPts.width), (long) lround(a2ScreenPts.height)]
                : (plan.runtimeFacts.glfwWindowSizeValue ?: @"854x480");
            [jvmOptions addObjectsFromArray:@[
                @"-Djava.awt.headless=false",
                @"-Dcacio.font.fontmanager=sun.awt.X11FontManager",
                @"-Dcacio.font.fontscaler=sun.font.FreetypeFontScaler",
                [NSString stringWithFormat:@"-Dcacio.managed.screensize=%@", screen],
                @"-Dswing.defaultlaf=javax.swing.plaf.metal.MetalLookAndFeel",
                @"-Dawt.toolkit=net.java.openjdk.cacio.ctc.CTCToolkit",
                @"-Djava.awt.graphicsenv=net.java.openjdk.cacio.ctc.CTCGraphicsEnvironment",
            ]];
            [jvmOptions addObject:[NSString stringWithFormat:@"-Xbootclasspath/p:%@",
                                    [jars componentsJoinedByString:@":"]]];
            [A2Log criterion:@"[A2-CACIO] Java8 classic：headless=false，cacio jars=%lu，screensize=%@",
             (unsigned long)jars.count, screen];
        } else {
            [A2Log criterion:@"[A2-CACIO] 未找到 %@/*.jar ⇒ 1.5.2 仍会 HeadlessException", cacioDir];
        }
    }
    // ★Classic 输入 / 视口兜底（只对 1.0–1.6.4，1.7.10+ 一字不改）★
    //   · A2_TAP_HOLD_MS：轻点按下后延迟释放。1.5.2 的 GuiScreen 在同一帧里
    //     连收 press+release 时二级菜单不动作；给 120ms 让 MC 先跑一次 handleMouseInput。
    //   · A2_GL_VP_BIND：只把 GL11C.glViewport/glScissor 接到点→像素修正
    //     （1.0–1.3/1.6.4 的 874x402 viewport 只画左下 1/3 的根因）。
    if (legacyProfile != nil && legacyProfile.isClassicGeneration) {
        setenv("A2_TAP_HOLD_MS", "120", 1);
        // ★1.6.4 修 DisplayMode 的物理尺寸（Java Display.getDisplayMode 已改）★
        //   不再走 viewport 拉伸：拉伸会导致画面比例异常、鼠标仍按 854x480 命中。
        //   现在 d/e 直接是 2622x1206，viewport/GUI/鼠标共用同一坐标系。
        if (a2McMajor == 1 && a2McMinor == 6) {
            // ★2026-12-12 lastlog-230★ 164 Display 补丁只改了 Display.getWidth/Height，
            //   但 1.6.4 的实际 glViewport 仍是 854x480（A2-GL-FBO 日志），
            //   于是画面只占 drawable 左下 1/3。重新启用桥里已有的点→像素
            //   viewport/scissor 修正（a2_gl_vp_fix 的 1.6.4 整屏拉伸分支）。
            unsetenv("A2_GL_VP_BIND");
            unsetenv("A2_GL_VP_STRETCH");
            // ★Display 补丁独立 jar★：只给 1.6.x，避免改到 1.12.2/1.20.1 的全局 patch jar。
            NSString *display164 = [[[NSBundle mainBundle] bundlePath]
                                    stringByAppendingPathComponent:@"Java/air2-164-display.jar"];
            if ([[NSFileManager defaultManager] fileExistsAtPath:display164]) {
                setenv("A2_DISPLAY164_JAR", display164.UTF8String, 1);
                [A2Log criterion:@"[A2-LEGACY] 1.6.4 DisplayMode 物理尺寸修复：独立 jar=%@", display164];
            } else {
                unsetenv("A2_DISPLAY164_JAR");
                [A2Log criterion:@"[A2-LEGACY] 1.6.4 Display 补丁 jar 缺失：%@", display164];
            }
        } else {
            unsetenv("A2_GL_VP_BIND");
            unsetenv("A2_GL_VP_STRETCH");
            unsetenv("A2_DISPLAY164_JAR");
        }
        [A2Log criterion:@"[A2-LEGACY] classic 输入兜底：A2_TAP_HOLD_MS=120"];
    } else {
        unsetenv("A2_TAP_HOLD_MS");
        unsetenv("A2_GL_VP_BIND");
        unsetenv("A2_GL_VP_STRETCH");
    }
    // ★2026-12-05 lastlog-69/70★ 1.12 及以下把 JVM 工作目录钉在实例目录：
    //   - `logs/latest.log` 的 FileNotFoundException 根因是 user.dir=/（相对路径无法落盘）；
    //   - 资源加载期 `File.getCanonicalPath → canonicalize0` 卡 10~20s，同样与相对路径
    //     被解析到根目录有关。只改 1.12 及以下，不触碰 26.x / 现代版本基线。
    if (a2GL2Eligible && gameDir.length > 0) {
        [jvmOptions addObject:[NSString stringWithFormat:@"-Duser.dir=%@", gameDir]];
        [A2Log criterion:@"[A2-LEGACY] JVM user.dir=%@（1.12 及以下；修 logs/latest.log 与 canonicalize 慢）",
         gameDir];
    }
    // 远古轨道额外参数（Xms / CodeCache 预算）：紧跟在计划的 VM 选项之后，
    // 不覆盖、不重排 —— 计划那组仍是唯一产处。
    // ★[A2-GL2] Java agent 侧开关★：native 的 A2_GL2_SHIM 只让 JNI 入口生效；
    //   A2IosCompatAgent 的 GL11/GL11C 改写还认 -Da2.gl2.shim=1 ⇒ 两条都下发。
    if (a2WantGL2) {
        [jvmOptions addObject:@"-Da2.gl2.shim=1"];
    }
    // ★[A2-FBO] 1.16.5 + MobileGlues：专用 FBO 上屏（不走固定管线）★
    //   Java agent 只替换 Framebuffer.blitToScreen；native 用 GLSL/VBO 采样主 FBO 颜色纹理。
    if (a2McMajor == 1 && a2McMinor == 16 &&
        [renderer.identifier containsString:@"mobileglues"]) {
        [jvmOptions addObject:@"-Da2.fbo.blit=1"];
        [A2Log criterion:@"[A2-FBO] 1.16.5 + MobileGlues ⇒ 专用 FBO 上屏已下发（-Da2.fbo.blit=1）"];
    }
    if (legacyProfile != nil) {
        [jvmOptions addObjectsFromArray:[legacyProfile jvmCompatOptions]];
    }

    // ★实例级自定义 JVM 参数★（`A2VersionIsolation.jvmArgs`：UI 有写、持久化有存，
    //   但此前**启动链从来没读过** —— 死字段）。这里补「读」的一侧：
    //   按空白切分后原样追加到 VM 选项末尾（位置在计划选项之后、主类之前）。
    //   用途之一就是 P0 spike：`-javaagent:<libs>/spike1201_agent.jar=dir=<dir>`，
    //   不必为每个实验再改一次启动器。
    {
        NSString *extra = version.isolation.jvmArgs;
        if (extra.length > 0) {
            NSMutableArray<NSString *> *tokens = [NSMutableArray array];
            for (NSString *t in [extra componentsSeparatedByCharactersInSet:
                                 [NSCharacterSet whitespaceAndNewlineCharacterSet]]) {
                if (t.length > 0) {
                    [tokens addObject:t];
                }
            }
            if (tokens.count > 0) {
                [jvmOptions addObjectsFromArray:tokens];
                [A2Log criterion:@"[A2-AGENT] 实例 JVM 参数：%lu 个 token（首项 %@）",
                 (unsigned long)tokens.count, tokens.firstObject];
            }
        }
    }

    // ★2026-10-18 真机证据★ 两个决定性事实：
    //   ① 崩溃栈是 `Minecraft.<init> → new GlDevice() → GL.createCapabilities()` ⇒ MC 走的是
    //      ★原版 GL 设备★，说明 metallum 的 GpuBackend 根本没生效 —— 它没被注入。
    //   ② 老 Air 的同一件事由 `b12/JavaLauncher.m:2319` 做完：
    //        -javaagent:<libs>/metallum_agent.jar=     （+ patchjna_agent.jar）
    //      metallum 是 `GpuBackend` 替换型后端（MetalBackend.createDevice → MetalDevice），
    //      ★不走 GL、也不建 EGL 面★；只有 agent 注入成功，MC 才不会实例化 GlDevice。
    //   ⇒ 选 Metal 时按老线原样注入；其它渲染器照旧走 LWJGL 的 GL 库名。
    {
        NSString *rendererID = renderer.identifier ?: @"";
        BOOL wantsMetalAgent = [rendererID.lowercaseString containsString:@"metallum"];

        // ★2026-10-31 真机 crash report 证据（1.20.1 + MG，包 7f91f1d）★
        //   崩在「Initializing game」：
        //     NoClassDefFoundError: com.sun.jna.Native  ← oshi.hardware.platform.mac.MacCentralProcessor
        //     UnsatisfiedLinkError: JNA 解出的 dylib “incompatible platform (have 'macOS', need 'iOS')”
        //   ⇒ MC 用 oshi 探硬件 → oshi 走 JNA → JNA 从 jar 解出 macOS 二进制 → iOS dlopen 失败。
        //   ⇒ **patchjna_agent.jar 必须对所有渲染器无条件注入**，不能只给 Metal 那条路。
        {
            NSString *libs = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"libs"];
            [jvmOptions addObject:[NSString stringWithFormat:@"-javaagent:%@/patchjna_agent.jar=", libs]];
            [A2Log criterion:@"[A2-AGENT] 注入 patchjna_agent.jar（所有渲染器；修 oshi/JNA 在 iOS 上 dlopen macOS 库）"];

            // ★2026-10-31 老 Air 正解（JavaLauncher.m:2027-2090 [JNA-INBUNDLE]）★
            //   真机 lastlog-110 证明 patchjna agent 不足以阻止 JNA 从 jar 解出 macOS 镜像：
            //     NoClassDefFoundError: com.sun.jna.Native
            //     UnsatisfiedLinkError: jnaNNN.tmp ... incompatible platform (have 'macOS', need 'iOS')
            //   老 Air 的做法是：包内自带 iOS 的 libjnidispatch.jnilib（我们包里已有），
            //   并把 JNA 的三条回退全部关掉，强制它只从包内加载。
            NSString *jnaJarVersion = nil;
            BOOL jnaNeedsLegacyPatch = NO;
            NSString *jnaFW = A2SelectJnaNativeDirectory(gameDir, gameHome, &jnaJarVersion, &jnaNeedsLegacyPatch);
            NSString *jnaLib = [jnaFW stringByAppendingPathComponent:@"libjnidispatch.jnilib"];
            BOOL jnaInBundle = [[NSFileManager defaultManager] fileExistsAtPath:jnaLib];
            [jvmOptions addObject:[NSString stringWithFormat:@"-Djna.boot.library.path=%@", jnaFW]];
            if (jnaNeedsLegacyPatch) {
                // 5.14+ 的 jar 期望 native API 7.x，但包内只有 6.1.6 ⇒ 让 patchjna_agent
                // 把期望串改成 6.1.6（仅此回退路径启用；正常的 7.0.4 目录不 patch）。
                [jvmOptions addObject:@"-Da2.jna.expected=6.1.6"];
            }
            [A2Log criterion:@"[JNA-SELECT] jnaJar=%@ nativeDir=%@ legacy616=%@",
             jnaJarVersion ?: @"(none)", jnaFW, jnaNeedsLegacyPatch ? @"1" : @"0"];

            // ★2026-11-01 LWJGL 3.3.x 原生库★ 选了 lwjgl-331 时，必须把 org.lwjgl.librarypath
            //   指到包内 Frameworks/lwjgl-331：我们的 Frameworks 根目录放的是 3.4.x 的
            //   liblwjgl*.dylib（缺 nsetupEnvData），1.19.2 用 3.3.1 的 Java jar 时会
            //   UnsatisfiedLinkError: ThreadLocalUtil.nsetupEnvData。
            if ([lwjglDir.lastPathComponent isEqualToString:@"lwjgl-331"]) {
                NSString *fw331 = [[NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks"]
                                   stringByAppendingPathComponent:@"lwjgl-331"];
                if (fw331.length) {
                    [jvmOptions addObject:[NSString stringWithFormat:@"-Dorg.lwjgl.librarypath=%@", fw331]];
                    [A2Log criterion:@"[A2-LWJGL] 原生库目录=%s（3.3.x 专用）", fw331.UTF8String];
                }
            }
            [jvmOptions addObject:@"-Djna.nosys=true"];      // 不查系统库路径
            [jvmOptions addObject:@"-Djna.noclasspath=true"];// 真正阻止从 jar 解包
            [jvmOptions addObject:@"-Djna.nounpack=true"];   // 文档同义词
            [jvmOptions addObject:@"-Djna.debug_load.jna=true"];
            [A2Log criterion:@"[JNA-INBUNDLE] libjnidispatch bundle=%@ path=%@（nosys/noclasspath/nounpack 全开）",
             jnaInBundle ? @"present" : @"MISSING", jnaLib];

            // ★2026-10-31 真机 crash report：MC 1.20.1 在「Initializing game」阶段走 macOS AppKit：
            //   ca.weblite.objc.RuntimeUtils.<clinit> → System.load(tmp/libjcocoa*.dylib) → dlopen 失败
            //   ← Client.sendProxy ← ehg.a(44) ← ehn.a(154) ← enn.<init> ← Main.main
            // iOS 没有 AppKit、也没有 iOS 版 libjcocoa ⇒ 这段对我们必然是死代码。
            // patchios_agent 只把 ehg.a(J)V 改成 { return; }，ehg 的另一个 a(InputStream) 不动。
            NSString *iosAgent = [libs stringByAppendingPathComponent:@"patchios_agent.jar"];
            if ([[NSFileManager defaultManager] fileExistsAtPath:iosAgent]) {
                [jvmOptions addObject:[NSString stringWithFormat:@"-javaagent:%@", iosAgent]];
                [A2Log criterion:@"[A2-IOS-AGENT] 注入 patchios_agent.jar（置空 ehg.a(J)V：跳过 macOS AppKit 菜单）"];
            } else {
                [A2Log criterion:@"[A2-IOS-AGENT] 缺 patchios_agent.jar ⇒ 不注入（1.20.1 会在 Initializing game 崩）"];
            }
        }

        // ★[A2-SHADER-BRIDGE] 着色器数据桥的落点★
        //   Java agent（patchios_agent.jar 的规则 L）每帧把 view/proj/camera/sun/ticks 写进这个
        //   mmap 文件；native（libmetallum 的 a2_shader_inputs_get）读同一路径。
        //   这里显式下发一次绝对路径，和 Swift 侧默认值（NSSearchPath…DocumentDirectory/
        //   a2_shader_inputs.bin）一致，免得沙盒里 Java 的 user.home 指错地方。
        {
            NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                                  NSUserDomainMask, YES) firstObject];
            NSString *shaderInputs = [docs stringByAppendingPathComponent:@"a2_shader_inputs.bin"];
            if (shaderInputs.length > 0) {
                [jvmOptions addObject:[NSString stringWithFormat:@"-Da2.shader.inputs=%@", shaderInputs]];
                [A2Log criterion:@"[A2-SHADER-BRIDGE] 帧导出共享区 = %@", shaderInputs];
            }

            // ★[A2-ANALOG] 无极摇杆共享区★
            //   native 触摸层写 left/forward，Java agent 的 KeyboardInput 钩子读同一份；
            //   这里先建好文件并下发绝对路径，避免 Java 侧 user.home 在沙盒里指错。
            a2_analog_input_prepare();
            NSString *analogInputs = [docs stringByAppendingPathComponent:@"a2_analog_input.bin"];
            if (analogInputs.length > 0) {
                [jvmOptions addObject:[NSString stringWithFormat:@"-Da2.analog.input=%@", analogInputs]];
                [A2Log criterion:@"[A2-ANALOG] 摇杆共享区 = %@", analogInputs];
            }
        }

        if (wantsMetalAgent) {
            NSString *libs = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"libs"];
            // ★实例名 vs MC 版本★ metallum agent 按 MC 版本号挑类集（classes261/262/263…），
            //   而实例名是 "26.2-fabric" / "26.2-forge" 这种带加载器后缀的串，
            //   直接传进去匹配不上 ⇒ 一个类都不注入 ⇒ 后面一串
            //   ClassNotFoundException: com.metallum.client.metal.render.MetalSurface。
            //   所以传参前把加载器后缀剥掉（真机 lastlog-36 证据）。
            NSString *agentVersion = version.name ?: @"";
            NSString *lower = agentVersion.lowercaseString;
            for (NSString *suffix in @[@"-fabric", @"-quilt", @"-neoforge", @"-forge"]) {
                if ([lower hasSuffix:suffix]) {
                    agentVersion = [agentVersion substringToIndex:agentVersion.length - suffix.length];
                    break;
                }
            }
            [jvmOptions addObject:[NSString stringWithFormat:@"-javaagent:%@/metallum_agent.jar=", libs]];
            [jvmOptions addObject:[NSString stringWithFormat:@"-Dmetallum.mc.version=%@", agentVersion]];

            // ★光影包★ 开关开时才下发；关时一个参数都不传（零影响）。
            //   agent 侧路由：-DA2ShaderpackEnabled=1 ⇒ 26.2 用 classes262iris 类集。
            //   渲染层：-Dmetallum.iris.pack=<zip> 才是真正装包入口（只认这一个键）。
            NSUserDefaults *jitDefaults = NSUserDefaults.standardUserDefaults;
            if ([jitDefaults boolForKey:A2ShaderpackEnabledPrefKey]) {
                [jvmOptions addObject:@"-DA2ShaderpackEnabled=1"];
                NSString *storedPath = [jitDefaults stringForKey:A2ShaderpackPathPrefKey];
                // ★搜索链（与隔离矩阵联动，SPEC §4）★
                //   ① versions/<版本id>/shaderpacks   （shaderpacks 这一类被隔离时）
                //   ② <游戏文件夹>/shaderpacks        （未隔离 ⇒ 顶层共享）
                //   ③ Documents/minecraft/shaderpacks （全局回落）
                //   ④ Documents/shaderpacks           （旧口径，兼容保留）
                // 链由 A2GamePath 给出 —— 这里不再自己拼目录名（与设置页选包同一份口径）。
                NSMutableArray<NSString *> *candidates =
                    [[canonicalPath shaderpackSearchDirectoriesForVersion:version.name
                                                                    plan:version.isolationPlan] mutableCopy];
                // 老机制：实例独立目录（instances/<实例>/shaderpacks）插在最前，行为不变。
                NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
                NSString *mcDir = [docs stringByAppendingPathComponent:@"minecraft"];
                NSString *legacyInstance = [mcDir stringByAppendingPathComponent:
                                   [NSString stringWithFormat:@"instances/%@/shaderpacks", version.name]];
                if (![candidates containsObject:legacyInstance]) {
                    [candidates insertObject:legacyInstance atIndex:0];
                }
                // ★第一顺位 = 真实 gameDir（fab20 真机证据）★
                //   游戏真实目录就取自启动链自己的 gameDir（= version.gameDirectory ?: gameHome，
                //   与 --gameDir / -Duser.dir 同一处取值）—— 不硬编码任何目录名。
                if (gameDir.length > 0) {
                    NSString *realGameDirPacks = [gameDir stringByAppendingPathComponent:@"shaderpacks"];
                    if (![candidates containsObject:realGameDirPacks]) {
                        [candidates insertObject:realGameDirPacks atIndex:0];
                    }
                }

                // 重装后 App 容器 UUID 会变，首选路径可能失效。先按文件名找回，
                // 避免「设置页显示 Complementary、实际却回退加载第一个 zip（Bliss）」。
                NSString *packPath = A2ResolveStaleShaderpackPath(storedPath, candidates);
                if (packPath.length > 0 && ![packPath isEqualToString:storedPath]) {
                    [jitDefaults setObject:packPath forKey:A2ShaderpackPathPrefKey];
                    [jitDefaults synchronize];
                    [A2Log log:@"[A2-SHADERPACK] 首选路径已失效，按文件名恢复：%@ -> %@",
                            storedPath ?: @"(空)", packPath];
                }
                if (packPath.length == 0) {
                    for (NSUInteger ci = 0; ci < candidates.count; ci++) {
                        NSString *dir = candidates[ci];
                        NSArray<NSString *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:NULL];
                        files = [files sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
                        for (NSString *f in files) {
                            if ([f.pathExtension.lowercaseString isEqualToString:@"zip"]) {
                                packPath = [dir stringByAppendingPathComponent:f];
                                break;
                            }
                        }
                        if (packPath.length > 0) {
                            // 命中哪一层要写进日志（「找不到包」时能一眼看出是不是目录层级不对）。
                            [A2Log log:@"[A2-SHADERPACK] 命中层级=%lu/%lu dir=%@（plan=%@，gameDir=%@）",
                                    (unsigned long)(ci + 1), (unsigned long)candidates.count, dir,
                                    [version.isolationPlan summaryText], gameDir ?: @"(空)"];
                            break;
                        }
                    }
                    if (packPath.length > 0) {
                        [A2Log log:@"[A2-SHADERPACK] 首选包缺失（%@），回退第一个 zip=%@",
                                storedPath.length > 0 ? storedPath : @"(未选择)", packPath];
                    }
                }
                if (packPath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:packPath]) {
                    [jvmOptions addObject:[NSString stringWithFormat:@"-Dmetallum.iris.pack=%@", packPath]];
                    [A2Log log:@"[A2-SHADERPACK] pack=%@ exists=1", packPath];
                } else {
                    [A2Log log:@"[A2-SHADERPACK] 未找到 shaderpack zip，跳过（链：真实 gameDir → 版本隔离 → 游戏文件夹 → 全局 → 旧口径）"];
                }
            }
            // ★2026-10-18 真机证据★ 光注入 jar 不够：metallum agent 只认环境变量
            //   AMETHYST_METAL=1 来打开渲染 patch（MetallumAgent.IS_METAL_RENDERER）。
            //   不设 ⇒ 日志 "non-Metal renderer: … render patches disabled" ⇒ MC 回落
            //   GlBackend/GlDevice ⇒ 又变成 "no OpenGL context current" 崩溃。
            //   出处：老线 JavaLauncher.m:1623-1629（同一行注释写的就是这条）。
            setenv("AMETHYST_METAL", "1", 1);
            [A2Log criterion:@"[A2-AGENT] Metal 后端注入：-javaagent metallum_agent.jar（mcVersion=%@，AMETHYST_METAL=1）",
             version.name];
        } else {
            unsetenv("AMETHYST_METAL");   // 非 Metal ⇒ 确保 agent 不会误开渲染 patch
            // LWJGL 的 GL 库名跟渲染器走（lib 前缀与 .dylib 后缀都要去掉）：
            //   libgl4es_114.dylib → gl4es_114；libnggl4es.dylib → nggl4es …
            // ★宿主 EGL 后端（libeagl.dylib）★：EGL 那一半在我们自己的二进制里（假 EGL → EAGL），
            //   所以这里下发的是 **GL 层**的名字（MobileGlues = GL 3.2+ 翻译到宿主 GLES 3.0）；
            //   不把 `eagl` 写成 libname（包内没有、也不该有 libeagl.dylib 这个库）。
            // ★EAGL 已移除★：那条「宿主 EGL 后端 ⇒ GL 层固定用 mobileglues」的分支不再存在。
            NSString *bare = rendererID;
            if ([bare hasPrefix:@"lib"]) bare = [bare substringFromIndex:3];
            if ([bare hasSuffix:@".dylib"]) bare = [bare substringToIndex:bare.length - 6];
            // ★[A2-SFPEW] MG+SFPEW 互补★：Java/LWJGL 的 GL 前端必须是 SFPEW，
            //   它把固定管线翻译成 GLES 后再交给 MG；MG 仍是 EGL 生命周期 + GL→GLES 后端。
            //   只改 libname，不改 rendererID/渲染器环境（MG 的 MOBILEGL_* 仍按下面的 bare 下发）。
            NSString *glFrontBare = bare;
            if (sfpewCompat) {
                glFrontBare = @"SimpleFPEWrapper";
                [A2Log criterion:@"[A2-SFPEW] 兼容层叠加：LWJGL GL 前端=%s，后端仍=%s（MG 负责 GL→GLES）",
                 glFrontBare.UTF8String, rendererID.UTF8String];
            }
            if (glFrontBare.length > 0) {
                // ★2026-11-08 真机证据（lastlog-279）★ 传裸名 "mobileglues" 时 LWJGL 的 dlopen 失败，
                //   回退到 flat namespace ⇒ glTexImage2D 归【系统 OpenGLES】⇒ MC 的绘制全打进一个
                //   不会上屏的实现（fb=0/中心像素恒黑），MG 根本收不到调用。
                //   ⇒ 能定位到包内实体文件时改传【绝对路径】，dlopen 直接命中 MG。
                // ★必须用原始 rendererID 拼路径★（bare 已把 "lib" 前缀剥掉，
                //   用它拼出来是 mobileglues.dylib ⇒ 文件不存在 ⇒ 又回退裸名 ⇒ gl* 落系统 GLES）。
                NSString *libFile = [NSString stringWithFormat:@"%@/Frameworks/%@",
                                     NSBundle.mainBundle.bundlePath,
                                     sfpewCompat ? @"libSimpleFPEWrapper.dylib" : rendererID];
                // ★2026-11-08 版本 diff 结论★
                //   1.20.1（在本启动器上跑通、出画面）下发的就是裸名：
                //     -Dorg.lwjgl.opengl.libname=mobileglues
                //   1.16.5（黑屏）下发的是绝对路径 —— 这个差异只存在于 1.16.5 这条线，
                //   极可能就是"GL 调用没落到 MG"的原因。
                //   ⇒ 默认回到裸名（与跑通的 1.20.1 完全一致）；
                //     要在两者之间对照：偏好键 A2GLUseAbsoluteLibPath=YES 恢复绝对路径。
                BOOL a2useAbs = [NSUserDefaults.standardUserDefaults boolForKey:@"A2GLUseAbsoluteLibPath"];
                NSString *libName = glFrontBare;
                if (a2useAbs && [[NSFileManager defaultManager] fileExistsAtPath:libFile]) {
                    libName = libFile;
                    [A2Log criterion:@"[A2-AGENT] GL 后端用绝对路径（A2GLUseAbsoluteLibPath=YES）：%@", libFile];
                }
                [jvmOptions addObject:[NSString stringWithFormat:@"-Dorg.lwjgl.opengl.libname=%@", libName]];
                // ★同时设 opengles.libname★（真机 hs_err 证据：MC 1.7.10 的 GL11.glLoadIdentity
                //   经 lwjglx 落到 LWJGL 的 **GLES** 绑定，而 GLES 绑定读的是 opengles.libname，
                //   默认值就是 libGLESv2 → 打到 ANGLE 的 GLES1 状态机 ⇒ SIGBUS）。
                [jvmOptions addObject:[NSString stringWithFormat:@"-Dorg.lwjgl.opengles.libname=%@", libName]];
                [A2Log criterion:@"[A2-AGENT] GL 后端：opengl.libname=%@ opengles.libname=%@（bare=%@ front=%@）",
                 libName, libName, bare, glFrontBare];

                // ★2026-10-31 对齐老 Air（tree510 egl_bridge.m:317-324）★
                //   MobileGlues 是「GL on host GLES」那一类 ⇒ 后端类型必须是 DirectGLES；
                //   不设时 MG 会走默认后端（DirectVulkan）并因缺 Vulkan 上下文而崩在 glGetError。
                //   同时把 MG 自己的日志指到可导出路径，出问题能直接看它内部初始化到哪一步。
                if ([bare rangeOfString:@"mobileglues"].location != NSNotFound) {
                    // ★2026-11-08 真机证据★ DirectGLES（MG→宿主 GLES/ANGLE）：
                    //   1142 帧 fb=0、中心像素恒 0 ⇒ 画了但不上屏。
                    //   Flux 的 MG 走的是 Vulkan（MG→MoltenVK 直出）⇒ 改成可切换，
                    //   默认 Vulkan，可用偏好键 A2MGBackend=DirectGLES 回退做对照。
                    NSString *mgBackend = [NSUserDefaults.standardUserDefaults stringForKey:@"A2MGBackend"];
                    // ★2026-11-08 改为默认 Vulkan★
                    //   依据：Flux 在 iOS 上让 MC(JE) 出画面走的就是
                    //   MG → Vulkan → MoltenVK → CAMetalLayer；我们这条 DirectGLES
                    //   在真机上连续多版 fb=0/中心像素恒 0（从未出过画面）。
                    //   想回退对照：偏好键 A2MGBackend=DirectGLES。
                    // ★2026-11-28 对齐老 Air/Amethyst★
                    //   老 Air/Amethyst 的 MobileGlues 路径不设 MOBILEGL_BACKEND_TYPE，
                    //   让 MG 走自己的默认；Air2 之前缺省写死 DirectGLES，和已验证的老线相反。
                    //   现在：用户显式选才下发；未选则 unset，跟随 MG 默认。
                    if (mgBackend.length == 0) {
                        unsetenv("MOBILEGL_BACKEND_TYPE");
                        [A2Log criterion:@"[A2-AGENT] MG 后端：未指定 ⇒ 跟随 MG 默认（老 Air/Amethyst 同口径）"];
                    } else {
                        setenv("MOBILEGL_BACKEND_TYPE", mgBackend.UTF8String, 1);
                        [A2Log criterion:@"[A2-AGENT] MG 后端：用户选择=%@", mgBackend];
                        if ([mgBackend.lowercaseString isEqualToString:@"vulkan"]) {
                            // MG 的 Vulkan 后端要 MoltenVK 在进程里（Flux egl_bridge.m 同样预载）
                            void *mvk = dlopen("@rpath/libMoltenVK.dylib", RTLD_GLOBAL);
                            [A2Log criterion:@"[A2-AGENT] MG Vulkan：MoltenVK 预载=%s",
                             mvk ? "ok" : dlerror()];
                        }
                    }
                    // ★2026-11-01★ ANGLE(iOS/Metal) 只呈现到视图的 backing layer。
                    //   MG 路径下把游戏视图的 +layerClass 切成 CAMetalLayer（见 a2_glfw_input.m），
                    //   否则我们只能外挂子层 ⇒ swap 返回 EGL_SUCCESS 却上不了屏。
                    // ★2026-11-08 版本 diff 结论★
                    //   10-31 那版（1.20.1 能出画面）二进制里【没有】A2_GL_METAL_HOST；
                    //   我们从 11 月起强制把它设成 1 ⇒ 游戏视图 +layerClass 被换成 CAMetalLayer。
                    //   真机现象：layer 在窗口树里、可见、opacity=1，但每帧中心像素恒 0。
                    //   ⇒ 默认恢复 10-31 行为（不设这个变量）；要对照时置 A2GLMetalHost=YES。
                    // ★2026-11-13 真机定案★ 1.16.5 日志（lastlog-304）：
                    //   ANGLE 建面成功但 renderable class=CALayer ⇒ 画了上不了屏（有声音没画面）。
                    //   ANGLE(iOS) 只呈现到视图的 **backing layer**，必须是 CAMetalLayer
                    //   （与 d43e935 让 1.20.1 出画面那条完全同因）。
                    //   ⇒ 默认必须开；要对照时才置 A2GLMetalHost=NO。
                    id a2mhVal = [NSUserDefaults.standardUserDefaults objectForKey:@"A2GLMetalHost"];
                    BOOL a2metalHost = (a2mhVal == nil) ? YES
                                        : [NSUserDefaults.standardUserDefaults boolForKey:@"A2GLMetalHost"];
                    if (a2metalHost) {
                        setenv("A2_GL_METAL_HOST", "1", 1);
                    } else {
                        unsetenv("A2_GL_METAL_HOST");
                    }
                    NSString *mgDir = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
                    NSString *mgLog = [NSString stringWithFormat:@"%@/mobilegl.log", mgDir ?: NSTemporaryDirectory()];
                    setenv("MOBILEGL_LOG_FILE_PATH", mgLog.UTF8String, 1);

                    // ★2026-10-31 真机 lastlog-106 证据★
                    //   MG 崩溃 `glGetError+0x14 pc=0x0`，根因是它自己的宿主函数表为空：
                    //   `EGL entry point eglGetDisplay is not available in the backend library`。
                    //   MG 二进制里带 `MG_DIRECTORY_PATH` / `MG_DIR_PATH` 两个目录变量 —— 指向
                    //   App 的 Frameworks（内含 libEGL.framework / libGLESv2.framework），
                    //   让 MG 自己按名字加载 ANGLE 当宿主，不再依赖 flat namespace（dyld 共享缓存抢不过）。
                    NSString *fwDir = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks"];
                    if (fwDir.length) {
                        setenv("MG_DIRECTORY_PATH", fwDir.UTF8String, 1);
                        // ★MG_DIR_PATH 由 main.m 指向 Documents/MG（那里才有 config.json）★
                    }
                    const char *mgBackendNow = getenv("MOBILEGL_BACKEND_TYPE");
                    [A2Log criterion:@"[A2-AGENT] MG 后端：MOBILEGL_BACKEND_TYPE=%s log=%@ dir=%@",
                     mgBackendNow ? mgBackendNow : "(unset，跟随 MG 默认)",
                     mgLog, fwDir ?: @"(nil)"];
                } else {
                    unsetenv("MOBILEGL_BACKEND_TYPE");
                    unsetenv("MOBILEGL_LOG_FILE_PATH");
                    unsetenv("MG_DIRECTORY_PATH");
                    unsetenv("MG_DIR_PATH");
                    unsetenv("A2_GL_METAL_HOST");
                }
            }
        }
    }

    // ========================================================================
    // ★[A2-PLUGIN-JS] P3c-2：插件启动参数注入（默认 ON，可在设置里关闭）★
    // ------------------------------------------------------------------------
    // 时机：jvmOptions / plan.arguments 都已组好、交给 Bridge 之前取一次快照。
    // 关闭（默认）⇒ 不读快照、不改任何数组，argv 与改造前逐字一致。
    // 打开 ⇒ 只接受「注册表仍存在 + 已启用 + 该类别仍有授权」的插件；properties →
    // `-Dkey=value`，jvmArgs → 主类之前，gameArgs → host 程序参数之后（写回 plan）。
    // 单条非法只丢该条；合并后总量超限由合并器整批拒绝，均不阻断启动。
    // ========================================================================
    A2PluginMergedLaunch *pluginLaunch = nil;
    NSArray<NSString *> *pluginClassPathEntries = @[];
    BOOL pluginLaunchEnabled = A2PluginLaunchArgsFeatureEnabled();
    if (pluginLaunchEnabled) {
        A2PluginRegistry *pluginRegistry =
            [[A2PluginRegistry alloc] initWithPluginsDirectory:A2PluginRegistry.defaultPluginsDirectory];
        A2PluginInstaller *pluginInstaller =
            [[A2PluginInstaller alloc] initWithRegistry:pluginRegistry];
        NSError *pluginRegistryError = nil;
        if ([pluginRegistry loadWithError:&pluginRegistryError]) {
            pluginLaunch = [[A2PluginLaunchStateStore sharedStore]
                mergedLaunchWithRegistry:pluginRegistry
                               installer:pluginInstaller
                                 gameDir:gameDir
                       hostPropertyNames:[A2PluginLaunchMerge hostPropertyNamesFromJVMArguments:jvmOptions]
                        hostJVMArguments:jvmOptions
                       hostGameArguments:plan.arguments
                     hostClassPathEntries:@[]];
        } else {
            [A2Log log:@"[A2-PLUGIN-JS] 启动参数跳过：插件注册表读不出来（%@）",
             pluginRegistryError.localizedDescription ?: @"未知原因"];
        }

        if (pluginLaunch != nil) {
            jvmOptions = [[A2PluginLaunchMerge jvmArgumentsByInjecting:pluginLaunch
                                                              intoHost:jvmOptions
                                                               enabled:YES] mutableCopy];
            pluginClassPathEntries =
                [A2PluginLaunchMerge classPathEntriesByInjecting:pluginLaunch
                                                        intoHost:@[]
                                                         enabled:YES];
            if (pluginLaunch.gameArgumentStrings.count > 0) {
                A2LaunchPlan *withGameArgs =
                    [plan planByAppendingProgramArguments:pluginLaunch.gameArgumentStrings];
                NSError *planRewriteError = nil;
                if ([withGameArgs writeToFile:planPath error:&planRewriteError]) {
                    plan = withGameArgs;
                } else {
                    // 写盘失败不阻断启动：沿用已落盘的 host 参数（只是不追加 gameArgs）。
                    [A2Log log:@"[A2-PLUGIN-JS] 游戏参数写回启动计划失败（不阻断）：%@",
                     planRewriteError.localizedDescription ?: @"未知原因"];
                }
            }
            for (A2PluginLaunchArgument *item in pluginLaunch.propertyArguments) {
                [A2Log log:@"[A2-PLUGIN-JS] 注入来源 plugin=%@ kind=property key=%@",
                 item.pluginId, item.key];
            }
            for (A2PluginLaunchArgument *item in pluginLaunch.jvmArguments) {
                [A2Log log:@"[A2-PLUGIN-JS] 注入来源 plugin=%@ kind=jvm key=%@",
                 item.pluginId, item.key];
            }
            for (A2PluginLaunchArgument *item in pluginLaunch.advancedJVMArguments) {
                [A2Log log:@"[A2-PLUGIN-JS] 注入来源 plugin=%@ kind=jvm.advanced value=%@",
                 item.pluginId, item.value];
            }
            for (A2PluginLaunchArgument *item in pluginLaunch.agentArguments) {
                [A2Log log:@"[A2-PLUGIN-JS] 注入来源 plugin=%@ kind=agent path=%@",
                 item.pluginId, item.value];
            }
            for (A2PluginLaunchArgument *item in pluginLaunch.classPathEntries) {
                [A2Log log:@"[A2-PLUGIN-JS] 注入来源 plugin=%@ kind=classpath path=%@",
                 item.pluginId, item.value];
            }
            for (A2PluginLaunchArgument *item in pluginLaunch.gameArguments) {
                [A2Log log:@"[A2-PLUGIN-JS] 注入来源 plugin=%@ kind=game", item.pluginId];
            }
            for (A2PluginLaunchRejection *rejection in pluginLaunch.rejections) {
                [A2Log log:@"[A2-PLUGIN-JS] 拒绝来源 plugin=%@ kind=%@ code=%@ reason=%@",
                 rejection.pluginId, A2PluginLaunchKindName(rejection.kind),
                 rejection.code, rejection.reason];
            }
        }
    }
    [A2Log criterion:@"[A2-PLUGIN-JS] 启动参数注入：enabled=%d properties=%lu jvm=%lu game=%lu rejected=%lu",
     pluginLaunchEnabled ? 1 : 0,
     (unsigned long)pluginLaunch.propertyArguments.count,
     (unsigned long)pluginLaunch.jvmArguments.count,
     (unsigned long)pluginLaunch.gameArguments.count,
     (unsigned long)pluginLaunch.rejections.count];

    // 建 VM 会阻塞 ⇒ 放后台队列；结果回主线程。
    // ★启动遮罩★ 从这里开始用户看不到任何进展 ⇒ 立刻盖上，阶段播报会驱动它。
    [A2LaunchOverlay show];
    // ★26.3+（SDL 窗口栈）★ 我们自己那条「GLFW 建窗时顺带加控件」不会执行
    //   ⇒ 这里主动建一层控件覆盖层；事件由 a2_sdl_input 镜像进 SDL。
    //   26.2 及更早不受影响（它们走 GLFW 宿主视图那条老路）。
    if ((a2McMajor == 26 && a2McMinor >= 3) || a2McMajor > 26) {
        extern void a2_controls_overlay_start_for_sdl(void);
        a2_controls_overlay_start_for_sdl();
        [A2Log criterion:@"[A2-CONTROLS] 26.3+ 走 SDL 控件覆盖层（a2_controls_overlay）"];
    }

    // ========================================================================
    // ★启动前完整性核对★（口径对齐 PCL：对着版本清单逐项核，不是只看目录在不在）
    //   目的：缺库/坏 jar 时立刻给可读结论，而不是白花 20 秒建 VM 再崩。
    //   开关：设置→「跳过完整性检查」(A2GlobalSkipIntegrityCheck) 或版本级覆盖。
    // ========================================================================
    {
        BOOL globalSkip = A2Settings.shared.skipIntegrityCheck;
        BOOL skip = [version.isolation shouldSkipIntegrityCheckWithGlobal:globalSkip] || globalSkip;
        if (skip) {
            [A2Log criterion:@"[A2-INTEGRITY] 已按设置跳过完整性检查"];
        } else {
            A2IntegrityReport *rep = [A2IntegrityChecker checkVersionAtPath:version.versionPath
                                                                  versionID:version.name
                                                                   gameHome:gameHome];
            [A2Log criterion:@"[A2-INTEGRITY] %@", rep.summary];
            if (rep.level == A2IntegrityLevelFatal) {
                [A2Log criterion:@"[A2-INTEGRITY] ★阻断启动★ %@", rep.fatalReason ?: @"完整性检查未通过"];
                finish(NO, 0, [NSString stringWithFormat:@"版本不完整：%@",
                               rep.fatalReason ?: @"请重新下载该版本"]);
                return;
            }
            if (rep.level == A2IntegrityLevelWarning) {
                [A2Log criterion:@"[A2-INTEGRITY] 告警（不拦路）：%@", rep.summary];
            }
        }
    }

    [A2Log log:@"[A2-LAUNCH] 进入后台链：plan=%@ renderer=%@ jre=%@",
                 planPath.lastPathComponent ?: @"(nil)", renderer.identifier, jreDir];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        // ====================================================================
        // ★[A2-LEGACY] 远古资源映射（virtual / map_to_resources）★
        // --------------------------------------------------------------------
        // 为什么放在这里（而不是安装阶段）：映射目标是 `<gameDir>/resources/`，
        // 而 instance 的 gameDir 只有到这里才最终确定（实例隔离 / 自愈都会改它）。
        // 幂等 + 硬链接 ⇒ 第二次启动几乎没有成本；放在建 VM 之前即可。
        // 失败不拦路：映射不全会表现为「无音效 / 英文界面」，不该让整个启动失败。
        // ====================================================================
        if (legacyProfile != nil && legacyProfile.isClassicGeneration) {
            NSError *mapError = nil;
            A2LegacyAssetsMapResult *mapResult =
                [A2LegacyAssetsMapper mapAssetsForVersionDirectory:version.versionPath
                                                         versionID:version.name
                                                        assetsRoot:assetsDir
                                                           gameDir:gameDir
                                                             error:&mapError];
            if (mapResult != nil) {
                [A2Log criterion:@"%@", [mapResult summaryLine]];
                if (mapResult.missingObjects > 0) {
                    [A2Log log:@"[A2-LEGACY] 有 %lu 个资源对象缺失（重装该版本可补齐）",
                     (unsigned long)mapResult.missingObjects];
                }
            } else {
                [A2Log log:@"[A2-LEGACY] 资源映射跳过：%@", mapError.localizedDescription ?: @"(无详情)"];
            }
        }

        // ★[JIT↔VM] 启动链：① 下发脚本 → ② 探测 JIT → ③ 建 VM★
        //   ★「走到哪一步 / 为什么停」只由 chain.stage + chain.failureReason 一处持有★；
        //   ★JIT 是否可用只由老 Air 那套判据给出（A2LegacyJITGate，经 A2JITEnabler）★ ——
        //   A2JITEnvironment 的自创口径（entitlement / CS_DEBUGGED / verifiedRegion 放行）
        //   已停用：两套判据同时参与会互相打架（真机症状：先死后放 / 放行后闪退）。
        //   ★禁止用局部 BOOL 记 JIT 状态★（历史缺陷：早期下发路径用局部变量记「已就绪」，
        //   与判据结果不一致 ⇒ 误判；本单改用单一真相源，见 tests/JIT §⑱ 的回归断言）。
        __block int vmRC = 0;
        // ② 的结论 / 取证（只作日志与失败页文案；判定本身在 A2LegacyJITGate 里）。
        __block A2JITReadinessVerdict lastVerdict = A2JITReadinessVerdictUnknown;
        __block NSString *lastEvidence = nil;

        A2LaunchChain *chain = [A2LaunchChain
            chainWithDeliverScript:^BOOL(NSError **deliverError) {
                // ① 实现 = Bridge 的 A2JITScriptDelivery（Natives 下发原语只在 Bridge 里调）；失败【不拦路】。
                BOOL ok = [A2JITScriptDelivery deliverSelfContainedScriptWithError:deliverError];
                [A2Log log:@"%@", [A2LaunchFailure jitvmLineWithStep:@"script"
                                                             verdict:A2JITReadinessVerdictUnknown
                                                           enableJIT:NO
                                                          reasonText:(ok ? @"JIT 脚本已下发"
                                                                        : @"JIT 脚本未下发（不拦路；② 会兜底）")
                                                            evidence:nil]];
                return ok;
            }
            verify:^BOOL(NSString **reason) {
                // ② ★唯一判据 = 老 Air（tree510）那套★：A2JITEnabler → A2LegacyJITGate 的
                //   `A2LegacyJITGateReadyNow`（= AMEJITWaitReadyVerified）。这里**不再**调
                //   A2JITEnvironment 的自创口径，避免两套判据打架。
                NSString *gateWhy = nil;
                BOOL ok = [A2JITEnabler isJITReadyNowWithReason:&gateWhy];
                lastVerdict = ok ? A2JITReadinessVerdictUsable : A2JITReadinessVerdictNotServiced;
                lastEvidence = gateWhy;
                // ★这一行就是「JIT 就绪结论」★：verdict / enable（是否放行建 VM）/ reason 齐备，
                //   供真机一眼判成败（未就绪=NotServiced；老 Air 判据只有这两档）。
                [A2Log log:@"%@", [A2LaunchFailure jitvmLineWithStep:@"verify"
                                                             verdict:lastVerdict
                                                           enableJIT:ok
                                                          reasonText:gateWhy
                                                            evidence:nil]];
                if (!ok && reason) *reason = gateWhy;
                return ok;
            }
            createJVM:^BOOL(NSError **vmError) {
                // ============================================================
                // ★★建 VM 之前的唯一闰门（老 Air `JavaLauncher.m` 原样移植）★★
                //   老 Air 在这一步做的是：发一发 `brk #0x69` 确认调试器在服务、拿到
                //   Universal 脚本的哨兵后下发 UniversalJIT26Extension.js（把
                //   legacyCommands[0x69] 换成真建区）+ 设 detachAfterFirstBr + 清
                //   EXC_MASK_BAD_ACCESS 异常端口。**这些动作缺一不可**：跳过它直接建 VM
                //   就是「没真的开 JIT 却建 VM」⇒ 首帧取指 SIGBUS（真机闪退的根因）。
                //   ★本块是全工程唯一建 VM 的地方★（launchWithPlanPath 的唯一调用点），
                //   所以闰门也只能挂在这里。
                // ============================================================
                NSString *gateWhy = nil;
                if (![A2JITEnabler openLegacyGateBeforeVMBuild:&gateWhy]) {
                    [A2Log criterion:@"[A2-JIT-GATE] 未就绪 ⇒ 中止启动（不建 VM）（老 Air 闰门拦下）"];
                    if (vmError) {
                        *vmError = [NSError errorWithDomain:A2LaunchChainJITGateErrorDomain
                                                       code:-1
                                                   userInfo:@{ NSLocalizedDescriptionKey:
                            [NSString stringWithFormat:
                                @"建 VM 前的 JIT 闰门未通过 —— ★没有创建 VM★（不会闪退）。\n%@\n"
                                @"请按本次安装源对应的方式为 Air2 开启 JIT 后重试（SideStore/StikDebug 需指派 UniversalJIT26 脚本；"
                                @"TrollStore 机见日志 [A2-JIT-SRC] 行）；"
                                @"判据明细见日志 [A2-JIT-GATE] / [JIT-FLOW] 行。",
                                gateWhy ?: @"原因未知"] }];
                    }
                    return NO;
                }
                // ★插件 P1 第⑤块★ 记一次「启动开始」：位置在 **JIT 闰门通过之后、建 VM 之前**。
                //   为什么是这个点而不是点按钮那一刻：闰门没过 ⇒ 返 NO 直接中止，那不是插件的锅，
                //   记在插件头上会让无辜插件被自动停用；而这个点往后进程任何时刻死都算「启动了没跨首帧」，
                //   marker 留在磁盘上，下一次启动据此给可疑插件累积失败次数（连续 3 次自动停用）。
                //   返回值只在单测里断言；写不进 marker 最坏只是少记一次，不影响启动。
                (void)[A2PluginBootGuard markLaunchStarted];

                // ③ Bridge 唯一调 a2_launch_jvm_with_argv 的地方（★只有闰门放行才会走到这里★）。
                [A2Log log:@"%@", [A2LaunchFailure jitvmLineWithStep:@"vm"
                                                             verdict:lastVerdict
                                                           enableJIT:YES
                                                          reasonText:gateWhy ?: @"JIT 已就绪 ⇒ 走带 JIT 的启动参数路径"
                                                            evidence:lastEvidence]];
                [A2Log log:@"[A2-LAUNCH] ③ 建 VM 开始（可能要 10~60 秒；若之后没有“建 VM 返回”行 ⇒ 卡在建 VM）"];
                // ★2026-11-08 删除「建 VM 前催建区」★
                //   证据：老 Air 全程只在建 VM 时由 libjvm 自己发一发 brk #0x69
                //   （lastlog-276: [JIT26] Requesting 64 MB → Got JIT mapping），
                //   我们这段 6 次×500ms 的主动催建既多发信号、又是启动前 30 秒空档的来源。
                //   拿不到区也不影响：libjvm 会在 JNI_CreateJavaVM 里自己取。
                [A2Log criterion:@"[A2-JIT-WAIT] 已取消建 VM 前的催建区（由 libjvm 在 CreateJavaVM 时自行请求）"];
                // ★区域验收快照（建 VM 前）★：拿到的是 64MB 还是一页/没有，一眼可见。
                //   拿不到不是错误（iOS 26+ 的区由 libjvm 建 VM 时自己发 brk #0x69 取）。
                [A2JITEnabler logRegionSnapshot:@"before-vm"];
                [A2JITEnabler logJITStateProbe:@"before-vm"];
                vmRC = [A2LaunchRunner launchWithPlanPath:planPath
                                             entryJarPath:entryJar
                                           patchJarPath:patchJar
                                               jvmOptions:jvmOptions
                                                 javaHome:javaHome
                                                  gameDir:gameDir
                                                 userHome:userHome
                                                   tmpDir:tmpDir
                                            librariesPath:librariesDir
                                                 lwjglDir:lwjglDir
                                           frameworksPath:frameworks
                                            rendererDylib:renderer.identifier
                                              renderScale:renderScale
                                             sfpewCompat:sfpewCompat
                                                useOwnGlfw:(a2McMajor == 1 && a2McMinor <= 12)
                                   extraClassPathEntries:pluginClassPathEntries];
                [A2Log log:@"[A2-LAUNCH] ③ 建 VM 返回 rc=%d", vmRC];
                // ★区域验收快照（建 VM 之后）★：此刻 libjvm 已经发过它自己那发 brk #0x69，
                //   这一行如实报本模块视角拿到的区（拿不到不追责：libjvm 的 rc 才是结论）。
                [A2JITEnabler logRegionSnapshot:@"after-vm"];
                [A2JITEnabler logJITStateProbe:@"after-vm"];
                if (vmRC == 0) {
                    return YES;
                }
                if (vmError) {
                    *vmError = [NSError errorWithDomain:@"A2LaunchChainCreateVM"
                                                   code:vmRC
                                               userInfo:@{ NSLocalizedDescriptionKey:
                        [A2LaunchFailure userMessageForVMFailureCode:vmRC] }];
                }
                return NO;
            }];

        NSError *chainError = nil;
        if ([chain runWithError:&chainError]) {
            finish(YES, 0, @"自研链：主类 main 正常返回");
            return;
        }

        // 如实分类（按【停在哪一步】），不把推测当结论。
        // ★建 VM 前的 JIT 自检拦下★：VM 一次都没创建 ⇒ 不是「建 VM 失败 rc=…」，
        //   按 JIT 阻断如实报（错误域由链原样带回，见 A2LaunchChainJITGateErrorDomain）。
        if ([chainError.domain isEqualToString:A2LaunchChainJITGateErrorDomain]) {
            [A2Log criterion:@"[A2-CHAIN] ③ 未进入：JIT 就绪校验在建 VM 前拦下 —— %@",
             chainError.localizedDescription ?: @"(无详情)"];
            finish(NO, 0, chainError.localizedDescription ?: @"JIT 未就绪：没有创建 VM");
            return;
        }
        A2LaunchFailureClass cls = [A2LaunchFailure classForChainStage:chain.stage];
        if (cls == A2LaunchFailureClassJITBlocked) {
            // ★JIT 不可用 ⇒ 如实阻断：打判据行 + 给「怎么开」（按 verdict 分流的四语文案）★
            A2JITReadinessVerdict verdict = lastVerdict;
            [A2Log log:@"%@", [A2LaunchFailure diagnosticForJITVerdict:verdict
                                                              evidence:lastEvidence]];
            finish(NO, 0, [A2LaunchFailure userMessageForJITVerdict:verdict]);
            return;
        }
        if (cls == A2LaunchFailureClassVMFailed) {
            [A2Log log:@"[A2-CHAIN] ③ 建 VM 失败 rc=%d", vmRC];
            finish(NO, vmRC, [A2LaunchFailure userMessageForVMFailureCode:vmRC]);
            return;
        }
        finish(NO, 0, chainError.localizedDescription ?: @"启动链未完成");
    });
}


#pragma mark - 启动失败界面

/// 启动失败时呈现一个可读的失败页（替代“直接闪退”）。
///   入口：A2LaunchSession.finish()（started == NO）。
+ (void)a2_presentLaunchFailureWithMessage:(NSString *)message returnCode:(NSInteger)rc {
    // ★宿主查找只有一处★：`A2LaunchAlertPresenter +topViewController`（同一段
    //   「key window → 沿 presentedViewController 下钻」不留第二份拷贝）。
    // ★本类不再承载任何确认门★：10 次免责确认已迁到「安装会改启动链的插件」
    //   （插件 tree 的 `A2PluginLaunchChainConfirm`）。
    UIViewController *top = [A2LaunchAlertPresenter topViewController];
    if (top == nil) return;

    NSString *title = [NSString stringWithFormat:@"启动失败（rc=%ld）", (long)rc];
    // ★正文不许为空串★：`?:` 只挡 nil，传进来空串时这里会变成一个「只有标题、正文空白」的半壳。
    NSString *detail = message.length ? message : @"启动链未完成（详见日志）";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                  message:detail
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"日志在哪" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        // ★不做死钩子★：这里直接给出日志文件的真实路径（A2Log 的唯一真相源），
        //   并把它复制到剪贴板，用户可直接去「文件」App 打开。
        NSString *path = [A2Log currentLogPath] ?: @"(未知)";
        UIPasteboard.generalPasteboard.string = path;
        UIAlertController *p2 = [UIAlertController alertControllerWithTitle:@"日志路径（已复制）"
                                                                    message:path
                                                             preferredStyle:UIAlertControllerStyleAlert];
        [p2 addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
        UIViewController *t2 = top;
        while (t2.presentedViewController) t2 = t2.presentedViewController;
        [t2 presentViewController:p2 animated:YES completion:nil];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [top presentViewController:alert animated:YES completion:nil];
}

@end
