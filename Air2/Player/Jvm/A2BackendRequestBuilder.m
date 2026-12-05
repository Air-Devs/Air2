//
//  A2BackendRequestBuilder.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2BackendRequestBuilder.h"

NSString *const A2BackendRequestBuilderErrorDomain = @"A2BackendRequestBuilderErrorDomain";

@implementation A2BackendRequestBuilder

+ (NSDictionary<NSString *, NSString *> *)pojavTemplate {
    // ★保守★：只放「Pojav 的 Java 入口类真的会去读」的 home 类属性。
    // 类加载器、渲染器库名这类等 Phase 3/5 有实际证据再加，避免现在写一份猜的集合
    // 被黄金串测试锁死（锁一个错的判据比不锁更糟）。
    return @{
        @"pojav.home":    @"{DATA_HOME}",
        @"pojav.gamedir": @"{GAME_DIR}",
    };
}

+ (nullable NSArray<NSString *> *)jvmArgumentsWithTemplate:(NSDictionary<NSString *, NSString *> *)template
                                              placeholders:(NSDictionary<NSString *, NSString *> *)placeholders
                                                     error:(NSError *_Nullable *_Nullable)error {
    if (template.count == 0) return @[];

    // 字典序而不是 allKeys 的遍历序：后者每次都"看起来一样"但没有任何保证，
    // 一旦哪天变成随机序，黄金串测试就会间歇性红 —— 那种红最难被当真。
    NSArray<NSString *> *keys = [template.allKeys sortedArrayUsingSelector:@selector(compare:)];

    NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:keys.count];
    for (NSString *key in keys) {
        if (key.length == 0) {
            if (error) {
                *error = [NSError errorWithDomain:A2BackendRequestBuilderErrorDomain
                                             code:A2BackendRequestBuilderErrorEmptyKey
                                         userInfo:@{NSLocalizedDescriptionKey:
                                                        @"模板里出现了空 key（会产出裸 `-D` 参数）"}];
            }
            return nil;
        }

        NSString *value = template[key];
        NSString *resolved = [self resolvePlaceholdersIn:value placeholders:placeholders];

        // ★未解析的占位符一律失败★：`-Dpojav.home={DATA_HOME}` 不会报错，只会在
        // Phase 5 表现为「游戏目录是空的」，那种 bug 的定位成本远高于这里返回 nil。
        if ([self containsPlaceholder:resolved]) {
            if (error) {
                *error = [NSError errorWithDomain:A2BackendRequestBuilderErrorDomain
                                             code:A2BackendRequestBuilderErrorUnresolvedPlaceholder
                                         userInfo:@{
                                             NSLocalizedDescriptionKey:
                                                 [NSString stringWithFormat:
                                                     @"占位符未解析：%@=%@（调用方没给这个占位符的值）",
                                                     key, resolved],
                                         }];
            }
            return nil;
        }

        [out addObject:[NSString stringWithFormat:@"-D%@=%@", key, resolved]];
    }
    return [out copy];
}

#pragma mark - 占位符

+ (NSString *)resolvePlaceholdersIn:(NSString *)value
                       placeholders:(NSDictionary<NSString *, NSString *> *)placeholders {
    if (value.length == 0 || placeholders.count == 0) return value;

    NSMutableString *out = [value mutableCopy];
    // 占位符集合很小（个位数），直接遍历即可；不用正则是因为 key 里可能有 `.`，
    // 拼进正则就得转义，反而更容易出错。
    for (NSString *name in placeholders) {
        NSString *token = [NSString stringWithFormat:@"{%@}", name];
        [out replaceOccurrencesOfString:token
                             withString:placeholders[name]
                                options:0
                                  range:NSMakeRange(0, out.length)];
    }
    return [out copy];
}

/// 结果里是否还残留 `{SOMETHING}` 形态的占位符。
/// 用「`{` + 大写字母/下划线 + `}`」判定，避免把 JVM 参数里合法的花括号
/// （比如某些 -D 值里的 JSON）当成未解析占位符。
+ (BOOL)containsPlaceholder:(NSString *)value {
    NSRange open = [value rangeOfString:@"{"];
    if (open.location == NSNotFound) return NO;

    NSUInteger i = open.location + 1;
    NSUInteger n = value.length;
    if (i >= n) return NO;

    NSUInteger nameStart = i;
    while (i < n) {
        unichar c = [value characterAtIndex:i];
        BOOL legal = (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
        if (!legal) break;
        i++;
    }
    if (i == nameStart) return NO;      // `{}` 或 `{abc` 之类，不算占位符
    if (i >= n) return NO;
    return [value characterAtIndex:i] == '}';
}

@end
