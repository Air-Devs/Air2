//
//  A2RuntimeBundleCheck.m
//  Air2
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2RuntimeBundleCheck.h"

#import "A2Log.h"

@interface A2BundleItem ()
@property (nonatomic, copy, readwrite) NSString *category;
@property (nonatomic, copy, readwrite) NSString *label;
@property (nonatomic, copy, readwrite) NSString *relativePath;
@property (nonatomic, assign, readwrite, getter=isRequired) BOOL required;
@property (nonatomic, assign, readwrite, getter=isPresent) BOOL present;
@property (nonatomic, assign, readwrite) long long bytes;
/// 该项是目录（`java_runtimes/java-25` / `libs/lwjgl-343`）。只影响存在性判定与体积口径。
@property (nonatomic, assign) BOOL directory;
@end

@implementation A2BundleItem

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@ %@ %@ %@ %lldB>",
            self.category, self.label, self.relativePath,
            self.present ? @"有" : @"缺", self.bytes];
}

@end

@implementation A2RuntimeBundleCheck

#pragma mark - 清单

/// ★清单唯一来源★。设置页、判据行、报告文本都从这一份来 ——
/// 三处各写一份清单就是三份真相，改了包结构必然漏改其中一两处。
static NSArray<NSDictionary *> *A2BundleManifest(void) {
    // 字段：category / label / path / required / directory
    return @[
        // ---- Java 侧（启动链的 classpath 三件套）----
        @{ @"c": @"Java", @"l": @"启动核心 air2-launch.jar",
           @"p": @"Java/air2-launch.jar", @"r": @YES },
        @{ @"c": @"Java", @"l": @"LWJGL 补丁 air2-lwjgl-patch.jar",
           @"p": @"Java/air2-lwjgl-patch.jar", @"r": @YES },
        @{ @"c": @"Java", @"l": @"Pojav 核心 air2-pojav-core.jar",
           @"p": @"Java/air2-pojav-core.jar", @"r": @NO },

        // ---- JIT（少它首帧 SIGBUS，属"缺了必崩"）----
        @{ @"c": @"JIT", @"l": @"UniversalJIT26Extension.js",
           @"p": @"UniversalJIT26Extension.js", @"r": @YES },

        // ---- 渲染器：只有 metallum 是默认档；其余按需 ----
        @{ @"c": @"渲染器", @"l": @"metallum（Metal，现代默认）",
           @"p": @"Frameworks/libmetallum.dylib", @"r": @YES },
        @{ @"c": @"渲染器", @"l": @"SimpleFPEWrapper（1.13–1.16.5 唯一对口）",
           @"p": @"Frameworks/libSimpleFPEWrapper.dylib", @"r": @NO },
        @{ @"c": @"渲染器", @"l": @"MobileGlues",
           @"p": @"Frameworks/libmobileglues.dylib", @"r": @NO },
        @{ @"c": @"渲染器", @"l": @"gl4es 1.1.4（1.0–1.12 固定管线）",
           @"p": @"Frameworks/libgl4es_114.dylib", @"r": @NO },
        @{ @"c": @"渲染器", @"l": @"nggl4es（kw 变体）",
           @"p": @"Frameworks/libnggl4es_kw.dylib", @"r": @NO },
        @{ @"c": @"渲染器", @"l": @"nggl4es",
           @"p": @"Frameworks/libnggl4es.dylib", @"r": @NO },
        @{ @"c": @"渲染器", @"l": @"MoltenVK（Vulkan ICD，不作 GL 后端）",
           @"p": @"Frameworks/libMoltenVK.dylib", @"r": @NO },
        @{ @"c": @"渲染器", @"l": @"tinygl4angle（仅 ES 语义）",
           @"p": @"Frameworks/libtinygl4angle.dylib", @"r": @NO },

        // ---- 渲染器的 .framework 依赖（GL4ES → ANGLE 那条线）----
        @{ @"c": @"渲染器", @"l": @"ANGLE EGL.framework（目录）",
           @"p": @"Frameworks/libEGL.framework", @"r": @NO, @"d": @YES },
        @{ @"c": @"渲染器", @"l": @"ANGLE GLESv2.framework（目录）",
           @"p": @"Frameworks/libGLESv2.framework", @"r": @NO, @"d": @YES },

        // ---- JVM 运行时：java-25 是默认档，其余按版本需要 ----
        @{ @"c": @"运行时", @"l": @"java-25（26.x / 1.21.11 默认）",
           @"p": @"java_runtimes/java-25-openjdk", @"r": @YES, @"d": @YES },
        @{ @"c": @"运行时", @"l": @"java-8（1.12.2 及更早）",
           @"p": @"java_runtimes/java-8-openjdk", @"r": @NO, @"d": @YES },
        @{ @"c": @"运行时", @"l": @"java-17（1.17–1.20）",
           @"p": @"java_runtimes/java-17-openjdk", @"r": @NO, @"d": @YES },
        @{ @"c": @"运行时", @"l": @"java-21（1.20.5+）",
           @"p": @"java_runtimes/java-21-openjdk", @"r": @NO, @"d": @YES },
    ];
}

#pragma mark - 查询

