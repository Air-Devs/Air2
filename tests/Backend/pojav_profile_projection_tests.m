//
//  pojav_profile_projection_tests.m
//  Air2 —— tests/Backend：Pojav profile 投影的纯逻辑单测
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  测什么（★直接链接真实实现★）：
//    Air2/Player/Backends/Pojav/PojavProfileProjection.m
//
//  为什么值得测：上游 `PLProfiles` 的 `resolveKeyForCurrentProfile:` 有 100 处调用，
//  而它的取值优先级（profile → 设置 → 内置默认 → 偏好默认）只在**真机日志**里可见。
//  典型的失败形态是「设置里改了渲染器，启动时还是老渲染器」——不崩、不报错，
//  只能靠对比两版行为的差异去猜。投影把它变成「给定输入 ⇒ 断言输出」。
//
//  另外三条断言专门盯着**上游的坑**（不是我们编的，是读代码读出来的）：
//    · `javaVersion` 的 JRE 反推分支是死代码（valueDefaults 先命中 "0"）——
//      本类有意分歧，必须有一条测试证明"分歧是显式的"；
//    · `lwjglVersion` 的 26.x ⇒ 341（SDL3）判定用的是**主版本号**，别名会失效；
//    · `gameDir` 默认 "." 在 iOS 上是只读 app 目录，存档静默写失败。
//
//  运行：python3 tests/Backend/run_backend_tests.py   （需 macOS + clang）
//

#import <Foundation/Foundation.h>

#import "PojavProfileProjection.h"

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

static void eqInt(NSInteger actual, NSInteger expected, NSString *what) {
    if (actual != expected) {
        gFail++;
        printf("FAIL  %s\n        期望：%ld\n        实际：%ld\n",
               what.UTF8String, (long)expected, (long)actual);
    } else {
        gPass++;
        printf("PASS  %s\n", what.UTF8String);
    }
}

/// `warnings` / `errors` 里有没有包含某段文字。
static BOOL anyContains(NSArray<NSString *> *lines, NSString *needle) {
    for (NSString *line in lines) {
        if ([line containsString:needle]) return true;
    }
    return false;
}

static NSString *SourceName(PojavProfileProjection *p, NSString *key) {
    NSNumber *boxed = p.valueSources[key];
    if (boxed == nil) return @"(missing)";
    switch ((PojavProfileValueSource)boxed.integerValue) {
        case PojavProfileValueSourceNone:             return @"none";
        case PojavProfileValueSourceProfile:          return @"profile";
        case PojavProfileValueSourceJavaVersionDict:  return @"profile-dict";
        case PojavProfileValueSourceCaller:           return @"caller";
        case PojavProfileValueSourceSettings:         return @"settings";
        case PojavProfileValueSourceCatalog:          return @"catalog";
        case PojavProfileValueSourceBuiltinDefault:   return @"default";
    }
    return @"?";
}

/// 一个「什么都有」的基线，各个用例只改自己关心的一项。
static PojavProfileProjection *Full(NSString *versionID,
                                    NSDictionary<NSString *, id> *profileValues,
                                    NSInteger catalogJavaMajor) {
    return [PojavProfileProjection projectionWithInstanceName:@"1.20.1-forge"
                                                   versionID:versionID
                                                     gameDir:@"/A2T/game/1.20.1-forge"
                                                 accountName:@"Steve"
                                               profileValues:profileValues
                                            settingsRenderer:@"mobileglues"
                                            settingsJavaArgs:@"-Xmx2G"
                                          settingsGraphicsApi:@"default"
                                            catalogJavaMajor:catalogJavaMajor
                                                    serverIP:@"mc.example.com:25565"];
}

// ---------------------------------------------------------------------------
// 1. 版本主号提取：与上游 ame98_mcMajorFromVersionId 逐字一致（含它的取舍）
// ---------------------------------------------------------------------------

