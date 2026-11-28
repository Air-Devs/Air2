//
//  A2PluginLaunchMerge.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2PluginLaunchMerge.h"

NSString *const A2PluginLaunchArgsEnabledDefaultsKey = @"A2PluginLaunchArgsEnabled";

BOOL A2PluginLaunchArgsFeatureEnabled(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    // 未设置 = OFF；只有显式 YES 才开启（P3c-2 的默认行为）。
    return [defaults objectForKey:A2PluginLaunchArgsEnabledDefaultsKey] != nil &&
           [defaults boolForKey:A2PluginLaunchArgsEnabledDefaultsKey];
}

NSString *A2PluginLaunchKindName(A2PluginLaunchArgumentKind kind) {
    switch (kind) {
        case A2PluginLaunchArgumentKindProperty: return @"property";
        case A2PluginLaunchArgumentKindJVM: return @"jvm";
        case A2PluginLaunchArgumentKindGame: return @"game";
    }
    return @"unknown";
}

static const NSUInteger kA2PluginLaunchPropertyValueMaxBytes = 2 * 1024;
static const NSUInteger kA2PluginLaunchPropertyPerPluginMaxBytes = 16 * 1024;
static const NSUInteger kA2PluginLaunchPropertyPerPluginMaxCount = 64;
static const NSUInteger kA2PluginLaunchJVMArgMaxBytes = 2 * 1024;
static const NSUInteger kA2PluginLaunchJVMArgsPerPluginMaxCount = 64;
static const NSUInteger kA2PluginLaunchGameArgMaxBytes = 1024;
static const NSUInteger kA2PluginLaunchGameArgsPerPluginMaxCount = 32;
static const NSUInteger kA2PluginLaunchGameMergedMaxBytes = 8 * 1024;
static const NSUInteger kA2PluginLaunchMergedMaxBytes = 32 * 1024;
static const NSUInteger kA2PluginLaunchMergedMaxCount = 128;

static NSUInteger A2PluginLaunchBytes(NSString *text) {
    NSData *data = [(text ?: @"") dataUsingEncoding:NSUTF8StringEncoding];
    return data.length;
}

