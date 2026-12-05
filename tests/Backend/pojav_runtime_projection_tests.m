//
//  pojav_runtime_projection_tests.m
//  Air2 —— tests/Backend：Pojav 路径/环境投影的纯逻辑单测
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  测什么（★直接链接真实实现，不是文本镜像★）：
//    Air2/Player/Backends/Pojav/PojavRuntimeProjection.m
//
//  为什么这层值得先做：
//    上游把 `getenv("POJAV_HOME")` 撒了 33 处、`AMETHYST_RENDERER` 28 处、
//    `POJAV_GAME_DIR` 12 处，每处各自 fallback。这套代码在真机上的验证方式是
//    「打日志 → 读 3600 行日志 → 猜哪一处 fallback 生效了」。而一旦投影把
//    「给定输入 ⇒ 环境字典」变成纯函数，这一整类问题就变成断言。
//
//    最典型的两个坑都来自上游注释里的实测记录，本测试逐条锁住：
//    · `POJAV_GAME_DIR` 曾被设成 `<POJAV_HOME>/instances/<实例>`，JVM 起来后
//      满屏 FileNotFoundException，而代码里一处报错都没有 —— 因为「有值」。
//    · `init_setupMultiDir()` 曾被声明但从未定义，于是 POJAV_HOME 恒为 NULL，
//      `-Duser.home` 拿到 "(null)"，崩了连栈都打不出。
//    两者都不是「崩」，是「静默地不对」，只能靠断言挡。
//
//  运行：python3 tests/Backend/run_backend_tests.py   （需 macOS + clang）
//

#import <Foundation/Foundation.h>

#import "PojavRuntimeProjection.h"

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
        printf("FAIL  %s（期望 %ld，实际 %ld）\n",
               what.UTF8String, (long)expected, (long)actual);
    } else {
        gPass++;
        printf("PASS  %s\n", what.UTF8String);
    }
}

// 固定假路径：不碰真文件系统，测试可重复。
static NSString *const kHome     = @"/A2T/Documents";
static NSString *const kGame     = @"/A2T/Documents/minecraft";
static NSString *const kGameAlt  = @"/A2T/Documents/gameDirs/pvp";   // 本仓多游戏目录
static NSString *const kJava25   = @"/A2T/runtime/java-25-openjdk";
static NSString *const kJava8    = @"/A2T/runtime/java-8-openjdk";

static PojavRuntimeProjection *Make(NSString *game, NSString *home, NSString *java,
                                    NSInteger major, NSString *renderer,
                                    NSString *instance, PojavRuntimeFlags flags) {
    return [PojavRuntimeProjection projectionWithGameDir:game
                                               pojavHome:home
                                                javaHome:java
                                               javaMajor:major
                                              rendererID:renderer
                                            instanceName:instance
                                                   flags:flags];
}

// ---------------------------------------------------------------------------
// 1. 完整输入：派生路径与环境字典逐项对齐
// ---------------------------------------------------------------------------
static void TestComplete(void) {
    PojavRuntimeProjection *p = Make(kGame, kHome, kJava25, 25, @"mobileglues",
                                     @"1.20.1", PojavRuntimeFlagNone);

    ok(p.isUsable, @"完整输入 ⇒ usable");
    eqInt((NSInteger)p.errors.count, 0, @"完整输入 ⇒ 无 error");
    ok(p.warnings.count == 0,
       [NSString stringWithFormat:@"完整输入 ⇒ 无 warning（实际 %lu 条）",
        (unsigned long)p.warnings.count]);

    eqStr(p.instanceRoot, @"/A2T/Documents/instances/1.20.1", @"instanceRoot 拼法");
    eqStr(p.instanceLogsDir, @"/A2T/Documents/instances/1.20.1/logs", @"instanceLogsDir 拼法");
    eqStr(p.instanceMGDir, @"/A2T/Documents/instances/1.20.1/MG", @"MG_DIR_PATH 按实例隔离");
    eqStr(p.latestLogPath, @"/A2T/Documents/latestlog.txt", @"latestLogPath 拼法");

    NSDictionary *env = p.environmentVariables;
    eqInt((NSInteger)env.count, 4, @"完整输入 ⇒ 环境恰好 4 个键");
    eqStr(env[@"POJAV_HOME"], kHome, @"POJAV_HOME");
    eqStr(env[@"POJAV_GAME_DIR"], kGame, @"POJAV_GAME_DIR");
    eqStr(env[@"MG_DIR_PATH"], @"/A2T/Documents/instances/1.20.1/MG", @"MG_DIR_PATH");
    eqStr(env[@"AMETHYST_RENDERER"], @"mobileglues", @"AMETHYST_RENDERER");
    ok(env[@"POJAV_DISABLE_VSYNC"] == nil, @"未开 flag ⇒ 不注入 POJAV_DISABLE_VSYNC");
}