static void TestMcMajor(void) {
    eqInt([PojavProfileProjection mcMajorFromVersionID:@"26.2"], 26, @"26.2 ⇒ 26");
    eqInt([PojavProfileProjection mcMajorFromVersionID:@"26.3"], 26, @"26.3 ⇒ 26");
    eqInt([PojavProfileProjection mcMajorFromVersionID:@"26.2-forge"], 26,
          @"26.2-forge ⇒ 26（能穿过 -_ 边界）");
    eqInt([PojavProfileProjection mcMajorFromVersionID:@"26w14a"], 26,
          @"26w14a ⇒ 26（快照命名，w 也认）");

    eqInt([PojavProfileProjection mcMajorFromVersionID:@"1.12.2"], 1, @"1.12.2 ⇒ 1");
    eqInt([PojavProfileProjection mcMajorFromVersionID:@"1.7.10-forge"], 1,
          @"1.7.10-forge ⇒ 1（先命中 1.x 规则）");
    eqInt([PojavProfileProjection mcMajorFromVersionID:@"1.20.1"], 1, @"1.20.1 ⇒ 1");

    // 别名必须返回 0 —— 上游注释里承认过这个限制，并在调用处优先用 launchTarget[@"id"]。
    eqInt([PojavProfileProjection mcMajorFromVersionID:@"latest-release"], 0,
          @"latest-release ⇒ 0（别名提不出主版本）");
    eqInt([PojavProfileProjection mcMajorFromVersionID:@""], 0, @"空串 ⇒ 0");
    eqInt([PojavProfileProjection mcMajorFromVersionID:nil], 0, @"nil ⇒ 0");
}

// ---------------------------------------------------------------------------
// 2. LWJGL 版本：显式值优先，否则 26.x ⇒ 341（SDL3），其余 ⇒ 333
// ---------------------------------------------------------------------------

static void TestLwjgl(void) {
    eqStr([PojavProfileProjection lwjglVersionForProfileValue:@"333" mcVersionID:@"26.2"],
          @"333", @"★显式 333 不许被 26.x 覆盖★");
    eqStr([PojavProfileProjection lwjglVersionForProfileValue:@"341" mcVersionID:@"1.12.2"],
          @"341", @"显式 341 也原样保留");

    eqStr([PojavProfileProjection lwjglVersionForProfileValue:nil mcVersionID:@"26.2"],
          @"341", @"26.2 无显式值 ⇒ 341");
    eqStr([PojavProfileProjection lwjglVersionForProfileValue:@"auto" mcVersionID:@"26.3"],
          @"341", @"auto + 26.3 ⇒ 341");
    eqStr([PojavProfileProjection lwjglVersionForProfileValue:nil mcVersionID:@"1.20.1"],
          @"333", @"1.20.1 ⇒ 333");
    eqStr([PojavProfileProjection lwjglVersionForProfileValue:nil mcVersionID:@"1.7.10"],
          @"333", @"1.7.10 ⇒ 333（Java 8 老版本不能换 341）");
    eqStr([PojavProfileProjection lwjglVersionForProfileValue:nil mcVersionID:nil],
          @"333", @"版本都没有 ⇒ 保守取 333");
    eqStr([PojavProfileProjection lwjglVersionForProfileValue:@"野值" mcVersionID:@"26.2"],
          @"341", @"野值当没写，按版本推导（不崩）");
}

// ---------------------------------------------------------------------------
// 3. 完整输入：字典外形、JSON 合法性、每个键的来源
// ---------------------------------------------------------------------------

static void TestComplete(void) {
    PojavProfileProjection *p = Full(@"1.20.1", @{}, 17);

    ok(p.isUsable, @"完整输入 ⇒ usable");
    eqInt((NSInteger)p.errors.count, 0, @"完整输入 ⇒ 无 error");

    eqStr(p.selectedProfileName, @"1.20.1-forge", @"profile 名 = 实例名");
    eqStr(p.launcherProfiles[@"selectedProfile"], @"1.20.1-forge",
          @"launcher_profiles.selectedProfile 指向实例名");

    NSDictionary *profile = p.launcherProfiles[@"profiles"][@"1.20.1-forge"];
    ok(profile != nil, @"profiles 下有同名条目");
    eqStr(profile[@"lastVersionId"], @"1.20.1", @"lastVersionId 透传");
    eqStr(profile[@"gameDir"], @"/A2T/game/1.20.1-forge", @"gameDir 落到 profile");
    eqStr(profile[@"name"], @"Steve", @"name 用账号名（没有则用 profile 名）");
    eqStr(profile[@"serverIp"], @"mc.example.com:25565", @"serverIp 落到 profile");

    ok([NSJSONSerialization isValidJSONObject:p.launcherProfiles],
       @"★launcher_profiles 必须是合法 JSON★（否则上游 save 只打一行 NSLog 就丢掉）");

    // 来源：渲染器/参数/图形 API 走设置层，gameDir 走调用方
    eqStr(SourceName(p, @"renderer"), @"settings", @"renderer 来源 = settings");
    eqStr(SourceName(p, @"javaArgs"), @"settings", @"javaArgs 来源 = settings");
    eqStr(SourceName(p, @"graphicsApi"), @"settings", @"graphicsApi 来源 = settings");
    eqStr(SourceName(p, @"gameDir"), @"caller", @"gameDir 来源 = caller");
    eqStr(SourceName(p, @"lwjglVersion"), @"default", @"lwjgl 未显式指定 ⇒ default(auto)");

    eqStr(p.resolvedRenderer, @"mobileglues", @"渲染器取设置值");
    eqStr(p.resolvedJavaArgs, @"-Xmx2G", @"javaArgs 取设置值");
    eqStr(p.resolvedGraphicsApi, @"default", @"graphicsApi 取设置值");

    eqInt(p.mcMajor, 1, @"1.20.1 ⇒ mcMajor 1");
    eqStr(p.lwjglVersion, @"333", @"1.20.1 ⇒ LWJGL 333");
}