static BOOL A2PluginLaunchHasNewlineOrNUL(NSString *text) {
    if (text == nil) return NO;
    if ([text containsString:@"\0"]) return YES;
    return [text rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound;
}

static BOOL A2PluginLaunchIsArrayOfStrings(id value) {
    if (![value isKindOfClass:NSArray.class]) return NO;
    for (id item in (NSArray *)value) {
        if (![item isKindOfClass:NSString.class]) return NO;
    }
    return YES;
}

@interface A2PluginLaunchArgument ()
@property (nonatomic, copy, readwrite) NSString *pluginId;
@property (nonatomic, assign, readwrite) A2PluginLaunchArgumentKind kind;
@property (nonatomic, copy, readwrite) NSString *key;
@property (nonatomic, copy, readwrite) NSString *value;
@end

@implementation A2PluginLaunchArgument

- (NSString *)displayText {
    if (self.kind == A2PluginLaunchArgumentKindProperty) {
        return [NSString stringWithFormat:@"%@=%@", self.key ?: @"", self.value ?: @""];
    }
    return self.value ?: @"";
}

@end

@interface A2PluginLaunchRejection ()
@property (nonatomic, copy, readwrite) NSString *pluginId;
@property (nonatomic, assign, readwrite) A2PluginLaunchArgumentKind kind;
@property (nonatomic, copy, readwrite) NSString *code;
@property (nonatomic, copy, readwrite) NSString *value;
@property (nonatomic, copy, readwrite) NSString *reason;
@end

@implementation A2PluginLaunchRejection
@end

@interface A2PluginMergedLaunch ()
@property (nonatomic, copy, readwrite) NSArray<A2PluginLaunchArgument *> *propertyArguments;
@property (nonatomic, copy, readwrite) NSArray<A2PluginLaunchArgument *> *jvmArguments;
@property (nonatomic, copy, readwrite) NSArray<A2PluginLaunchArgument *> *gameArguments;
@property (nonatomic, copy, readwrite) NSArray<A2PluginLaunchRejection *> *rejections;
@property (nonatomic, copy, readwrite) NSArray<NSString *> *propertyOptionStrings;
@property (nonatomic, copy, readwrite) NSArray<NSString *> *jvmOptionStrings;
@property (nonatomic, copy, readwrite) NSArray<NSString *> *gameArgumentStrings;
@property (nonatomic, assign, readwrite) NSUInteger byteCount;
@end

@implementation A2PluginMergedLaunch

- (instancetype)initWithPropertyArguments:(NSArray<A2PluginLaunchArgument *> *)properties
                            jvmArguments:(NSArray<A2PluginLaunchArgument *> *)jvm
                            gameArguments:(NSArray<A2PluginLaunchArgument *> *)game
                               rejections:(NSArray<A2PluginLaunchRejection *> *)rejections
                                byteCount:(NSUInteger)byteCount {
    self = [super init];
    if (self) {
        _propertyArguments = [properties copy] ?: @[];
        _jvmArguments = [jvm copy] ?: @[];
        _gameArguments = [game copy] ?: @[];
        _rejections = [rejections copy] ?: @[];
        _byteCount = byteCount;

        NSMutableArray<NSString *> *propertyOptions = [NSMutableArray array];
        for (A2PluginLaunchArgument *item in _propertyArguments) {
            [propertyOptions addObject:[NSString stringWithFormat:@"-D%@=%@",
                                       item.key ?: @"", item.value ?: @""]];
        }
        _propertyOptionStrings = [propertyOptions copy];

        NSMutableArray<NSString *> *jvmOptions = [NSMutableArray array];
        for (A2PluginLaunchArgument *item in _jvmArguments) {
            [jvmOptions addObject:item.value ?: @""];
        }
        _jvmOptionStrings = [jvmOptions copy];

        NSMutableArray<NSString *> *gameOptions = [NSMutableArray array];
        for (A2PluginLaunchArgument *item in _gameArguments) {
            [gameOptions addObject:item.value ?: @""];
        }
        _gameArgumentStrings = [gameOptions copy];
    }
    return self;
}

- (A2PluginMergedLaunch *)mergedLaunchByAddingRejections:(NSArray<A2PluginLaunchRejection *> *)rejections {
    NSMutableArray<A2PluginLaunchRejection *> *combined = [self.rejections mutableCopy] ?: [NSMutableArray array];
    [combined addObjectsFromArray:rejections ?: @[]];
    return [[A2PluginMergedLaunch alloc] initWithPropertyArguments:self.propertyArguments
                                                      jvmArguments:self.jvmArguments
                                                      gameArguments:self.gameArguments
                                                         rejections:combined
                                                          byteCount:self.byteCount];
}

@end

@implementation A2PluginLaunchMerge

+ (NSSet<NSString *> *)hostPropertyNamesFromJVMArguments:(NSArray<NSString *> *)arguments {
    NSMutableSet<NSString *> *names = [NSMutableSet set];
    for (id item in arguments ?: @[]) {
        if (![item isKindOfClass:NSString.class]) continue;
        NSString *argument = (NSString *)item;
        if (![argument hasPrefix:@"-D"]) continue;
        NSRange equals = [argument rangeOfString:@"="];
        if (equals.location == NSNotFound || equals.location <= 2) continue;
        NSString *key = [argument substringWithRange:NSMakeRange(2, equals.location - 2)];
        if (key.length > 0) [names addObject:key];
    }
    return names;
}

+ (BOOL)isValidPropertyName:(NSString *)name {
    if (![name isKindOfClass:NSString.class]) return NO;
    if (name.length == 0 || name.length > 128) return NO;
    for (NSUInteger index = 0; index < name.length; index++) {
        unichar c = [name characterAtIndex:index];
        BOOL asciiAlpha = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
        BOOL asciiDigit = (c >= '0' && c <= '9');
        if (asciiAlpha || asciiDigit || c == '.' || c == '_' || c == '-') continue;
        return NO;
    }
    return YES;
}

+ (BOOL)isReservedPropertyName:(NSString *)name {
    if (![name isKindOfClass:NSString.class] || name.length == 0) return NO;
    NSString *lower = name.lowercaseString;
    static NSSet<NSString *> *exact = nil;
    static NSArray<NSString *> *prefixes = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exact = [NSSet setWithArray:@[
            @"java.class.path", @"java.home", @"java.library.path",
            @"java.version", @"java.vendor", @"java.vm.name",
            @"user.dir", @"user.home", @"user.name", @"user.language",
            @"file.encoding", @"sun.boot.library.path",
        ]];
        prefixes = @[
            @"java.", @"javax.", @"sun.", @"apple.", @"com.apple.",
            @"a2.", @"metallum.", @"org.lwjgl.", @"jna.",
            @"minecraft.api.", @"user.", @"os.",
        ];
    });
    if ([exact containsObject:lower]) return YES;
    for (NSString *prefix in prefixes) {
        if ([lower hasPrefix:prefix]) return YES;
    }
    return NO;
}

