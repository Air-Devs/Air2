//
//  A2ShaderPackOptionsDocument.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  精简版 Iris option parser。
//
//  真源头（Iris 的 ShaderPackOptions / OptionAnnotatedSource）会把所有 include
//  展开后再按 `#define` / `const` 的注解收集选项。这里不做完整预处理器，而是：
//    1. 读 shaders.properties 的 screen / sliders / profile；
//    2. 读常见 settings 文件并跟随 #include；
//    3. 再扫一遍 shaders/ 下的 .glsl（有上限），只保留 screen/sliders 引用的名字；
//    4. 每个选项记住「来自哪个条目、第几行」，保存时按行回写。
//  这样既覆盖 BSL 的 lib/settings.glsl，也覆盖 Complementary 的 lib/common.glsl，
//  同时不会把 colortex / 内部宏当成用户选项展示。
//

#import "A2ShaderPackOptionsDocument.h"
#import "A2ZipReader.h"
#import <float.h>
#import <math.h>
#import <stdarg.h>

NSString *const A2ShaderPackOptionsErrorDomain = @"A2ShaderPackOptionsErrorDomain";

static const NSUInteger kMaxScannedFiles = 600;
static const NSUInteger kMaxScannedBytes = 64ull * 1024 * 1024;
static const NSUInteger kMaxSingleEntryBytes = 2ull * 1024 * 1024;

static NSError *A2SPError(A2ShaderPackOptionsError code, NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    return [NSError errorWithDomain:A2ShaderPackOptionsErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"光影包解析失败"}];
}