// ---------------------------------------------------------------------------
// 4. profile 层优先于设置层（这是"设置里改了没生效"的反向断言）
// ---------------------------------------------------------------------------

static void TestProfileWins(void) {
    PojavProfileProjection *p = Full(@"1.20.1",
                                      @{ @"renderer": @"metallum",
                                         @"javaArgs": @"-Xmx1G",
                                         @"graphicsApi": @"vulkan" },
                                      17);

    eqStr(p.resolvedRenderer, @"metallum", @"profile 的 renderer 覆盖设置");
    eqStr(SourceName(p, @"renderer"), @"profile", @"来源标成 profile（排障时要能区分）");
    eqStr(p.resolvedJavaArgs, @"-Xmx1G", @"profile 的 javaArgs 覆盖设置");
    eqStr(p.resolvedGraphicsApi, @"vulkan", @"profile 的 graphicsApi 覆盖设置");

    // 空串等于没写（上游 PLProfiles.m:74 判 length > 0）
    PojavProfileProjection *empty = Full(@"1.20.1", @{ @"renderer": @"" }, 17);
    eqStr(empty.resolvedRenderer, @"mobileglues", @"profile 里空串 ⇒ 回落设置层");
    eqStr(SourceName(empty, @"renderer"), @"settings", @"空串的来源是 settings");
}

// ---------------------------------------------------------------------------
// 5. javaVersion：三种形态 + 与上游的分歧
// ---------------------------------------------------------------------------

static void TestJavaVersion(void) {
    // (a) 字符串
    PojavProfileProjection *a = Full(@"1.20.1", @{ @"javaVersion": @"8" }, 17);
    eqStr(a.resolvedJavaVersion, @"8", @"profile 字符串 javaVersion 优先");
    eqStr(SourceName(a, @"javaVersion"), @"profile", @"来源 = profile");

    // (b) Mojang 规范的字典形态
    PojavProfileProjection *b = Full(@"26.2",
        @{ @"javaVersion": @{ @"component": @"java-runtime-gamma", @"majorVersion": @21 } }, 25);
    eqStr(b.resolvedJavaVersion, @"21", @"★profile 的 {majorVersion} 能取出来★");
    eqStr(SourceName(b, @"javaVersion"), @"profile-dict", @"来源 = profile-dict");

    // (c) 没写 ⇒ 用 JRE 目录的结论（★这里是上游没有的行为★）
    PojavProfileProjection *c = Full(@"1.12.2", @{}, 8);
    eqStr(c.resolvedJavaVersion, @"8", @"profile 未写 ⇒ 用 JRE 目录的 Java 8");
    eqStr(SourceName(c, @"javaVersion"), @"catalog", @"来源 = catalog");
    ok(anyContains(c.warnings, @"死代码"),
       @"★必须有一条 warning 说明上游此处是死代码★（否则将来被当成随机差异）");
    eqStr(c.launcherProfiles[@"profiles"][@"1.20.1-forge"][@"javaVersion"], @"8",
          @"确定值要写进 profile，让上游 resolveKey 命中 profile 层");

    // (d) 连 JRE 目录都未知 ⇒ 退成 "0"，且不写进 profile（不伪造"显式指定"）
    PojavProfileProjection *d = Full(@"1.20.1", @{}, 0);
    eqStr(d.resolvedJavaVersion, @"0", @"都不知道 ⇒ 0（上游默认）");
    eqStr(SourceName(d, @"javaVersion"), @"default", @"来源 = default");
    ok(d.launcherProfiles[@"profiles"][@"1.20.1-forge"][@"javaVersion"] == nil,
       @"未知时不写 javaVersion，避免伪装成显式值");
    ok(anyContains(d.warnings, @"没有指定" ) || anyContains(d.warnings, @"未指定"),
       @"未知时要有 warning 提醒 minVersion 不会被覆盖");

    // (e) 字典但缺 majorVersion ⇒ 忽略 + warning
    PojavProfileProjection *e = Full(@"1.20.1", @{ @"javaVersion": @{ @"component": @"x" } }, 17);
    eqStr(e.resolvedJavaVersion, @"17", @"字典缺 majorVersion ⇒ 回落到 catalog");
    ok(anyContains(e.warnings, @"取不到 majorVersion"), @"并留下 warning");
}