// ---------------------------------------------------------------------------
// 2. 本仓多游戏目录：POJAV_GAME_DIR 必须是用户选的那个，不是默认 minecraft
// ---------------------------------------------------------------------------
static void TestMultipleGameDirs(void) {
    PojavRuntimeProjection *p = Make(kGameAlt, kHome, kJava25, 25, @"metallum",
                                     @"1.12.2", PojavRuntimeFlagNone);
    eqStr(p.environmentVariables[@"POJAV_GAME_DIR"], kGameAlt,
          @"多游戏目录 ⇒ POJAV_GAME_DIR 就是所选目录（不是 <home>/minecraft）");
    eqStr(p.gameDir, kGameAlt, @"gameDir 属性保留原值");
    ok(p.isUsable, @"多游戏目录 ⇒ 仍 usable");
}

// ---------------------------------------------------------------------------
// 3. gameDir 缺失：退回上游默认，但必须告警（静默退化的反面）
// ---------------------------------------------------------------------------
static void TestGameDirFallback(void) {
    PojavRuntimeProjection *p = Make(nil, kHome, kJava25, 25, @"metallum",
                                     @"1.20.1", PojavRuntimeFlagNone);
    ok(p.isUsable, @"gameDir 缺失但仍可用（有 fallback）");
    eqStr(p.gameDir, @"/A2T/Documents/minecraft",
          @"gameDir 缺失 ⇒ 退回 <POJAV_HOME>/minecraft（上游语义）");
    ok(p.warnings.count >= 1,
       @"gameDir 缺失必须告警 —— 不能像上游那样「有值就算过」，"
       @"否则 JVM 起来满屏 FileNotFoundException 而无人知道原因");
}

// ---------------------------------------------------------------------------
// 4. POJAV_HOME 缺失 / 相对路径：整条链作废，必须 error
// ---------------------------------------------------------------------------
static void TestHomeMissing(void) {
    PojavRuntimeProjection *p = Make(kGame, nil, kJava25, 25, @"metallum",
                                     @"1.20.1", PojavRuntimeFlagNone);
    ok(!p.isUsable, @"pojavHome 缺失 ⇒ 不可用");
    ok(p.errors.count >= 1, @"pojavHome 缺失 ⇒ 有 error 说明原因");
    ok(p.instanceRoot == nil, @"pojavHome 缺失 ⇒ instanceRoot 为 nil（不是空串）");
    ok(p.environmentVariables[@"POJAV_HOME"] == nil, @"没有 home 就不注入 POJAV_HOME");
    eqStr(p.environmentVariables[@"POJAV_GAME_DIR"], kGame,
          @"home 缺失但 gameDir 有效时，仍如实给出 POJAV_GAME_DIR");

    PojavRuntimeProjection *rel = Make(kGame, @"Documents", kJava25, 25, @"metallum",
                                       @"1.20.1", PojavRuntimeFlagNone);
    ok(!rel.isUsable, @"pojavHome 是相对路径 ⇒ 不可用（chdir/-Duser.home 会随 CWD 漂移）");
}

// ---------------------------------------------------------------------------
// 5. javaHome 缺失：JLI 候选为空
// ---------------------------------------------------------------------------
static void TestJavaMissing(void) {
    PojavRuntimeProjection *p = Make(kGame, kHome, nil, 25, @"metallum",
                                     @"1.20.1", PojavRuntimeFlagNone);
    ok(!p.isUsable, @"javaHome 缺失 ⇒ 不可用");
    eqInt((NSInteger)p.jliPathCandidates.count, 0, @"javaHome 缺失 ⇒ 无 JLI 候选");
}

// ---------------------------------------------------------------------------
// 6. JLI 候选顺序：java 8 与 11+ 布局不同（上游为此写了两份拼接）
// ---------------------------------------------------------------------------
static void TestJLICandidates(void) {
    PojavRuntimeProjection *j8 = Make(kGame, kHome, kJava8, 8, @"metallum",
                                      @"1.12.2", PojavRuntimeFlagNone);
    ok(j8.jliPathCandidates.count == 4, @"java 8 ⇒ 4 个候选");
    eqStr(j8.jliPathCandidates.firstObject, @"/A2T/runtime/java-8-openjdk/lib/jli/libjli.dylib",
          @"java 8 首选 lib/jli/libjli.dylib");

    PojavRuntimeProjection *j25 = Make(kGame, kHome, kJava25, 25, @"metallum",
                                       @"1.20.1", PojavRuntimeFlagNone);
    eqStr(j25.jliPathCandidates.firstObject, @"/A2T/runtime/java-25-openjdk/lib/libjli.dylib",
          @"java 25 首选 lib/libjli.dylib");

    ok(j25.environmentVariables[@"INTERNAL_JLI_PATH"] == nil,
       @"★投影不注入 INTERNAL_JLI_PATH★：选哪个候选要 IO，"
       @"本类不读文件系统，硬给首选会让 dlopen 拿到不存在的路径");

    PojavRuntimeProjection *j0 = Make(kGame, kHome, kJava25, 0, @"metallum",
                                      @"1.20.1", PojavRuntimeFlagNone);
    ok(j0.warnings.count >= 1, @"javaMajor 未提供 ⇒ 告警（按 11+ 布局排）");
}