static NSString *A2Trim(NSString *text) {
    return [text stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static BOOL A2ParseDoubleValue(NSString *text, double *out) {
    NSString *trimmed = A2Trim(text);
    if (trimmed.length == 0) return NO;
    if ([trimmed hasSuffix:@"f"] || [trimmed hasSuffix:@"F"]) {
        trimmed = [trimmed substringToIndex:trimmed.length - 1];
    }
    NSScanner *scanner = [NSScanner scannerWithString:trimmed];
    double value = 0;
    if (![scanner scanDouble:&value]) return NO;
    if (!scanner.isAtEnd) return NO;
    if (out) *out = value;
    return YES;
}

static BOOL A2LooksInteger(NSString *text) {
    return ![text containsString:@"."] && ![text containsString:@"e"] &&
           ![text containsString:@"E"];
}

static NSArray<NSString *> *A2WhitespaceTokens(NSString *text) {
    if (text.length == 0) return @[];
    NSMutableString *normalized = [text mutableCopy];
    [normalized replaceOccurrencesOfString:@"\t" withString:@" "
                                  options:0 range:NSMakeRange(0, normalized.length)];
    // 兼容 `//[a,b,c]` 这种少数包会用的逗号分隔
    [normalized replaceOccurrencesOfString:@"," withString:@" "
                                  options:0 range:NSMakeRange(0, normalized.length)];
    NSMutableArray<NSString *> *tokens = [NSMutableArray array];
    for (NSString *part in [normalized componentsSeparatedByCharactersInSet:
                            [NSCharacterSet whitespaceAndNewlineCharacterSet]]) {
        if (part.length > 0) [tokens addObject:part];
    }
    return tokens;
}

static NSArray<NSString *> *A2Lines(NSString *text) {
    NSString *normalized = [text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    normalized = [normalized stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    return [normalized componentsSeparatedByString:@"\n"];
}

static NSString *A2DecodeText(NSData *data) {
    if (!data) return nil;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (text) {
        if ([text hasPrefix:@"\uFEFF"]) text = [text substringFromIndex:1];
        return text;
    }
    // 少数老包的语言文件是 Latin-1；选项名与 GLSL 声明仍是 ASCII，够用。
    text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    if ([text hasPrefix:@"\uFEFF"]) text = [text substringFromIndex:1];
    return text;
}

#pragma mark - 语言文件

static void A2MergeLangText(NSMutableDictionary<NSString *, NSString *> *lang, NSString *text) {
    if (text.length == 0) return;
    for (NSString *line in A2Lines(text)) {
        NSString *trimmed = A2Trim(line);
        if (trimmed.length == 0 || [trimmed hasPrefix:@"#"]) continue;
        NSRange eq = [trimmed rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *key = A2Trim([trimmed substringToIndex:eq.location]);
        NSString *value = A2Trim([trimmed substringFromIndex:eq.location + 1]);
        if (key.length == 0) continue;
        value = [value stringByReplacingOccurrencesOfString:@"\\n" withString:@" "];
        // 语言文件里的 Minecraft 颜色码（§a / §l …）对原生 UI 是噪声。
        static NSRegularExpression *formatCode = nil;
        static dispatch_once_t onceFormat;
        dispatch_once(&onceFormat, ^{
            formatCode = [NSRegularExpression regularExpressionWithPattern:@"\u00a7[0-9A-Fa-fK-ORk-or]"
                                                                   options:0 error:NULL];
        });
        value = [formatCode stringByReplacingMatchesInString:value options:0
                                                       range:NSMakeRange(0, value.length)
                                                withTemplate:@""];
        lang[key] = value;
    }
}

#pragma mark - 候选（同名声明可能出现在多个 #if 分支）

@interface A2ShaderOptionCandidate : NSObject
@property (nonatomic, strong) A2ShaderOption *option;
@property (nonatomic, assign) NSInteger score;
@property (nonatomic, assign) NSUInteger order;
@end
@implementation A2ShaderOptionCandidate
@end

#pragma mark - 解析器

@interface A2ShaderPackOptionsDocument ()
@property (nonatomic, copy, readwrite) NSString *packPath;
@property (nonatomic, copy, readwrite) NSString *packName;
@property (nonatomic, copy, readwrite, nullable) NSString *propertiesEntry;
@property (nonatomic, copy, readwrite) NSArray<A2ShaderOption *> *options;
@property (nonatomic, copy, readwrite) NSArray<A2ShaderOptionScreen *> *screens;
@property (nonatomic, copy, readwrite) NSArray<A2ShaderProfile *> *profiles;
@property (nonatomic, assign, readwrite) NSUInteger programRuleCount;
@property (nonatomic, assign, readwrite) NSUInteger hiddenOptionCount;
@property (nonatomic, copy, readwrite) NSArray<NSString *> *warnings;
@property (nonatomic, strong) NSMutableDictionary<NSString *, A2ShaderOption *> *optionsByName;
@end

@interface A2ShaderOptionsParser : NSObject

@property (nonatomic, copy) NSString *zipPath;
@property (nonatomic, strong) A2ZipReader *zip;
@property (nonatomic, strong) NSMutableDictionary<NSString *, A2ShaderOptionCandidate *> *candidates;
@property (nonatomic, strong) NSMutableArray<NSString *> *candidateOrder;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<A2ShaderOptionLocation *> *> *locationsByName;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *lang;
@property (nonatomic, strong) NSMutableArray<NSString *> *warnings;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSArray<NSString *> *> *screenTokens;
@property (nonatomic, strong) NSMutableArray<NSString *> *screenOrder;
@property (nonatomic, strong) NSMutableArray<NSString *> *rootTokens;
@property (nonatomic, strong) NSMutableSet<NSString *> *sliderNames;
@property (nonatomic, strong) NSMutableDictionary<NSString *, A2ShaderProfile *> *profiles;
@property (nonatomic, strong) NSMutableArray<NSString *> *profileOrder;
@property (nonatomic, assign) NSUInteger programRuleCount;
@property (nonatomic, copy, nullable) NSString *propertiesEntry;
@property (nonatomic, assign) NSUInteger orderCounter;
@property (nonatomic, assign) NSUInteger scannedBytes;

- (nullable A2ShaderPackOptionsDocument *)parseWithError:(NSError **)error;

@end

@implementation A2ShaderOptionsParser

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _candidates = [NSMutableDictionary dictionary];
    _candidateOrder = [NSMutableArray array];
    _locationsByName = [NSMutableDictionary dictionary];
    _lang = [NSMutableDictionary dictionary];
    _warnings = [NSMutableArray array];
    _screenTokens = [NSMutableDictionary dictionary];
    _screenOrder = [NSMutableArray array];
    _rootTokens = [NSMutableArray array];
    _sliderNames = [NSMutableSet set];
    _profiles = [NSMutableDictionary dictionary];
    _profileOrder = [NSMutableArray array];
    return self;
}

#pragma mark 入口

- (nullable A2ShaderPackOptionsDocument *)parseWithError:(NSError **)error {
    NSString *path = self.zipPath;
    if (path.length == 0) {
        if (error) *error = A2SPError(A2ShaderPackOptionsErrorUnreadable, @"没有光影包路径");
        return nil;
    }
    self.zip = [[A2ZipReader alloc] initWithPath:path];
    if (self.zip == nil) {
        if (error) *error = A2SPError(A2ShaderPackOptionsErrorUnreadable,
                                      @"打不开光影包：%@", path.lastPathComponent);
        return nil;
    }

    [self loadLanguage];

    NSString *props = [self firstExistingEntry:@[@"shaders/shaders.properties",
                                                  @"shaders.properties"]];
    if (props.length > 0) {
        self.propertiesEntry = props;
        [self parseProperties:props];
    } else {
        [self.warnings addObject:@"包内没有 shaders.properties，按 GLSL 注解直接列出选项"];
    }

    [self scanOptionSources];

    A2ShaderPackOptionsDocument *doc = [[A2ShaderPackOptionsDocument alloc] init];
    doc.packPath = path;
    doc.packName = path.lastPathComponent ?: path;
    doc.propertiesEntry = self.propertiesEntry;
    doc.programRuleCount = self.programRuleCount;
    doc.warnings = [self.warnings copy];
    doc.profiles = [self buildProfiles];

    NSArray<A2ShaderOption *> *ordered = [self resolvedOptions];
    doc.options = ordered;

    NSMutableDictionary<NSString *, A2ShaderOption *> *byName = [NSMutableDictionary dictionary];
    for (A2ShaderOption *option in ordered) byName[option.name] = option;
    doc.optionsByName = byName;

    doc.screens = [self buildScreensWithOptions:byName];
    doc.hiddenOptionCount = [self countHiddenReferencedOptionsWithKnown:byName];

    if (ordered.count == 0) {
        if (error) {
            *error = A2SPError(A2ShaderPackOptionsErrorNoOptions,
                               @"没有找到可编辑选项（支持 #define / const 与 //[...] 注解）");
        }
        return nil;
    }
    return doc;
}

#pragma mark 语言

- (void)loadLanguage {
    // 先 en_US 打底，再用中文覆盖。OptiFine/Iris 的键名固定，合并顺序只影响展示。
    NSArray<NSString *> *candidates = @[@"shaders/lang/en_US.lang",
                                        @"shaders/lang/en_GB.lang",
                                        @"shaders/lang/zh_TW.lang",
                                        @"shaders/lang/zh_CN.lang"];
    for (NSString *entry in candidates) {
        if (![self.zip containsEntry:entry]) continue;
        NSData *data = [self.zip dataForEntry:entry maxBytes:kMaxSingleEntryBytes];
        if (data.length > kMaxSingleEntryBytes) continue;
        NSString *text = A2DecodeText(data);
        if (text) A2MergeLangText(self.lang, text);
    }
}

- (NSString *)localizedOrNil:(NSString *)key {
    if (key.length == 0) return nil;
    NSString *value = self.lang[key];
    return value.length > 0 ? value : nil;
}

- (NSString *)localizedOrFallback:(NSString *)key fallback:(NSString *)fallback {
    return [self localizedOrNil:key] ?: fallback;
}

#pragma mark properties

- (NSString *)firstExistingEntry:(NSArray<NSString *> *)entries {
    for (NSString *entry in entries) {
        if ([self.zip containsEntry:entry]) return entry;
    }
    return nil;
}

- (void)parseProperties:(NSString *)entry {
    NSData *data = [self.zip dataForEntry:entry maxBytes:kMaxSingleEntryBytes];
    if (data.length > kMaxSingleEntryBytes) {
        [self.warnings addObject:@"shaders.properties 过大，已跳过"];
        return;
    }
    NSString *text = A2DecodeText(data);
    if (!text) {
        [self.warnings addObject:@"shaders.properties 不是可读文本，已跳过"];
        return;
    }

    for (NSString *line in A2Lines(text)) {
        NSString *trimmed = A2Trim(line);
        if (trimmed.length == 0 || [trimmed hasPrefix:@"#"] || [trimmed hasPrefix:@"//"]) continue;
        NSRange eq = [trimmed rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *key = A2Trim([trimmed substringToIndex:eq.location]);
        NSString *value = A2Trim([trimmed substringFromIndex:eq.location + 1]);
        if (key.length == 0) continue;

        if ([key isEqualToString:@"sliders"]) {
            for (NSString *name in A2WhitespaceTokens(value)) [self.sliderNames addObject:name];
            continue;
        }
        if ([key isEqualToString:@"screen"]) {
            [self.rootTokens setArray:A2WhitespaceTokens(value)];
            continue;
        }
        if ([key hasPrefix:@"screen."]) {
            NSString *sid = [key substringFromIndex:@"screen.".length];
            if (sid.length == 0) continue;
            if (!self.screenTokens[sid]) [self.screenOrder addObject:sid];
            self.screenTokens[sid] = A2WhitespaceTokens(value);
            continue;
        }
        if ([key hasPrefix:@"profile."]) {
            NSString *name = [key substringFromIndex:@"profile.".length];
            if (name.length == 0) continue;
            A2ShaderProfile *profile = [self profileWithName:name];
            NSMutableDictionary *assignments = [profile.assignments mutableCopy] ?: [NSMutableDictionary dictionary];
            NSArray<NSString *> *profileTokens = A2WhitespaceTokens(value);
            for (NSUInteger ti = 0; ti < profileTokens.count; ti++) {
                NSString *t = profileTokens[ti];
                BOOL on = YES;
                if ([t hasPrefix:@"!"]) {
                    on = NO;
                    t = [t substringFromIndex:1];
                }
                if ([t hasPrefix:@"profile."]) {
                    NSString *parent = [t substringFromIndex:@"profile.".length];
                    if (parent.length > 0) profile.parentProfileName = parent;
                    continue;
                }
                NSRange tokenEq = [t rangeOfString:@"="];
                if (tokenEq.location != NSNotFound) {
                    NSString *namePart = A2Trim([t substringToIndex:tokenEq.location]);
                    NSString *valuePart = A2Trim([t substringFromIndex:tokenEq.location + 1]);
                    if (namePart.length > 0) assignments[namePart] = valuePart.length ? valuePart : (on ? @"true" : @"false");
                } else if (t.length > 0) {
                    // 老包（SEUS）的 profile 用空格分隔值：`TONEMAP_STRENGTH 3.0`。
                    // 只有下一个 token 明确是数字 / true / false 时才吃掉它，避免
                    // 把 `A B` 里的 B 误当成 A 的值。
                    NSString *next = (ti + 1 < profileTokens.count) ? profileTokens[ti + 1] : nil;
                    double ignored = 0;
                    BOOL nextIsValue = next.length > 0 &&
                        (![next hasPrefix:@"!"] && ![next hasPrefix:@"profile."] &&
                         [next rangeOfString:@"="].location == NSNotFound &&
                         (A2ParseDoubleValue(next, &ignored) ||
                          [next.lowercaseString isEqualToString:@"true"] ||
                          [next.lowercaseString isEqualToString:@"false"]));
                    if (nextIsValue) {
                        assignments[t] = next;
                        ti++;
                    } else {
                        assignments[t] = on ? @"true" : @"false";
                    }
                }
            }
            profile.assignments = assignments;
            continue;
        }
        if ([key hasPrefix:@"program."] && [key hasSuffix:@".enabled"]) {
            self.programRuleCount++;
            continue;
        }
        // 其它键（颜色/字体/云设置等）不是用户选项，忽略即可。
    }
}

- (A2ShaderProfile *)profileWithName:(NSString *)name {
    A2ShaderProfile *profile = self.profiles[name];
    if (!profile) {
        profile = [[A2ShaderProfile alloc] init];
        profile.name = name;
        profile.displayName = name;
        profile.assignments = @{};
        self.profiles[name] = profile;
        [self.profileOrder addObject:name];
    }
    return profile;
}

#pragma mark GLSL 扫描

- (void)scanOptionSources {
    NSMutableSet<NSString *> *visited = [NSMutableSet set];
    NSMutableArray<NSString *> *queue = [NSMutableArray array];
    NSArray<NSString *> *explicit = @[@"shaders/settings.glsl",
                                      @"shaders/lib/settings.glsl",
                                      @"shaders/lib/pipelineSettings.glsl",
                                      @"shaders/lib/common.glsl"];
    for (NSString *entry in explicit) {
        if ([self.zip containsEntry:entry] && ![visited containsObject:entry]) {
            [visited addObject:entry];
            [queue addObject:entry];
        }
    }

    // 第一轮：显式候选 + 递归 #include（最常见的是 settings.glsl 引 lib/*.glsl）。
    NSUInteger head = 0;
    while (head < queue.count) {
        NSString *entry = queue[head++];
        BOOL explicitFile = [explicit containsObject:entry];
        [self parseOptionsInEntry:entry explicit:explicitFile included:!explicitFile];
        for (NSString *include in [self includesInEntry:entry]) {
            NSString *resolved = [self resolveInclude:include fromEntry:entry];
            if (resolved.length == 0 || [visited containsObject:resolved]) continue;
            if (![self.zip containsEntry:resolved]) continue;
            [visited addObject:resolved];
            [queue addObject:resolved];
        }
        if (visited.count >= kMaxScannedFiles || self.scannedBytes >= kMaxScannedBytes) break;
    }

    // 第二轮：兜底扫 shaders/ 下所有 .glsl。只保留 screen/sliders 引用的名字，
    // 且优先级低于显式 settings 文件 —— 不会让 #if 分支里的内部宏盖掉真选项。
    // 不只 .glsl：SEUS 的选项声明直接写在 composite.fsh / final.fsh 里。
    NSArray<A2ZipEntryInfo *> *allSources = [[self.zip entryInfos] filteredArrayUsingPredicate:
        [NSPredicate predicateWithBlock:^BOOL(A2ZipEntryInfo *info, NSDictionary *bindings) {
            NSString *lower = info.name.lowercaseString;
            BOOL source = [lower hasSuffix:@".glsl"] || [lower hasSuffix:@".fsh"] ||
                          [lower hasSuffix:@".vsh"] || [lower hasSuffix:@".inc"];
            return !info.isDirectory && !info.isSymbolicLink && source &&
                   info.uncompressedSize > 0 && info.uncompressedSize <= kMaxSingleEntryBytes;
        }]];
    allSources = [allSources sortedArrayUsingComparator:^NSComparisonResult(A2ZipEntryInfo *a, A2ZipEntryInfo *b) {
        return [a.name compare:b.name options:NSCaseInsensitiveSearch];
    }];

    for (A2ZipEntryInfo *info in allSources) {
        if (visited.count >= kMaxScannedFiles || self.scannedBytes >= kMaxScannedBytes) break;
        if ([visited containsObject:info.name]) continue;
        [visited addObject:info.name];
        [self parseOptionsInEntry:info.name explicit:NO included:NO];
    }
}

- (NSArray<NSString *> *)includesInEntry:(NSString *)entry {
    NSData *data = [self.zip dataForEntry:entry maxBytes:kMaxSingleEntryBytes];
    if (!data || data.length > kMaxSingleEntryBytes) return @[];
    NSString *text = A2DecodeText(data);
    if (!text) return @[];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"^\\s*#include\\s+[<\"]([^>\"]+)[>\"]" options:0 error:NULL];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *line in A2Lines(text)) {
        NSTextCheckingResult *m = [re firstMatchInString:line options:0
                                                   range:NSMakeRange(0, line.length)];
        if (m && m.numberOfRanges > 1) [out addObject:[line substringWithRange:[m rangeAtIndex:1]]];
    }
    return out;
}

- (NSString *)resolveInclude:(NSString *)include fromEntry:(NSString *)entry {
    NSString *raw = A2Trim(include);
    if (raw.length == 0) return nil;
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    NSString *parent = entry.stringByDeletingLastPathComponent;
    if ([raw hasPrefix:@"/"]) [candidates addObject:[@"shaders" stringByAppendingString:raw]];
    else {
        [candidates addObject:[parent stringByAppendingPathComponent:raw]];
        [candidates addObject:[@"shaders" stringByAppendingPathComponent:raw]];
        [candidates addObject:[@"shaders/lib" stringByAppendingPathComponent:raw]];
    }
    for (NSString *candidate in candidates) {
        NSString *normalized = [self normalizedEntryPath:candidate];
        if (normalized && [self.zip containsEntry:normalized]) return normalized;
    }
    return nil;
}

/// 归一化 zip 内相对路径（处理 `./`、`lib/../`），并拒绝逃出 shaders/ 的路径。
- (nullable NSString *)normalizedEntryPath:(NSString *)path {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *part in [path componentsSeparatedByString:@"/"]) {
        if (part.length == 0 || [part isEqualToString:@"."]) continue;
        if ([part isEqualToString:@".."]) {
            if (parts.count == 0) return nil;
            [parts removeLastObject];
        } else {
            [parts addObject:part];
        }
    }
    NSString *out = [parts componentsJoinedByString:@"/"];
    return [out hasPrefix:@"shaders/"] ? out : nil;
}

- (void)parseOptionsInEntry:(NSString *)entry explicit:(BOOL)explicit included:(BOOL)included {
    NSData *data = [self.zip dataForEntry:entry maxBytes:kMaxSingleEntryBytes];
    if (!data || data.length == 0) return;
    if (data.length > kMaxSingleEntryBytes) return;
    self.scannedBytes += data.length;
    NSString *text = A2DecodeText(data);
    if (!text) return;

    NSArray<NSString *> *lines = A2Lines(text);
    for (NSUInteger i = 0; i < lines.count; i++) {
        [self parseOptionLine:lines[i]
                        entry:entry
                         line:i
                     explicit:explicit
                     included:included];
    }
}

- (void)parseOptionLine:(NSString *)line
                  entry:(NSString *)entry
                   line:(NSUInteger)lineNumber
               explicit:(BOOL)explicit
               included:(BOOL)included {
    // 正则都是不可变对象，编译一次即可。逐行 new 正则在 64MB 包上会把主线程
    // 拖成秒级卡顿，也会产生大量短命对象。
    static NSRegularExpression *annRE = nil;
    static NSRegularExpression *tailRE = nil;
    static NSRegularExpression *leadCommentRE = nil;
    static NSRegularExpression *defineRE = nil;
    static NSRegularExpression *constRE = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        annRE = [NSRegularExpression regularExpressionWithPattern:
            @"//\\s*\\[([^\\]]*)\\]" options:0 error:NULL];
        tailRE = [NSRegularExpression regularExpressionWithPattern:
            @"//[^\\n]*?\\[([^\\]]*)\\]\\s*$" options:0 error:NULL];
        leadCommentRE = [NSRegularExpression regularExpressionWithPattern:
            @"^\\s*//" options:0 error:NULL];
        defineRE = [NSRegularExpression regularExpressionWithPattern:
            @"^#define\\s+([A-Za-z_][A-Za-z0-9_]*)(?:\\s+(.*?))?\\s*$" options:0 error:NULL];
        constRE = [NSRegularExpression regularExpressionWithPattern:
            @"^const\\s+(int|float|bool)\\s+([A-Za-z_][A-Za-z0-9_]*)\\s*=\\s*([^;]*?)\\s*;\\s*$"
            options:0 error:NULL];
    });

    NSString *annotation = nil;
    NSRange annotationRange = NSMakeRange(NSNotFound, 0);
    NSTextCheckingResult *annMatch = [annRE firstMatchInString:line options:0
                                                         range:NSMakeRange(0, line.length)];
    if (!annMatch) {
        // SEUS 风格：`// Shadowmap resolution [1024 2048 4096]` —— 方括号在
        // 说明文字末尾，前面没有紧贴 `//[`。只接受“行尾方括号”，避免把正文里的
        // 普通括号说明误当可选值。
        annMatch = [tailRE firstMatchInString:line options:0
                                        range:NSMakeRange(0, line.length)];
    }
    if (annMatch && annMatch.numberOfRanges > 1) {
        annotation = [line substringWithRange:[annMatch rangeAtIndex:1]];
        annotationRange = annMatch.range;
    }

    NSString *work = annotationRange.location != NSNotFound
        ? [line substringToIndex:annotationRange.location] : line;
    // 去掉声明后的普通注释（`#define FOO 1 // note`）。注意：行首的 `//#define`
    // 是「禁用开关」，必须保留到下面判断之后再删。
    NSTextCheckingResult *leadMatch = [leadCommentRE firstMatchInString:work options:0
                                                                  range:NSMakeRange(0, work.length)];
    BOOL commented = leadMatch != nil;
    if (commented) {
        work = [work stringByReplacingCharactersInRange:leadMatch.range withString:@""];
    }
    NSRange ordinaryComment = [work rangeOfString:@"//"];
    if (ordinaryComment.location != NSNotFound) work = [work substringToIndex:ordinaryComment.location];
    work = A2Trim(work);
    if (work.length == 0) return;

    NSString *name = nil;
    NSString *rawValue = nil;
    BOOL isConst = NO;
    NSString *declaredType = nil;
    NSTextCheckingResult *m = [defineRE firstMatchInString:work options:0
                                                     range:NSMakeRange(0, work.length)];
    if (m && m.numberOfRanges > 1) {
        name = [work substringWithRange:[m rangeAtIndex:1]];
        if (m.numberOfRanges > 2 && [m rangeAtIndex:2].location != NSNotFound) {
            rawValue = A2Trim([work substringWithRange:[m rangeAtIndex:2]]);
        }
    } else {
        m = [constRE firstMatchInString:work options:0 range:NSMakeRange(0, work.length)];
        if (m && m.numberOfRanges > 3) {
            isConst = YES;
            declaredType = [work substringWithRange:[m rangeAtIndex:1]];
            name = [work substringWithRange:[m rangeAtIndex:2]];
            rawValue = A2Trim([work substringWithRange:[m rangeAtIndex:3]]);
        }
    }
    if (name.length == 0) return;
    if ([name hasPrefix:@"__"]) return;
    if (rawValue.length == 0) rawValue = nil;

    BOOL hasScreenLayout = self.rootTokens.count > 0 || self.screenTokens.count > 0;
    BOOL referenced = [self isNameReferenced:name];
    NSString *sliderName = [self.sliderNames containsObject:name] ? name : nil;
    if (!referenced && !sliderName) {
        // 没有 screen 布局的包：只把带 `//[...]` 注解的声明当用户选项。
        if (hasScreenLayout) return;
        if (annotation.length == 0) return;
    }
    NSArray<NSString *> *choiceTokens = annotation.length > 0 ? A2WhitespaceTokens(annotation) : @[];
    NSMutableArray<NSString *> *choices = [NSMutableArray array];
    BOOL allNumeric = choiceTokens.count > 0;
    for (NSString *token in choiceTokens) {
        NSString *t = A2Trim(token);
        if (t.length == 0) continue;
        if (![choices containsObject:t]) [choices addObject:t];
        double ignored = 0;
        if (!A2ParseDoubleValue(t, &ignored)) allNumeric = NO;
    }
    // 只有一个取值的声明（BSL 的 ABOUT、Complementary 的 infoN）是版本/说明文本，
    // 没有可编辑空间，隐藏而不是给一个拖不动的滑条。
    if (choices.count == 1) return;

    A2ShaderOption *option = [[A2ShaderOption alloc] init];
    option.name = name;
    option.displayName = [self localizedOrFallback:[@"option." stringByAppendingString:name]
                                          fallback:name];
    option.detail = [self localizedOrNil:[[@"option." stringByAppendingString:name]
                                          stringByAppendingString:@".comment"]];
    option.sourceEntry = entry;
    option.sourceLine = lineNumber;
    option.isConstDeclaration = isConst;
    option.declarationWasCommented = commented;
    option.booleanHasExplicitValue = (rawValue.length > 0);

    BOOL explicitBoolValue = NO;
    BOOL parsedBool = NO;
    if (rawValue.length > 0) {
        NSString *lower = rawValue.lowercaseString;
        if ([lower isEqualToString:@"true"] || [lower isEqualToString:@"false"]) {
            parsedBool = YES;
            explicitBoolValue = [lower isEqualToString:@"true"];
        }
    }

    BOOL numericValue = NO;
    double number = 0;
    if (rawValue.length > 0) numericValue = A2ParseDoubleValue(rawValue, &number);

    // 注释掉的数值声明在 Iris 里不是「开关」；把它当成当前值再取消注释会改变语义。
    // 只支持 `//#define FEATURE` 这种开关；其余注释数值隐藏。
    if (commented && rawValue.length > 0 && !parsedBool) return;

    if (rawValue.length == 0 || parsedBool || (isConst && [declaredType isEqualToString:@"bool"])) {
        option.kind = A2ShaderOptionKindBoolean;
        option.booleanValue = rawValue.length == 0 ? !commented : explicitBoolValue;
        option.defaultBooleanValue = option.booleanValue;
        option.value = option.booleanValue ? @"true" : @"false";
        option.defaultValue = option.value;
    } else if (choices.count > 1 && allNumeric) {
        // 数值注解 -> 离散 slider。排序后 slider 的方向与数值大小一致。
        // 只有一个数值的注解（`//[0]`）没有可拖动空间，走下面的 enum 分支。
        NSArray<NSString *> *sorted = [choices sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [a doubleValue] < [b doubleValue] ? NSOrderedAscending :
                   ([a doubleValue] > [b doubleValue] ? NSOrderedDescending : NSOrderedSame);
        }];
        option.choices = sorted;
        option.discrete = YES;
        option.integer = YES;
        for (NSString *v in sorted) if (!A2LooksInteger(v)) { option.integer = NO; break; }
        option.kind = option.integer ? A2ShaderOptionKindIntegerSlider : A2ShaderOptionKindFloatSlider;
        option.minValue = sorted.firstObject.doubleValue;
        option.maxValue = sorted.lastObject.doubleValue;
        double smallestStep = 0;
        for (NSUInteger i = 1; i < sorted.count; i++) {
            double diff = fabs(sorted[i].doubleValue - sorted[i - 1].doubleValue);
            if (diff > 1e-9 && (smallestStep == 0 || diff < smallestStep)) smallestStep = diff;
        }
        option.stepValue = smallestStep > 0 ? smallestStep : (option.integer ? 1.0 : 0.01);
        option.value = rawValue;
        option.defaultValue = rawValue;
        if (option.integer && numericValue) option.value = [NSString stringWithFormat:@"%ld", (long)llround(number)];
        if (option.integer && numericValue) option.defaultValue = option.value;
    } else if (choices.count > 0) {
        option.kind = A2ShaderOptionKindEnum;
        option.choices = choices;
        option.discrete = YES;
        option.value = rawValue ?: @"";
        option.defaultValue = option.value;
        if (rawValue.length == 0) {
            option.value = choices.firstObject ?: @"";
            option.defaultValue = option.value;
        }
    } else if (numericValue) {
        option.kind = A2LooksInteger(rawValue) ? A2ShaderOptionKindIntegerSlider
                                               : A2ShaderOptionKindFloatSlider;
        option.integer = (option.kind == A2ShaderOptionKindIntegerSlider);
        option.discrete = NO;
        option.value = rawValue;
        option.defaultValue = rawValue;
        [self deriveBoundsForOption:option number:number];
    } else {
        // 非数值、无注解、又被 screen 引用的宏：多半是内部别名，按约定隐藏。
        return;
    }

    if (option.choices.count > 0) {
        NSMutableDictionary<NSString *, NSString *> *labels = [NSMutableDictionary dictionary];
        for (NSString *choice in option.choices) {
            NSString *key = [NSString stringWithFormat:@"value.%@.%@", name, choice];
            NSString *label = [self localizedOrNil:key];
            if (label.length > 0) labels[choice] = label;
        }
        option.choiceLabels = labels;
    }

    // 记录这份声明的位置（同名声明可能在多个 .fsh/.glsl 里各有一份）。
    A2ShaderOptionLocation *location = [[A2ShaderOptionLocation alloc] init];
    location.sourceEntry = entry;
    location.sourceLine = lineNumber;
    location.isConstDeclaration = isConst;
    location.declarationWasCommented = commented;
    location.hasExplicitValue = (rawValue.length > 0);
    NSMutableArray<A2ShaderOptionLocation *> *locations = self.locationsByName[name];
    if (!locations) {
        locations = [NSMutableArray array];
        self.locationsByName[name] = locations;
    }
    BOOL duplicateLocation = NO;
    for (A2ShaderOptionLocation *existing in locations) {
        if ([existing.sourceEntry isEqualToString:entry] && existing.sourceLine == lineNumber) {
            duplicateLocation = YES;
            break;
        }
    }
    if (!duplicateLocation) [locations addObject:location];

    NSInteger score = 10;
    if (explicit) score += 100;
    else if (included) score += 50;
    if (annotation.length > 0) score += 5;
    if (referenced) score += 20;
    if ([entry.lowercaseString containsString:@"settings"]) score += 3;
    if ([entry.lowercaseString containsString:@"common"]) score += 2;

    A2ShaderOptionCandidate *old = self.candidates[name];
    if (old && old.score >= score) return;
    A2ShaderOptionCandidate *candidate = [[A2ShaderOptionCandidate alloc] init];
    candidate.option = option;
    candidate.score = score;
    candidate.order = self.orderCounter++;
    self.candidates[name] = candidate;
    if (!old) [self.candidateOrder addObject:name];
}