+ (BOOL)isProtectedGameArgument:(NSString *)argument {
    if (![argument isKindOfClass:NSString.class] || argument.length == 0) return NO;
    static NSSet<NSString *> *flags = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        flags = [NSSet setWithArray:@[
            @"--gamedir", @"--assetsdir", @"--version", @"--username", @"--uuid",
            @"--accesstoken", @"--assetindex", @"--userproperties",
        ]];
    });
    for (NSString *rawToken in [argument componentsSeparatedByCharactersInSet:
                                NSCharacterSet.whitespaceAndNewlineCharacterSet]) {
        NSString *token = rawToken.lowercaseString;
        if (token.length == 0) continue;
        NSString *name = [token componentsSeparatedByString:@"="].firstObject ?: @"";
        if ([flags containsObject:name]) return YES;
    }
    return NO;
}

+ (NSArray<NSString *> *)jvmArgumentsByInjecting:(A2PluginMergedLaunch *)merged
                                        intoHost:(NSArray<NSString *> *)host
                                         enabled:(BOOL)enabled {
    NSArray<NSString *> *base = host ?: @[];
    if (!enabled || merged == nil) return base;
    NSMutableArray<NSString *> *result = [base mutableCopy] ?: [NSMutableArray array];
    [result addObjectsFromArray:merged.propertyOptionStrings];
    [result addObjectsFromArray:merged.jvmOptionStrings];
    return result;
}

+ (NSArray<NSString *> *)programArgumentsByInjecting:(A2PluginMergedLaunch *)merged
                                             intoHost:(NSArray<NSString *> *)host
                                              enabled:(BOOL)enabled {
    NSArray<NSString *> *base = host ?: @[];
    if (!enabled || merged == nil) return base;
    NSMutableArray<NSString *> *result = [base mutableCopy] ?: [NSMutableArray array];
    [result addObjectsFromArray:merged.gameArgumentStrings];
    return result;
}

#pragma mark - 合并

+ (A2PluginLaunchRejection *)rejectionWithPluginId:(NSString *)pluginId
                                              kind:(A2PluginLaunchArgumentKind)kind
                                              code:(NSString *)code
                                             value:(NSString *)value
                                            reason:(NSString *)reason {
    A2PluginLaunchRejection *rejection = [A2PluginLaunchRejection new];
    rejection.pluginId = pluginId ?: @"";
    rejection.kind = kind;
    rejection.code = code ?: @"";
    rejection.value = value ?: @"";
    rejection.reason = reason ?: @"";
    return rejection;
}

+ (A2PluginLaunchArgument *)argumentWithPluginId:(NSString *)pluginId
                                            kind:(A2PluginLaunchArgumentKind)kind
                                             key:(NSString *)key
                                           value:(NSString *)value {
    A2PluginLaunchArgument *item = [A2PluginLaunchArgument new];
    item.pluginId = pluginId ?: @"";
    item.kind = kind;
    item.key = key ?: @"";
    item.value = value ?: @"";
    return item;
}