// ---------------------------------------------------------------------------
// 7. 实例名：空 / 带路径分隔符
// ---------------------------------------------------------------------------
static void TestInstanceName(void) {
    PojavRuntimeProjection *empty = Make(kGame, kHome, kJava25, 25, @"metallum",
                                         nil, PojavRuntimeFlagNone);
    eqStr(empty.instanceName, @"default", @"实例名缺失 ⇒ default（上游 fallback）");
    ok(empty.warnings.count >= 1, @"实例名缺失 ⇒ 告警（渲染器偏好会共用）");
    eqStr(empty.instanceRoot, @"/A2T/Documents/instances/default", @"default 实例根");

    PojavRuntimeProjection *trav = Make(kGame, kHome, kJava25, 25, @"metallum",
                                        @"../evil", PojavRuntimeFlagNone);
    eqStr(trav.instanceName, @"evil", @"含 ../ 的实例名 ⇒ 取最后一段（防穿越）");
    ok([trav.instanceRoot rangeOfString:@".."].location == NSNotFound,
       @"★派生路径里不能出现 ..★ 否则 MG 配置会写到实例目录之外");
    ok(trav.warnings.count >= 1, @"做了裁剪就必须告警，不静默改变用户输入");

    PojavRuntimeProjection *slash = Make(kGame, kHome, kJava25, 25, @"metallum",
                                         @"a/b", PojavRuntimeFlagNone);
    eqStr(slash.instanceName, @"b", @"a/b ⇒ b");
}

// ---------------------------------------------------------------------------
// 8. 渲染器与开关
// ---------------------------------------------------------------------------
static void TestRendererAndFlags(void) {
    PojavRuntimeProjection *none = Make(kGame, kHome, kJava25, 25, nil,
                                        @"1.20.1", PojavRuntimeFlagNone);
    ok(none.environmentVariables[@"AMETHYST_RENDERER"] == nil,
       @"rendererID 缺失 ⇒ 不注入 AMETHYST_RENDERER");
    ok(none.warnings.count >= 1, @"rendererID 缺失 ⇒ 告警（上游会走自己的默认）");
    ok(none.isUsable, @"rendererID 缺失不致命 ⇒ 仍 usable");

    PojavRuntimeProjection *vs =
        Make(kGame, kHome, kJava25, 25, @"metallum", @"1.20.1",
             PojavRuntimeFlagDisableVSync);
    eqStr(vs.environmentVariables[@"POJAV_DISABLE_VSYNC"], @"1",
          @"DisableVSync ⇒ POJAV_DISABLE_VSYNC=1（上游按存在性判断）");
}

// ---------------------------------------------------------------------------
// 9. 判据行与幂等
// ---------------------------------------------------------------------------
static void TestCriterionLine(void) {
    PojavRuntimeProjection *p = Make(kGame, kHome, kJava25, 25, @"metallum",
                                     @"1.20.1", PojavRuntimeFlagNone);
    NSString *line = p.criterionLine;
    ok([line hasPrefix:@"[POJAV-PROJ]"], @"判据行有固定前缀（便于 grep）");
    ok([line rangeOfString:@"usable=1"].location != NSNotFound, @"判据行含 usable");
    ok([line rangeOfString:kHome].location != NSNotFound, @"判据行含 home 实值");

    PojavRuntimeProjection *q = Make(kGame, kHome, kJava25, 25, @"metallum",
                                     @"1.20.1", PojavRuntimeFlagNone);
    ok([p.environmentVariables isEqualToDictionary:q.environmentVariables],
       @"同样的输入 ⇒ 同样的环境（纯函数，不受进程环境影响）");
    eqStr(q.criterionLine, line, @"同样的输入 ⇒ 同样的判据行");
}

int main(void) {
    @autoreleasepool {
        printf("== 完整输入 ==\n");
        TestComplete();
        printf("== 多游戏目录 ==\n");
        TestMultipleGameDirs();
        printf("== gameDir 缺失 ==\n");
        TestGameDirFallback();
        printf("== POJAV_HOME 缺失/相对 ==\n");
        TestHomeMissing();
        printf("== javaHome 缺失 ==\n");
        TestJavaMissing();
        printf("== JLI 候选顺序 ==\n");
        TestJLICandidates();
        printf("== 实例名 ==\n");
        TestInstanceName();
        printf("== 渲染器与开关 ==\n");
        TestRendererAndFlags();
        printf("== 判据行与幂等 ==\n");
        TestCriterionLine();

        printf("\n[pojav_runtime_projection_tests] PASS=%d FAIL=%d\n", gPass, gFail);
    }
    return gFail == 0 ? 0 : 1;
}