- (void)deriveBoundsForOption:(A2ShaderOption *)option number:(double)number {
    if (option.integer) {
        long long v = llround(number);
        long long lo = MIN(0LL, v < 0 ? v * 2 : 0LL);
        long long hi = MAX(100LL, llabs(v) * 2);
        if (hi <= lo) hi = lo + 100;
        option.minValue = (double)lo;
        option.maxValue = (double)hi;
        option.stepValue = 1.0;
    } else {
        if (number > 0) {
            option.minValue = 0;
            option.maxValue = number * 2.0;
        } else if (number < 0) {
            option.minValue = number * 2.0;
            option.maxValue = 0;
        } else {
            option.minValue = 0;
            option.maxValue = 1;
        }
        option.stepValue = 0.01;
    }
}

- (BOOL)isNameReferenced:(NSString *)name {
    for (NSArray<NSString *> *tokens in self.screenTokens.allValues) {
        if ([tokens containsObject:name]) return YES;
    }
    if ([self.rootTokens containsObject:name]) return YES;
    if ([self.sliderNames containsObject:name]) return YES;
    for (A2ShaderProfile *profile in self.profiles.allValues) {
        if (profile.assignments[name]) return YES;
    }
    return NO;
}

- (NSArray<A2ShaderOption *> *)resolvedOptions {
    NSMutableArray<A2ShaderOption *> *out = [NSMutableArray array];
    for (NSString *name in self.candidateOrder) {
        A2ShaderOptionCandidate *candidate = self.candidates[name];
        if (candidate.option) [out addObject:candidate.option];
    }
    [out sortUsingComparator:^NSComparisonResult(A2ShaderOption *a, A2ShaderOption *b) {
        NSComparisonResult byEntry = [a.sourceEntry compare:b.sourceEntry options:NSCaseInsensitiveSearch];
        if (byEntry != NSOrderedSame) return byEntry;
        if (a.sourceLine < b.sourceLine) return NSOrderedAscending;
        if (a.sourceLine > b.sourceLine) return NSOrderedDescending;
        return [a.name compare:b.name];
    }];
    for (A2ShaderOption *option in out) {
        NSMutableArray<A2ShaderOptionLocation *> *locations = self.locationsByName[option.name];
        if (locations.count > 0) option.locations = [locations copy];
    }
    return out;
}