+ (A2PluginMergedLaunch *)mergeStates:(NSArray<NSDictionary<NSString *, id> *> *)states
                    hostPropertyNames:(NSSet<NSString *> *)hostPropertyNames
                     hostJVMArguments:(NSArray<NSString *> *)hostJVMArguments
                    hostGameArguments:(NSArray<NSString *> *)hostGameArguments {
    (void)hostGameArguments;   // 游戏参数没有「同名覆盖」概念；保留参数是为了调用点口径统一。

    NSMutableArray<A2PluginLaunchArgument *> *properties = [NSMutableArray array];
    NSMutableArray<A2PluginLaunchArgument *> *jvmArguments = [NSMutableArray array];
    NSMutableArray<A2PluginLaunchArgument *> *gameArguments = [NSMutableArray array];
    NSMutableArray<A2PluginLaunchRejection *> *rejections = [NSMutableArray array];

    NSMutableSet<NSString *> *hostNames = [NSMutableSet setWithSet:hostPropertyNames ?: [NSSet set]];
    [hostNames unionSet:[self hostPropertyNamesFromJVMArguments:hostJVMArguments]];
    NSMutableSet<NSString *> *seenPropertyKeys = [hostNames mutableCopy];

    // ★稳定排序★：pluginId 字典序；同 id 按输入顺序（数组下标兜底）。
    NSMutableArray<NSDictionary *> *ordered = [NSMutableArray array];
    [states ?: @[] enumerateObjectsUsingBlock:^(NSDictionary<NSString *, id> *state, NSUInteger index, BOOL *stop) {
        (void)stop;
        if (![state isKindOfClass:NSDictionary.class]) return;
        id pluginId = state[@"pluginId"];
        [ordered addObject:@{
            @"state": state,
            @"index": @(index),
            @"pluginId": [pluginId isKindOfClass:NSString.class] ? pluginId : @"",
        }];
    }];
    [ordered sortUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        NSComparisonResult byId = [left[@"pluginId"] compare:right[@"pluginId"]];
        if (byId != NSOrderedSame) return byId;
        return [left[@"index"] compare:right[@"index"]];
    }];

    NSUInteger totalCount = 0;
    NSUInteger totalBytes = 0;
    NSUInteger mergedGameBytes = 0;
    BOOL batchExceeded = NO;
    NSString *batchPluginId = nil;

    for (NSDictionary *wrapper in ordered) {
        if (batchExceeded) break;
        NSDictionary *state = wrapper[@"state"];
        NSString *pluginId = wrapper[@"pluginId"];
        if (pluginId.length == 0) {
            [rejections addObject:[self rejectionWithPluginId:@""
                                                        kind:A2PluginLaunchArgumentKindProperty
                                                        code:@"E_PLUGIN_ID"
                                                       value:@""
                                                      reason:@"启动参数快照缺 pluginId"]];
            continue;
        }

        id propertiesValue = state[@"properties"];
        id jvmValue = state[@"jvmArgs"];
        id gameValue = state[@"gameArgs"];
        if (propertiesValue != nil && ![propertiesValue isKindOfClass:NSDictionary.class]) {
            [rejections addObject:[self rejectionWithPluginId:pluginId
                                                        kind:A2PluginLaunchArgumentKindProperty
                                                        code:@"E_STATE_FORMAT"
                                                       value:@""
                                                      reason:@"properties 不是对象"]];
            propertiesValue = nil;
        }
        if (jvmValue != nil && !A2PluginLaunchIsArrayOfStrings(jvmValue)) {
            [rejections addObject:[self rejectionWithPluginId:pluginId
                                                        kind:A2PluginLaunchArgumentKindJVM
                                                        code:@"E_STATE_FORMAT"
                                                       value:@""
                                                      reason:@"jvmArgs 不是字符串数组"]];
            jvmValue = nil;
        }
        if (gameValue != nil && !A2PluginLaunchIsArrayOfStrings(gameValue)) {
            [rejections addObject:[self rejectionWithPluginId:pluginId
                                                        kind:A2PluginLaunchArgumentKindGame
                                                        code:@"E_STATE_FORMAT"
                                                       value:@""
                                                      reason:@"gameArgs 不是字符串数组"]];
            gameValue = nil;
        }

        // ---- properties：按 key 字典序，先到先得 ----
        NSDictionary *propertyDict = propertiesValue ?: @{};
        NSArray<NSString *> *propertyKeys = [propertyDict.allKeys sortedArrayUsingSelector:@selector(compare:)];
        NSUInteger pluginPropertyBytes = 0;
        NSUInteger pluginPropertyCount = 0;
        for (NSString *key in propertyKeys) {
            id rawValue = propertyDict[key];
            NSString *value = [rawValue isKindOfClass:NSString.class] ? rawValue : nil;
            if (value == nil) {
                [rejections addObject:[self rejectionWithPluginId:pluginId
                                                            kind:A2PluginLaunchArgumentKindProperty
                                                            code:@"E_INVALID_PROPERTY"
                                                           value:key ?: @""
                                                          reason:@"属性值不是字符串"]];
                continue;
            }
            if (![self isValidPropertyName:key]) {
                [rejections addObject:[self rejectionWithPluginId:pluginId
                                                            kind:A2PluginLaunchArgumentKindProperty
                                                            code:@"E_INVALID_PROPERTY"
                                                           value:key ?: @""
                                                          reason:@"属性名不合法（只允许 ASCII [A-Za-z0-9._-]，1～128）"]];
                continue;
            }
            if ([self isReservedPropertyName:key]) {
                [rejections addObject:[self rejectionWithPluginId:pluginId
                                                            kind:A2PluginLaunchArgumentKindProperty
                                                            code:@"E_RESERVED_PROPERTY"
                                                           value:key
                                                          reason:@"宿主保留属性名，插件不能写"]];
                continue;
            }
            NSUInteger valueBytes = A2PluginLaunchBytes(value);
            if (valueBytes > kA2PluginLaunchPropertyValueMaxBytes ||
                A2PluginLaunchHasNewlineOrNUL(value)) {
                [rejections addObject:[self rejectionWithPluginId:pluginId
                                                            kind:A2PluginLaunchArgumentKindProperty
                                                            code:@"E_INVALID_PROPERTY"
                                                           value:key
                                                          reason:@"属性值超过 2 KB 或含换行 / NUL"]];
                continue;
            }
            if (pluginPropertyCount >= kA2PluginLaunchPropertyPerPluginMaxCount ||
                pluginPropertyBytes + A2PluginLaunchBytes(key) + valueBytes >
                    kA2PluginLaunchPropertyPerPluginMaxBytes) {
                [rejections addObject:[self rejectionWithPluginId:pluginId
                                                            kind:A2PluginLaunchArgumentKindProperty
                                                            code:@"E_PLUGIN_BUDGET"
                                                           value:key
                                                          reason:@"插件级属性超过 64 条 / 16 KB"]];
                continue;
            }
            if ([hostNames containsObject:key]) {
                [rejections addObject:[self rejectionWithPluginId:pluginId
                                                            kind:A2PluginLaunchArgumentKindProperty
                                                            code:@"E_HOST_DUPLICATE"
                                                           value:key
                                                          reason:@"宿主已有同名属性（host 优先）"]];
                continue;
            }
            if ([seenPropertyKeys containsObject:key]) {
                [rejections addObject:[self rejectionWithPluginId:pluginId
                                                            kind:A2PluginLaunchArgumentKindProperty
                                                            code:@"E_DUPLICATE_PROPERTY"
                                                           value:key
                                                          reason:@"前一个插件已写同名属性（先到先得）"]];
                continue;
            }
            NSUInteger itemBytes = A2PluginLaunchBytes(key) + valueBytes;
            if (totalCount + 1 > kA2PluginLaunchMergedMaxCount ||
                totalBytes + itemBytes > kA2PluginLaunchMergedMaxBytes) {
                batchExceeded = YES;
                batchPluginId = pluginId;
                break;
            }
            [properties addObject:[self argumentWithPluginId:pluginId
                                                        kind:A2PluginLaunchArgumentKindProperty
                                                         key:key
                                                       value:value]];
            [seenPropertyKeys addObject:key];
            pluginPropertyBytes += itemBytes;
            pluginPropertyCount += 1;
            totalCount += 1;
            totalBytes += itemBytes;
        }
        if (batchExceeded) break;

        // ---- JVM 参数：P3c-2 只接受 -Dname=value ----
        NSArray<NSString *> *jvmList = jvmValue ?: @[];
        if (jvmList.count > kA2PluginLaunchJVMArgsPerPluginMaxCount) {
            [rejections addObject:[self rejectionWithPluginId:pluginId
                                                        kind:A2PluginLaunchArgumentKindJVM
                                                        code:@"E_PLUGIN_BUDGET"
                                                       value:@""
                                                      reason:@"插件级 JVM 参数超过 64 条"]];
            jvmList = [jvmList subarrayWithRange:NSMakeRange(0, kA2PluginLaunchJVMArgsPerPluginMaxCount)];
        }
        for (NSString *argument in jvmList) {
            NSString *value = argument ?: @"";
            if (value.length == 0 || A2PluginLaunchBytes(value) > kA2PluginLaunchJVMArgMaxBytes ||
                A2PluginLaunchHasNewlineOrNUL(value)) {
                [rejections addObject:[self rejectionWithPluginId:pluginId
                                                            kind:A2PluginLaunchArgumentKindJVM
                                                            code:@"E_INVALID_JVM_ARG"
                                                           value:value
                                                          reason:@"JVM 参数为空、超过 2 KB 或含换行 / NUL"]];
                continue;
            }
            NSString *lower = value.lowercaseString;
            if (![value hasPrefix:@"-D"]) {
                NSString *code = @"E_JVM_FORM";
                NSString *reason = @"P3c-2 只允许 -Dname=value 形式；其它 flag 需 P3c-3 的独立权限";
                if ([lower hasPrefix:@"-xmx"] || [lower hasPrefix:@"-xms"] ||
                    [lower hasPrefix:@"-xss"] || [lower hasPrefix:@"-xx:"]) {
                    code = @"E_PROTECTED_MEMORY";
                    reason = @"内存参数由宿主统一计算，插件不能写";
                } else if ([lower rangeOfString:@"-javaagent"].location != NSNotFound ||
                           [lower rangeOfString:@"-agentlib"].location != NSNotFound ||
                           [lower rangeOfString:@"-agentpath"].location != NSNotFound ||
                           [lower rangeOfString:@"-xrunjdwp"].location != NSNotFound) {
                    code = @"E_AGENT";
                    reason = @"agent / 调试参数在 P3c-2 不允许";
                } else if ([lower isEqualToString:@"-cp"] ||
                           [lower hasPrefix:@"-cp "] ||
                           [lower isEqualToString:@"-classpath"] ||
                           [lower hasPrefix:@"-classpath "] ||
                           [lower isEqualToString:@"--class-path"] ||
                           [lower hasPrefix:@"--class-path "]) {
                    code = @"E_CLASSPATH";
                    reason = @"classpath 参数在 P3c-2 不允许";
                }
                [rejections addObject:[self rejectionWithPluginId:pluginId
                                                            kind:A2PluginLaunchArgumentKindJVM
                                                            code:code
                                                           value:value
                                                          reason:reason]];
                continue;
            }
            NSRange equals = [value rangeOfString:@"="];
            if (equals.location == NSNotFound || equals.location <= 2) {
                [rejections addObject:[self rejectionWithPluginId:pluginId
                                                            kind:A2PluginLaunchArgumentKindJVM
                                                            code:@"E_JVM_FORM"
                                                           value:value
                                                          reason:@"-D 参数必须是 -Dname=value"]];
                continue;
            }
            NSString *key = [value substringWithRange:NSMakeRange(2, equals.location - 2)];
            NSString *propertyValue = [value substringFromIndex:equals.location + 1];
            if (![self isValidPropertyName:key] || [self isReservedPropertyName:key]) {
                [rejections addObject:[self rejectionWithPluginId:pluginId
                                                            kind:A2PluginLaunchArgumentKindJVM
                                                            code:@"E_RESERVED_PROPERTY"
                                                           value:key
                                                          reason:@"-D 键不合法或属于宿主保留命名空间"]];
                continue;
            }
            if ([seenPropertyKeys containsObject:key]) {
                [rejections addObject:[self rejectionWithPluginId:pluginId
                                                            kind:A2PluginLaunchArgumentKindJVM
                                                            code:@"E_DUPLICATE_JVM"
                                                           value:key
                                                          reason:@"同名 -D 键已存在（host 或前一个插件，先到先得）"]];
                continue;
            }
            NSString *canonical = [NSString stringWithFormat:@"-D%@=%@", key, propertyValue];
            if (A2PluginLaunchBytes(canonical) > kA2PluginLaunchJVMArgMaxBytes) {
                [rejections addObject:[self rejectionWithPluginId:pluginId
                                                            kind:A2PluginLaunchArgumentKindJVM
                                                            code:@"E_INVALID_JVM_ARG"
                                                           value:key
                                                          reason:@"-D 参数规范化后超过 2 KB"]];
                continue;
            }
            NSUInteger itemBytes = A2PluginLaunchBytes(canonical);
            if (totalCount + 1 > kA2PluginLaunchMergedMaxCount ||
                totalBytes + itemBytes > kA2PluginLaunchMergedMaxBytes) {
                batchExceeded = YES;
                batchPluginId = pluginId;
                break;
            }
            [jvmArguments addObject:[self argumentWithPluginId:pluginId
                                                          kind:A2PluginLaunchArgumentKindJVM
                                                           key:key
                                                         value:canonical]];
            [seenPropertyKeys addObject:key];
            totalCount += 1;
            totalBytes += itemBytes;
        }
        if (batchExceeded) break;

        // ---- 游戏参数：追加，受保护 flag 拒绝 ----
        NSArray<NSString *> *gameList = gameValue ?: @[];
        if (gameList.count > kA2PluginLaunchGameArgsPerPluginMaxCount) {
            [rejections addObject:[self rejectionWithPluginId:pluginId
                                                        kind:A2PluginLaunchArgumentKindGame
                                                        code:@"E_PLUGIN_BUDGET"
                                                       value:@""
                                                      reason:@"插件级游戏参数超过 32 条"]];
            gameList = [gameList subarrayWithRange:NSMakeRange(0, kA2PluginLaunchGameArgsPerPluginMaxCount)];
        }
        for (NSString *argument in gameList) {
            NSString *value = argument ?: @"";
            if (value.length == 0 || A2PluginLaunchBytes(value) > kA2PluginLaunchGameArgMaxBytes ||
                A2PluginLaunchHasNewlineOrNUL(value)) {
                [rejections addObject:[self rejectionWithPluginId:pluginId
                                                            kind:A2PluginLaunchArgumentKindGame
                                                            code:@"E_INVALID_GAME_ARG"
                                                           value:value
                                                          reason:@"游戏参数为空、超过 1 KB 或含换行 / NUL"]];
                continue;
            }
            if ([self isProtectedGameArgument:value]) {
                [rejections addObject:[self rejectionWithPluginId:pluginId
                                                            kind:A2PluginLaunchArgumentKindGame
                                                            code:@"E_PROTECTED_GAME_ARG"
                                                           value:value
                                                          reason:@"受保护的游戏参数（账号 / 目录 / 版本）不允许插件写"]];
                continue;
            }
            NSUInteger itemBytes = A2PluginLaunchBytes(value);
            if (mergedGameBytes + itemBytes > kA2PluginLaunchGameMergedMaxBytes) {
                [rejections addObject:[self rejectionWithPluginId:pluginId
                                                            kind:A2PluginLaunchArgumentKindGame
                                                            code:@"E_GAME_BUDGET"
                                                           value:value
                                                          reason:@"合并后游戏参数超过 8 KB"]];
                continue;
            }
            if (totalCount + 1 > kA2PluginLaunchMergedMaxCount ||
                totalBytes + itemBytes > kA2PluginLaunchMergedMaxBytes) {
                batchExceeded = YES;
                batchPluginId = pluginId;
                break;
            }
            [gameArguments addObject:[self argumentWithPluginId:pluginId
                                                          kind:A2PluginLaunchArgumentKindGame
                                                           key:@""
                                                         value:value]];
            mergedGameBytes += itemBytes;
            totalCount += 1;
            totalBytes += itemBytes;
        }
        if (batchExceeded) break;
    }

    if (batchExceeded) {
        // 文档口径：合并后总量（32 KB / 128 条）超限 ⇒ 拒绝整批，一条都不注入。
        [properties removeAllObjects];
        [jvmArguments removeAllObjects];
        [gameArguments removeAllObjects];
        totalBytes = 0;
        totalCount = 0;
        [rejections addObject:[self rejectionWithPluginId:batchPluginId ?: @""
                                                    kind:A2PluginLaunchArgumentKindProperty
                                                    code:@"E_BATCH_LIMIT"
                                                   value:@""
                                                  reason:@"合并后所有插件参数超过 32 KB / 128 条，整批拒绝"]];
    }

    return [[A2PluginMergedLaunch alloc] initWithPropertyArguments:properties
                                                      jvmArguments:jvmArguments
                                                      gameArguments:gameArguments
                                                         rejections:rejections
                                                          byteCount:totalBytes];
}

@end
