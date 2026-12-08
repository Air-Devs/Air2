//
//  settings_value_tests.m
//  Air2 —— tests/Backend：config.json 值合法性判据的单测
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  测什么（★直接链接真实实现★）：
//    Air2/Core/Settings/A2SettingsValue.m
//
//  为什么放在 tests/Backend 而不是 tests/Core：
//    这是仓内**唯一**一个 Foundation-only、`clang` 就能编的 ObjC 测试运行器
//    （`tests/Backend/run_backend_tests.py`）。tests/Core 下都是 Python 侧的
//    纯逻辑测试，没有 ObjC 通道。与其为了「目录好看」再造一套 runner，
//    不如复用现有的一条，并在注释里写清原因。
//
//  为什么这件事值得测：
//    `A2Settings.saveStoreLocked` 的失败方式是
//      `dataWithJSONObject:` 返回 nil → `if (data)` 跳过写盘
//    —— 只要有一个值进不了 JSON，**整次保存都静默丢失**。
//    用户看到的是「改了设置，重启又变回去」，日志里一行都没有。
//    而上游 Pojav 的 `PLPreferences` 是万能对象 get/set，天然会塞 NSDate/NSData。
//    判据必须在写入入口处，且必须能被断言。
//

#import <Foundation/Foundation.h>
#import <math.h>

#import "A2SettingsValue.h"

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

static void eqStr(NSString *actual, NSString *expected, NSString *what) {
    BOOL same = (actual == nil && expected == nil) ||
                (actual != nil && expected != nil && [actual isEqualToString:expected]);
    if (!same) {
        gFail++;
        printf("FAIL  %s\n        期望：%s\n        实际：%s\n",
               what.UTF8String,
               expected ? expected.UTF8String : "(nil)",
               actual ? actual.UTF8String : "(nil)");
    } else {
        gPass++;
        printf("PASS  %s\n", what.UTF8String);
    }
}

/// 与系统判据对齐：`isValidJSONObject:` 只收「顶层是数组/字典」，
/// 所以两边都用 `@{@"v": value}` 包一层再比 —— 判据同源，不会随 Foundation 漂移。
static BOOL SystemSafe(id v) {
    if (v == nil) return YES;
    return [NSJSONSerialization isValidJSONObject:@{ @"v": v }];
}

// ---------------------------------------------------------------------------
// 1. 安全值：一个都不许误杀
// ---------------------------------------------------------------------------

static void TestSafeValues(void) {
    ok([A2SettingsValue isJSONSafe:@"x"], @"字符串安全");
    ok([A2SettingsValue isJSONSafe:@""], @"空串也安全（是合法 JSON 值）");
    ok([A2SettingsValue isJSONSafe:@1], @"整数安全");
    ok([A2SettingsValue isJSONSafe:@1.5], @"浮点安全");
    ok([A2SettingsValue isJSONSafe:@YES], @"布尔安全");
    ok([A2SettingsValue isJSONSafe:[NSNull null]], @"NSNull 安全（JSON null）");
    ok([A2SettingsValue isJSONSafe:@[]], @"空数组安全");
    ok([A2SettingsValue isJSONSafe:@{}], @"空字典安全");
    ok([A2SettingsValue isJSONSafe:nil], @"nil 安全（语义是删除键）");

    id nested = @{ @"renderer": @"metallum",
                   @"profiles": @[ @{ @"name": @"a", @"java": @17 },
                                   @{ @"name": @"b", @"flags": @[ @YES, [NSNull null] ] } ] };
    ok([A2SettingsValue isJSONSafe:nested], @"嵌套字典/数组安全");

    ok([A2SettingsValue firstUnsafePathInValue:nested] == nil, @"安全值没有路径");
}

// ---------------------------------------------------------------------------
// 2. 不安全值：一个都不许放过
// ---------------------------------------------------------------------------