#pragma mark screen 树

- (NSArray<A2ShaderOptionScreen *> *)buildScreensWithOptions:(NSDictionary<NSString *, A2ShaderOption *> *)byName {
    NSMutableArray<A2ShaderOptionScreen *> *out = [NSMutableArray array];
    NSMutableSet<NSString *> *visitedScreens = [NSMutableSet set];
    NSMutableSet<NSString *> *usedOptions = [NSMutableSet set];

    __block __weak void (^weakVisit)(NSString *);
    __block void (^visit)(NSString *);
    weakVisit = visit = ^(NSString *sid) {
        if (sid.length == 0 || [visitedScreens containsObject:sid]) return;
        [visitedScreens addObject:sid];
        NSArray<NSString *> *tokens = self.screenTokens[sid] ?: @[];
        NSMutableArray<A2ShaderOption *> *rows = [NSMutableArray array];
        NSMutableArray<NSString *> *subScreens = [NSMutableArray array];
        for (NSString *token in tokens) {
            if (token.length == 0) continue;
            if ([token hasPrefix:@"["] && [token hasSuffix:@"]"]) {
                NSString *sub = [token substringWithRange:NSMakeRange(1, token.length - 2)];
                if (sub.length > 0) [subScreens addObject:sub];
                continue;
            }
            if ([token hasPrefix:@"<"] && [token hasSuffix:@">"]) continue;
            if (self.screenTokens[token]) { [subScreens addObject:token]; continue; }
            if ([token isEqualToString:@"profile"] && self.profiles.count > 0) continue;
            A2ShaderOption *option = byName[token];
            if (option && ![usedOptions containsObject:option.name]) {
                option.screenID = sid;
                [usedOptions addObject:option.name];
                [rows addObject:option];
            }
        }
        if (rows.count > 0) {
            A2ShaderOptionScreen *screen = [[A2ShaderOptionScreen alloc] init];
            screen.screenID = sid;
            screen.title = [self localizedOrFallback:[@"screen." stringByAppendingString:sid]
                                            fallback:sid];
            screen.options = rows;
            [out addObject:screen];
        }
        for (NSString *sub in subScreens) {
            if (weakVisit) weakVisit(sub);
        }
    };

    // root 的直接选项（少见）先作为「常规」一屏。
    NSMutableArray<A2ShaderOption *> *rootRows = [NSMutableArray array];
    NSMutableArray<NSString *> *rootSubScreens = [NSMutableArray array];
    for (NSString *token in self.rootTokens) {
        if (token.length == 0) continue;
        if ([token hasPrefix:@"["] && [token hasSuffix:@"]"]) {
            NSString *sub = [token substringWithRange:NSMakeRange(1, token.length - 2)];
            if (sub.length > 0) [rootSubScreens addObject:sub];
            continue;
        }
        if ([token hasPrefix:@"<"] && [token hasSuffix:@">"]) continue;
        if (self.screenTokens[token]) { [rootSubScreens addObject:token]; continue; }
        if ([token isEqualToString:@"profile"] && self.profiles.count > 0) continue;
        A2ShaderOption *option = byName[token];
        if (option && ![usedOptions containsObject:option.name]) {
            option.screenID = @"@root";
            [usedOptions addObject:option.name];
            [rootRows addObject:option];
        }
    }
    if (rootRows.count > 0) {
        A2ShaderOptionScreen *screen = [[A2ShaderOptionScreen alloc] init];
        screen.screenID = @"@root";
        screen.title = @"常规";
        screen.options = rootRows;
        [out addObject:screen];
    }
    for (NSString *sid in rootSubScreens) visit(sid);
    for (NSString *sid in self.screenOrder) visit(sid);

    // 布局缺失 / 全部声明与 screen 对不上：退化为一屏，至少让用户能改。
    if (out.count == 0 && byName.count > 0) {
        NSArray *all = [byName.allValues sortedArrayUsingComparator:^NSComparisonResult(A2ShaderOption *a, A2ShaderOption *b) {
            return [a.name compare:b.name];
        }];
        A2ShaderOptionScreen *screen = [[A2ShaderOptionScreen alloc] init];
        screen.screenID = @"@all";
        screen.title = @"选项";
        screen.options = all;
        [out addObject:screen];
        [self.warnings addObject:@"shaders.properties 没有可用的 screen 布局，已按字母顺序列出全部选项"];
    }
    return out;
}

