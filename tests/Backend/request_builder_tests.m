//
//  request_builder_tests.m
//  Air2 —— tests/Backend：Pojav 参数模板展开单测
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  测什么：Air2/Player/Jvm/A2BackendRequestBuilder.m
//    · 顺序稳定（字典序）
//    · 占位符全替换
//    · 未解析占位符 ⇒ 失败（不是"凑合跑"）
//    · 空 key / 空模板 / 花括号但非占位符
//
//  为什么值得测：这两条都是"看起来没问题、坏起来很难查"的类型。
//  顺序不稳 ⇒ 黄金串测试间歇性红 ⇒ 被人关掉；
//  占位符未解析 ⇒ 命令行里出现 `-Dpojav.home={DATA_HOME}`，进程照跑，
//  直到 Phase 5 才发现"游戏目录是空的"。
//
//  运行：python3 tests/Backend/run_backend_tests.py   （需 macOS + clang）
//

#import <Foundation/Foundation.h>

#import "A2BackendRequestBuilder.h"

static int gPass = 0;
static int gFail = 0;

static void ok(BOOL cond, NSString *what) {
    if (cond) {
        gPass++;
        printf("PASS  %s\n", what.UTF8String);
    } else {
        gFail++;
        printf("FAIL  %s\n", what.UTF8String);
    }
}

// ---------------------------------------------------------------------------
// 1. pojavTemplate 的真实内容（黄金串）
// ---------------------------------------------------------------------------

static void TestDefaultTemplate(void) {
    printf("\n-- 1. pojavTemplate --\n");
    NSDictionary *tpl = [A2BackendRequestBuilder pojavTemplate];
    ok(tpl[@"pojav.home"] != nil, @"声明了 pojav.home");
    ok(tpl[@"pojav.gamedir"] != nil, @"声明了 pojav.gamedir");

    NSError *err = nil;
    NSArray<NSString *> *out = [A2BackendRequestBuilder jvmArgumentsWithTemplate:tpl
                                                                   placeholders:@{ @"DATA_HOME": @"/var/data",
                                                                                   @"GAME_DIR": @"/var/games/inst1" }
                                                                          error:&err];
    NSArray<NSString *> *expected = @[
        @"-Dpojav.gamedir=/var/games/inst1",
        @"-Dpojav.home=/var/data",
    ];
    ok([out isEqualToArray:expected], @"展开结果与黄金串一致（且按 key 字典序）");
    if (![out isEqualToArray:expected]) printf("  实际: %s\n", out.description.UTF8String);
    ok(err == nil, @"无 error");
}

// ---------------------------------------------------------------------------
// 2. 顺序稳定：多次展开结果必须完全一致
// ---------------------------------------------------------------------------

static void TestOrderStability(void) {
    printf("\n-- 2. 顺序稳定 --\n");
    NSMutableDictionary *tpl = [NSMutableDictionary dictionary];
    for (int i = 0; i < 40; i++) {
        tpl[[NSString stringWithFormat:@"key.%02d", i]] = [NSString stringWithFormat:@"v%d", i];
    }
    NSArray<NSString *> *first = [A2BackendRequestBuilder jvmArgumentsWithTemplate:tpl
                                                                      placeholders:@{}
                                                                             error:NULL];
    BOOL stable = YES;
    for (int round = 0; round < 20; round++) {
        NSArray<NSString *> *again = [A2BackendRequestBuilder jvmArgumentsWithTemplate:tpl
                                                                         placeholders:@{}
                                                                                error:NULL];
        if (![again isEqualToArray:first]) { stable = NO; break; }
    }
    ok(stable, @"40 项模板连续 20 次展开结果完全一致");

    // 同一批 key 用不同插入顺序构造，结果也必须一样（这才是"稳定"的真正含义）
    NSMutableDictionary *shuffled = [NSMutableDictionary dictionary];
    for (int i = 39; i >= 0; i--) {
        shuffled[[NSString stringWithFormat:@"key.%02d", i]] = [NSString stringWithFormat:@"v%d", i];
    }
    NSArray<NSString *> *reordered = [A2BackendRequestBuilder jvmArgumentsWithTemplate:shuffled
                                                                          placeholders:@{}
                                                                                 error:NULL];
    ok([reordered isEqualToArray:first], @"插入顺序不同 ⇒ 结果仍相同（按字典序，不按插入序）");
}

// ---------------------------------------------------------------------------
// 3. 未解析占位符 ⇒ 失败
// ---------------------------------------------------------------------------