static void TestUnsafeValues(void) {
    ok(![A2SettingsValue isJSONSafe:[NSDate date]], @"NSDate 不安全");
    ok(![A2SettingsValue isJSONSafe:[NSData data]], @"NSData 不安全");
    ok(![A2SettingsValue isJSONSafe:[NSSet set]], @"NSSet 不安全");
    ok(![A2SettingsValue isJSONSafe:[NSURL fileURLWithPath:@"/tmp"]], @"NSURL 不安全");

    // ★NaN/Inf 是最阴的一类★：它是 NSNumber，看着人畜无害，
    //   但 JSON 没有这两个值 —— 写进去就是整次保存丢失。
    ok(![A2SettingsValue isJSONSafe:@(NAN)], @"NaN 不安全");
    ok(![A2SettingsValue isJSONSafe:@(INFINITY)], @"+Inf 不安全");
    ok(![A2SettingsValue isJSONSafe:@(-INFINITY)], @"-Inf 不安全");

    // 深层藏一个也不行
    ok(![A2SettingsValue isJSONSafe:@[ @1, @[ @{ @"ok": @YES, @"bad": [NSDate date] } ] ]],
       @"嵌套深处的 NSDate 也不安全");
}

// ---------------------------------------------------------------------------
// 3. 路径定位：报错必须指到「哪一层」
// ---------------------------------------------------------------------------

static void TestPaths(void) {
    // ★不许写死类名★：Foundation 大量类是类簇，`[NSDate date]` 实际是
    //   `__NSTaggedDate`、`[NSData data]` 是 `__NSData`。上一轮 CI 就是这么红的
    //   （88/89，唯一一条）。这里一律用 NSStringFromClass 现取。
    NSString *datePath = [A2SettingsValue firstUnsafePathInValue:[NSDate date]];
    ok([datePath hasPrefix:@"v.<"] && [datePath hasSuffix:@">"],
       [NSString stringWithFormat:@"顶层日期 → %@", datePath]);

    NSString *dataClass = NSStringFromClass([[NSData data] class]);
    eqStr([A2SettingsValue firstUnsafePathInValue:@{ @"a": @{ @"b": [NSData data] } }],
          [NSString stringWithFormat:@"v.a.b.<%@>", dataClass],
          @"字典嵌套路径指到最内层");

    NSString *setClass = NSStringFromClass([[NSSet set] class]);
    eqStr([A2SettingsValue firstUnsafePathInValue:@[ @1, [NSSet set] ]],
          [NSString stringWithFormat:@"v.1.<%@>", setClass],
          @"数组下标路径指到具体元素");

    eqStr([A2SettingsValue firstUnsafePathInValue:@{ @"k": @[ @1, @(NAN) ] }],
          @"v.k.1", @"NaN 的路径指到具体下标（不带类名，它本身就是 NSNumber）");

    // 非字符串键：JSON 的对象键必须是字符串
    NSString *keyPath = [A2SettingsValue firstUnsafePathInValue:@{ @1: @"v" }];
    ok(keyPath != nil && [keyPath containsString:@"非字符串键"],
       @"数字键被判为不安全并说明原因");
}

// ---------------------------------------------------------------------------
// 4. 与系统判据逐例对齐（防止两套判据打架）
// ---------------------------------------------------------------------------

static void TestAgreesWithSystem(void) {
    // ★NaN / ±Inf 刻意不在样本里★：`isValidJSONObject:` 对它们的判定历史上
    // 各平台不一致，而 `dataWithJSONObject:` 一定失败。本类以「实际能否写盘」
    // 为准（更严），这条差异单独由 TestUnsafeValues 钉住，不混进一致性对比。
    NSArray *samples = @[
        @"x", @1, @YES, [NSNull null], @[], @{},
        @{ @"a": @[ @1, @"b" ] },
        [NSDate date], [NSData data], [NSSet set],
        @[ [NSDate date] ],
        @{ @"a": @{ @"b": [NSSet set] } },
    ];

    NSInteger mismatch = 0;
    for (id v in samples) {
        BOOL mine = [A2SettingsValue isJSONSafe:v];
        BOOL sys  = SystemSafe(v);
        if (mine != sys) {
            mismatch++;
            printf("      不一致：%@ → 本类 %d / 系统 %d\n",
                   NSStringFromClass([v class]), (int)mine, (int)sys);
        }
    }
    ok(mismatch == 0, @"12 个样本与 isValidJSONObject 判据完全一致");
}

// ---------------------------------------------------------------------------

int main(void) {
    @autoreleasepool {
        printf("== A2SettingsValue 单测 ==\n");

        printf("== 安全值 ==\n");
        TestSafeValues();
        printf("== 不安全值 ==\n");
        TestUnsafeValues();
        printf("== 路径定位 ==\n");
        TestPaths();
        printf("== 与系统判据对齐 ==\n");
        TestAgreesWithSystem();

        printf("\n合计：PASS %d / FAIL %d\n", gPass, gFail);
        return gFail == 0 ? 0 : 1;
    }
}