- (NSUInteger)countHiddenReferencedOptionsWithKnown:(NSDictionary<NSString *, A2ShaderOption *> *)known {
    NSMutableSet<NSString *> *referenced = [NSMutableSet set];
    NSMutableArray<NSArray<NSString *> *> *allTokenLists = [NSMutableArray array];
    [allTokenLists addObject:self.rootTokens];
    [allTokenLists addObjectsFromArray:self.screenTokens.allValues];
    for (NSArray<NSString *> *tokens in allTokenLists) {
        for (NSString *token in tokens) {
            if ([token hasPrefix:@"["] || [token hasPrefix:@"<"] || [token hasSuffix:@"]"]) continue;
            if ([token isEqualToString:@"profile"]) continue;
            if (self.screenTokens[token]) continue;
            if ([token hasPrefix:@"info"] && token.length > 4) continue;
            [referenced addObject:token];
        }
    }
    [referenced minusSet:[NSSet setWithArray:known.allKeys]];
    [referenced minusSet:[NSSet setWithArray:self.screenTokens.allKeys]];
    return referenced.count;
}

#pragma mark profiles

- (NSArray<A2ShaderProfile *> *)buildProfiles {
    NSMutableArray<A2ShaderProfile *> *out = [NSMutableArray array];
    for (NSString *name in self.profileOrder) {
        A2ShaderProfile *profile = self.profiles[name];
        if (!profile) continue;
        profile.displayName = [self localizedOrFallback:[@"profile." stringByAppendingString:name]
                                               fallback:name];
        [out addObject:profile];
    }
    return out;
}