static void TestUnresolvedPlaceholder(void) {
    printf("\n-- 3. 未解析占位符 --\n");
    NSError *err = nil;
    NSArray<NSString *> *out = [A2BackendRequestBuilder jvmArgumentsWithTemplate:@{ @"pojav.home": @"{DATA_HOME}" }
                                                                   placeholders:@{}
                                                                          error:&err];
    ok(out == nil, @"没给占位符 ⇒ 返回 nil");
    ok(err.code == A2BackendRequestBuilderErrorUnresolvedPlaceholder, @"error.code 是 UnresolvedPlaceholder");

    // 部分替换：一个给了、一个没给，仍然失败（不能"能填几个填几个"）
    err = nil;
    out = [A2BackendRequestBuilder jvmArgumentsWithTemplate:@{ @"a": @"{A}", @"b": @"{B}" }
                                               placeholders:@{ @"A": @"/x" }
                                                      error:&err];
    ok(out == nil && err.code == A2BackendRequestBuilderErrorUnresolvedPlaceholder,
       @"部分未解析仍失败");

    // 占位符出现在值中间也要替换
    err = nil;
    out = [A2BackendRequestBuilder jvmArgumentsWithTemplate:@{ @"p": @"pre-{X}-post" }
                                               placeholders:@{ @"X": @"mid" }
                                                      error:&err];
    ok([out isEqualToArray:(@[ @"-Dp=pre-mid-post" ])], @"值中间的占位符也被替换");
}

// ---------------------------------------------------------------------------
// 4. 花括号但不是占位符 ⇒ 照常通过
// ---------------------------------------------------------------------------

static void TestNonPlaceholderBraces(void) {
    printf("\n-- 4. 花括号但非占位符 --\n");
    NSError *err = nil;
    // 小写、空、无闭合 —— 都不该被当成占位符，否则任何带 JSON 的 -D 都会被误杀
    NSArray<NSString *> *out = [A2BackendRequestBuilder jvmArgumentsWithTemplate:@{ @"json": @"{\"k\":1}" }
                                                                   placeholders:@{}
                                                                          error:&err];
    ok(err == nil && out.count == 1, @"小写/JSON 花括号不误判");

    err = nil;
    out = [A2BackendRequestBuilder jvmArgumentsWithTemplate:@{ @"empty": @"{}" }
                                              placeholders:@{}
                                                     error:&err];
    ok(err == nil && out.count == 1, @"空花括号不误判");

    err = nil;
    out = [A2BackendRequestBuilder jvmArgumentsWithTemplate:@{ @"open": @"{UNCLOSED" }
                                              placeholders:@{}
                                                     error:&err];
    ok(err == nil && out.count == 1, @"未闭合的大写串不误判");
}

// ---------------------------------------------------------------------------
// 5. 边界：空模板 / 空 key
// ---------------------------------------------------------------------------

static void TestEdgeCases(void) {
    printf("\n-- 5. 边界 --\n");
    NSError *err = nil;
    NSArray<NSString *> *empty = [A2BackendRequestBuilder jvmArgumentsWithTemplate:@{}
                                                                      placeholders:@{}
                                                                             error:&err];
    ok(empty != nil && empty.count == 0, @"空模板 ⇒ @[]（合法，不是失败）");
    ok(err == nil, @"空模板无 error");

    err = nil;
    NSArray<NSString *> *badKey = [A2BackendRequestBuilder jvmArgumentsWithTemplate:@{ @"": @"v" }
                                                                      placeholders:@{}
                                                                             error:&err];
    ok(badKey == nil && err.code == A2BackendRequestBuilderErrorEmptyKey, @"空 key ⇒ EmptyKey");

    // 同名占位符出现两次都要换
    err = nil;
    NSArray<NSString *> *twice = [A2BackendRequestBuilder jvmArgumentsWithTemplate:@{ @"x": @"{P}/{P}" }
                                                                    placeholders:@{ @"P": @"v" }
                                                                           error:&err];
    ok([twice isEqualToArray:(@[ @"-Dx=v/v" ])], @"重复占位符全部替换");
}

// ---------------------------------------------------------------------------

int main(void) {
    @autoreleasepool {
        printf("== A2BackendRequestBuilder 单测 ==\n");
        TestDefaultTemplate();
        TestOrderStability();
        TestUnresolvedPlaceholder();
        TestNonPlaceholderBraces();
        TestEdgeCases();
        printf("\n[summary] PASS=%d FAIL=%d\n", gPass, gFail);
        return gFail == 0 ? 0 : 1;
    }
}