// ---------------------------------------------------------------------------
// 6. 缺输入：error / warning 的分界线
// ---------------------------------------------------------------------------

static void TestMissingInputs(void) {
    PojavProfileProjection *noVersion =
        [PojavProfileProjection projectionWithInstanceName:@"x"
                                                 versionID:nil
                                                   gameDir:@"/tmp/g"
                                               accountName:nil
                                             profileValues:nil
                                          settingsRenderer:nil
                                          settingsJavaArgs:nil
                                        settingsGraphicsApi:nil
                                          catalogJavaMajor:0
                                                  serverIP:nil];
    ok(!noVersion.isUsable, @"★versionID 缺失 ⇒ 不可启动（不是猜 latest-release）★");
    ok(anyContains(noVersion.errors, @"versionID"), @"error 点名 versionID");
    ok(noVersion.launcherProfiles[@"profiles"][@"x"][@"lastVersionId"] == nil,
       @"没有版本时不许伪造 lastVersionId");

    // instanceName 缺失只降级（用 default），不阻塞
    PojavProfileProjection *noName =
        [PojavProfileProjection projectionWithInstanceName:@"  "
                                                 versionID:@"1.20.1"
                                                   gameDir:@"/tmp/g"
                                               accountName:nil
                                             profileValues:nil
                                          settingsRenderer:nil
                                          settingsJavaArgs:nil
                                        settingsGraphicsApi:nil
                                          catalogJavaMajor:17
                                                  serverIP:nil];
    ok(noName.isUsable, @"instanceName 缺失仍可启动");
    eqStr(noName.selectedProfileName, @"default", @"退成 default");
    ok(anyContains(noName.warnings, @"instanceName"), @"并留下 warning（多实例会互相覆盖）");

    // gameDir 缺失：warning 必须刺眼到能让人去查
    PojavProfileProjection *noDir = Full(@"1.20.1", @{}, 17);
    eqStr(noDir.resolvedGameDir, @"/A2T/game/1.20.1-forge", @"基线 gameDir 正常");

    PojavProfileProjection *noDir2 =
        [PojavProfileProjection projectionWithInstanceName:@"x"
                                                 versionID:@"1.20.1"
                                                   gameDir:nil
                                               accountName:nil
                                             profileValues:nil
                                          settingsRenderer:nil
                                          settingsJavaArgs:nil
                                        settingsGraphicsApi:nil
                                          catalogJavaMajor:17
                                                  serverIP:nil];
    eqStr(noDir2.resolvedGameDir, @".", @"gameDir 缺失 ⇒ 上游默认 \".\"");
    eqStr(SourceName(noDir2, @"gameDir"), @"default", @"来源 = default");
    ok(anyContains(noDir2.warnings, @"只读"), @"★warning 必须说明 iOS 上 \".\" 是只读目录★");

    // serverIp 空 ⇒ 不写键（等价上游返回 @"" 的"不进服"）
    PojavProfileProjection *noServer =
        [PojavProfileProjection projectionWithInstanceName:@"x"
                                                 versionID:@"1.20.1"
                                                   gameDir:@"/tmp/g"
                                               accountName:nil
                                             profileValues:nil
                                          settingsRenderer:nil
                                          settingsJavaArgs:nil
                                        settingsGraphicsApi:nil
                                          catalogJavaMajor:17
                                                  serverIP:@"   "];
    ok(noServer.launcherProfiles[@"profiles"][@"x"][@"serverIp"] == nil,
       @"空白 serverIp ⇒ 不写键");
}

// ---------------------------------------------------------------------------
// 7. 非法类型：进不了 JSON 的值必须被挡掉并说明
// ---------------------------------------------------------------------------