@end

#pragma mark - 文档

@implementation A2ShaderPackOptionsDocument

+ (nullable instancetype)documentWithPackPath:(NSString *)path error:(NSError **)error {
    A2ShaderOptionsParser *parser = [[A2ShaderOptionsParser alloc] init];
    // 路径经 zip 读取器校验；这里先挡住明显的空值。
    if (path.length == 0) {
        if (error) *error = A2SPError(A2ShaderPackOptionsErrorUnreadable, @"没有光影包路径");
        return nil;
    }
    parser.zipPath = path;
    return [parser parseWithError:error];
}

- (nullable A2ShaderOption *)optionNamed:(NSString *)name {
    return self.optionsByName[name];
}

- (NSUInteger)modifiedCount {
    NSUInteger count = 0;
    for (A2ShaderOption *option in self.options) if (option.isModified) count++;
    return count;
}

- (NSArray<A2ShaderOption *> *)modifiedOptions {
    NSMutableArray<A2ShaderOption *> *out = [NSMutableArray array];
    for (A2ShaderOption *option in self.options) if (option.isModified) [out addObject:option];
    return out;
}

- (void)resetAllToDefaults {
    for (A2ShaderOption *option in self.options) [option resetToDefault];
}

- (NSUInteger)applyProfile:(A2ShaderProfile *)profile {
    NSMutableSet<NSString *> *visited = [NSMutableSet set];
    return [self applyProfile:profile visited:visited];
}

- (NSUInteger)applyProfile:(A2ShaderProfile *)profile visited:(NSMutableSet<NSString *> *)visited {
    if (!profile || [visited containsObject:profile.name]) return 0;
    [visited addObject:profile.name];
    NSUInteger changed = 0;
    if (profile.parentProfileName.length > 0) {
        A2ShaderProfile *parent = nil;
        for (A2ShaderProfile *candidate in self.profiles) {
            if ([candidate.name isEqualToString:profile.parentProfileName]) { parent = candidate; break; }
        }
        changed += [self applyProfile:parent visited:visited];
    }
    for (NSString *name in profile.assignments) {
        A2ShaderOption *option = self.optionsByName[name];
        if (!option) continue;
        NSString *raw = profile.assignments[name];
        NSString *lower = raw.lowercaseString;
        if (option.kind == A2ShaderOptionKindBoolean) {
            BOOL on = !([lower isEqualToString:@"false"] || [lower isEqualToString:@"0"] ||
                        [lower isEqualToString:@"off"]);
            if (option.booleanValue != on) {
                option.booleanValue = on;
                changed++;
            }
        } else {
            if (![option.value isEqualToString:raw]) {
                option.value = raw;
                changed++;
            }
        }
    }
    return changed;
}

@end