+ (NSArray<A2BundleItem *> *)checkAll {
    NSString *bundle = NSBundle.mainBundle.bundlePath;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<A2BundleItem *> *items = [NSMutableArray array];

    for (NSDictionary *spec in A2BundleManifest()) {
        A2BundleItem *item = [[A2BundleItem alloc] init];
        item.category     = spec[@"c"];
        item.label        = spec[@"l"];
        item.relativePath = spec[@"p"];
        item.required     = [spec[@"r"] boolValue];
        item.directory    = [spec[@"d"] boolValue];

        NSString *full = [bundle stringByAppendingPathComponent:item.relativePath];
        BOOL isDir = NO;
        BOOL exists = [fm fileExistsAtPath:full isDirectory:&isDir];

        // ★形态必须与清单一致★：清单说是目录、实际是文件（或反过来）⇒ 按「缺」处理。
        //   形态不对的项与被删掉一样不可用，且它会让后面两条分支走错
        //   （比如 `.framework` 被换成同名空文件，`dlopen` 时才报 not a mach-o）。
        if (exists && item.directory != isDir) {
            exists = NO;
        }
        item.present = exists;
        item.bytes   = 0;
        if (exists && !isDir) {
            NSDictionary<NSFileAttributeKey, id> *attrs = [fm attributesOfItemAtPath:full error:NULL];
            // ★显式标类型★：`attrs[key]` 是 `id`，而 `longLongValue` 在 NSString/NSNumber
            //   上都有声明 —— 直接发消息会撞 "multiple methods named 'longLongValue'"。
            NSNumber *sizeValue = attrs[NSFileSize];
            if ([sizeValue isKindOfClass:NSNumber.class]) {
                item.bytes = sizeValue.longLongValue;
            }
            // 0 字节文件按「缺」处理：`cp` 中途失败、占位文件都是这个形态，
            // 而它们在 dlopen 时的报错（"not a mach-o file"）离"文件是空的"很远。
            if (item.bytes <= 0) item.present = NO;
        } else if (exists && isDir) {
            // ★目录必须非空★：`cp -R` 中途失败、或某些 IPA 传输工具只建目录不搬内容时，
            //   `fileExistsAtPath:` 依然返回 YES —— 而那种形态下 JRE 起来时会报
            //   「找不到 libjvm」，离"目录是空"这个事实很远。
            NSArray<NSString *> *children = [fm contentsOfDirectoryAtPath:full error:NULL];
            if (children.count == 0) item.present = NO;
        }
        [items addObject:item];
    }
    return items;
}

+ (BOOL)allRequiredPresent {
    NSArray<A2BundleItem *> *items = [self checkAll];
    if (items.count == 0) return NO;   // 清单都没了 ⇒ 不假绿
    for (A2BundleItem *item in items) {
        if (item.isRequired && !item.isPresent) return NO;
    }
    return YES;
}

#pragma mark - 输出

+ (NSString *)logSummary {
    NSArray<A2BundleItem *> *items = [self checkAll];

    NSUInteger reqTotal = 0, reqOK = 0, optTotal = 0, optOK = 0;
    NSMutableArray<NSString *> *missingRequired = [NSMutableArray array];
    NSMutableArray<NSString *> *missingOptional = [NSMutableArray array];

    for (A2BundleItem *item in items) {
        if (item.isRequired) {
            reqTotal++;
            if (item.isPresent) reqOK++; else [missingRequired addObject:item.relativePath];
        } else {
            optTotal++;
            if (item.isPresent) optOK++; else [missingOptional addObject:item.relativePath];
        }
    }

    // ★判据行只放「结论 + 缺失清单」★，不放逐项体积：一行要能 grep、要能贴进 issue。
    NSString *line = [NSString stringWithFormat:
        @"[BUNDLE] ok=%d required=%lu/%lu optional=%lu/%lu missing_required=[%@] missing_optional=[%@]",
        (missingRequired.count == 0) ? 1 : 0,
        (unsigned long)reqOK, (unsigned long)reqTotal,
        (unsigned long)optOK, (unsigned long)optTotal,
        [missingRequired componentsJoinedByString:@","],
        [missingOptional componentsJoinedByString:@","]];

    [A2Log criterion:@"%@", line];
    return line;
}

+ (NSString *)reportText {
    NSArray<A2BundleItem *> *items = [self checkAll];
    NSMutableString *out = [NSMutableString string];
    NSString *lastCategory = nil;

    [out appendFormat:@"包路径：%@\n", NSBundle.mainBundle.bundlePath];

    for (A2BundleItem *item in items) {
        if (![item.category isEqualToString:lastCategory ?: @""]) {
            [out appendFormat:@"\n【%@】\n", item.category];
            lastCategory = item.category;
        }
        NSString *mark = item.isPresent ? @"✓" : (item.isRequired ? @"✗" : @"–");
        NSString *size = @"";
        if (item.isPresent && item.bytes > 0) {
            size = [NSString stringWithFormat:@"  %.1f MB", item.bytes / 1024.0 / 1024.0];
        } else if (item.isPresent) {
            size = @"  （目录）";
        }
        [out appendFormat:@"  %@ %@%@%@\n", mark, item.label,
                          item.isPresent ? @"" : @"  ← 缺", size];
        [out appendFormat:@"      %@\n", item.relativePath];
    }

    [out appendFormat:@"\n结论：%@\n",
        [self allRequiredPresent]
            ? @"必需项齐全（缺的按需项只影响对应版本，不影响默认版本）"
            : @"★必需项有缺失 ⇒ 默认版本也起不来，先补包再谈后端★"];
    return out;
}

@end