static void TestInvalidTypes(void) {
    NSDate *now = [NSDate dateWithTimeIntervalSince1970:0];
    NSDictionary *raw = @{ @"renderer": @"metallum", @"foo": now, @"bar": @(42) };
    PojavProfileProjection *p = Full(@"1.20.1", raw, 17);

    ok([NSJSONSerialization isValidJSONObject:p.launcherProfiles],
       @"含 NSDate/NSNumber 的 profile ⇒ 输出仍是合法 JSON");
    ok(p.selectedProfile[@"foo"] == nil, @"NSDate 值被丢弃");
    ok(p.selectedProfile[@"bar"] == nil, @"NSNumber 值被丢弃（profile 只存字符串）");
    eqStr(p.selectedProfile[@"renderer"], @"metallum", @"字符串值保留");
    ok(anyContains(p.warnings, @"foo"), @"warning 点名被丢弃的键");
    // ★不许写死 "NSDate"★：Foundation 大量类是类簇，`[NSDate dateWithTimeIntervalSince1970:]`
    //   拿到的是 `__NSTaggedDate`，字符串里根本没有 "NSDate" 这个子串 ——
    //   第一版就是这么红的（CI 上 88/89，唯一一条）。断言「带上实际类型」才对。
    NSString *dateClass = NSStringFromClass([now class]);
    ok(anyContains(p.warnings, dateClass),
       [NSString stringWithFormat:@"warning 带上实际类型（%@）", dateClass]);

    // 不修改调用方传入的字典
    eqInt((NSInteger)raw.count, 3, @"投影不修改入参字典");
}

// ---------------------------------------------------------------------------
// 8. 别名版本：主版本提不出时的行为必须显式
// ---------------------------------------------------------------------------

static void TestAliasVersion(void) {
    PojavProfileProjection *p = Full(@"latest-release", @{}, 17);
    eqInt(p.mcMajor, 0, @"别名 ⇒ mcMajor 0");
    eqStr(p.lwjglVersion, @"333", @"提不出主版本 ⇒ 保守 333");
    ok(anyContains(p.warnings, @"主版本"), @"★要有 warning 指向\"请传真实版本 ID\"★");
    ok(p.isUsable, @"别名不是 error（启动目标仍然有值）");
}

// ---------------------------------------------------------------------------
// 9. 幂等与判据行
// ---------------------------------------------------------------------------

static void TestIdempotentAndCriterionLine(void) {
    PojavProfileProjection *a = Full(@"26.2", @{ @"renderer": @"metallum" }, 25);
    PojavProfileProjection *b = Full(@"26.2", @{ @"renderer": @"metallum" }, 25);

    ok([a.launcherProfiles isEqualToDictionary:b.launcherProfiles],
       @"同样输入 ⇒ 同样字典（无隐藏状态）");
    eqInt((NSInteger)a.warnings.count, (NSInteger)b.warnings.count, @"warning 数也一致");

    NSString *line = a.criterionLine;
    ok([line hasPrefix:@"[POJAV-PROFILE]"], @"判据行有固定前缀");
    ok([line containsString:@"name=1.20.1-forge"], @"判据行带 profile 名");
    ok([line containsString:@"version=26.2"], @"判据行带版本");
    ok([line containsString:@"lwjgl=341"], @"判据行带 LWJGL 结论");
    ok([line containsString:@"java=25"], @"判据行带 Java 结论");
    ok([line containsString:@"src(javaVersion)=catalog"],
       @"★判据行带 javaVersion 的来源层★（这就是排障最需要的那一位）");
    ok([line containsString:@"usable=1"], @"判据行带可用性");
}

// ---------------------------------------------------------------------------

int main(void) {
    @autoreleasepool {
        printf("== PojavProfileProjection 单测 ==\n");

        printf("== 版本主号提取 ==\n");
        TestMcMajor();
        printf("== LWJGL 版本推导 ==\n");
        TestLwjgl();
        printf("== 完整输入 ==\n");
        TestComplete();
        printf("== profile 优先于设置 ==\n");
        TestProfileWins();
        printf("== javaVersion 三形态 ==\n");
        TestJavaVersion();
        printf("== 缺输入 ==\n");
        TestMissingInputs();
        printf("== 非法类型 ==\n");
        TestInvalidTypes();
        printf("== 别名版本 ==\n");
        TestAliasVersion();
        printf("== 幂等与判据行 ==\n");
        TestIdempotentAndCriterionLine();

        printf("\n合计：PASS %d / FAIL %d\n", gPass, gFail);
        return gFail == 0 ? 0 : 1;
    }
}
