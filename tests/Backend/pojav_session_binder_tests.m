//
//  pojav_session_binder_tests.m
//  Air2 —— tests/Backend：Pojav 会话前置绑定（环境 + profile 写盘）
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  测什么（★直接链接真实实现★）：
//    Air2/Player/Backends/Pojav/A2PojavSessionBinder.m
//    PojavRuntimeProjection.m / PojavProfileProjection.m
//
//  为什么值得测：这一步的失败**全部不会崩**，只会让现象看起来像别的问题：
//    · `POJAV_HOME` 没设 ⇒ 上游 `getenv` 33 处各自 fallback，存档写到别处；
//    · `launcher_profiles.json` 没写 ⇒ 上游读到默认 profile，版本 ID 变空；
//    · JSON 不合法 ⇒ 写盘静默跳过（用户看到「改了设置又变回去」）。
//  所以环境字典与写盘结果必须在离线就断言，不能等真机「感觉不对」。
//
//  运行：python3 tests/Backend/run_backend_tests.py   （需 macOS + clang）
//

#import <Foundation/Foundation.h>

#import "A2PojavSessionBinder.h"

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

static NSString *MakeTempDir(void) {
    NSString *p = [NSTemporaryDirectory() stringByAppendingPathComponent:
                   [NSString stringWithFormat:@"air2-binder-%@", NSUUID.UUID.UUIDString]];
    [NSFileManager.defaultManager createDirectoryAtPath:p
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];
    return p;
}

int main(void) {
    @autoreleasepool {
        printf("== A2PojavSessionBinder 单测 ==\n");

        NSString *home = MakeTempDir();
        NSString *game = MakeTempDir();

        // ---- 1. 硬前提：没有版本 ID 就不该构造出来 ----
        A2PojavSessionBinder *none =
            [A2PojavSessionBinder binderWithVersionID:nil gameDir:game pojavHome:home
                                         instanceName:@"inst" accountName:@"a"
                                             javaHome:@"/x/java-25" javaMajor:25
                                           rendererID:@"libmetallum.dylib"
                                             javaArgs:nil graphicsApi:nil serverIP:nil];
        ok(none == nil, @"versionID 为空 ⇒ 不构造（没有版本就没有启动目标）");

        // ---- 2. 完整输入：环境字典 ----
        A2PojavSessionBinder *binder =
            [A2PojavSessionBinder binderWithVersionID:@"26.2" gameDir:game pojavHome:home
                                         instanceName:@"inst" accountName:@"a"
                                             javaHome:@"/x/java-25" javaMajor:25
                                           rendererID:@"libmetallum.dylib"
                                             javaArgs:@"-Dfoo=1" graphicsApi:nil serverIP:nil];
        ok(binder != nil, @"完整输入 ⇒ 构造成功");

        // ★泛型不能丢★：`NSDictionary *` 的取值是 `id`，`.length` 会编不过
        //   （CI 原话：property 'length' not found on object of type 'id _Nullable'）。
        NSDictionary<NSString *, NSString *> *env = binder.environment;
        ok([env[@"POJAV_HOME"] isEqualToString:home], @"环境含 POJAV_HOME（= 传入的 pojavHome）");
        ok([env[@"POJAV_GAME_DIR"] isEqualToString:game], @"环境含 POJAV_GAME_DIR");
        ok([env[@"AMETHYST_RENDERER"] isEqualToString:@"libmetallum.dylib"],
           @"环境含 AMETHYST_RENDERER（渲染器真的传下去了）");
        ok(env[@"MG_DIR_PATH"].length > 0, @"环境含 MG_DIR_PATH（MobileGlues 实例目录）");

        // ---- 3. profiles 外形 ----
        NSDictionary *profiles = binder.launcherProfiles;
        ok([NSJSONSerialization isValidJSONObject:profiles],
           @"launcherProfiles 是合法 JSON（写盘的前提）");
        ok([profiles[@"selectedProfile"] isEqualToString:@"inst"],
           @"selectedProfile = 实例名");
        NSDictionary *one = profiles[@"profiles"][@"inst"];
        ok(one != nil, @"profiles 里能按实例名取到条目");
        ok([one[@"lastVersionId"] isEqualToString:@"26.2"], @"条目里的 lastVersionId 正确");

        // ---- 4. 判据行 ----
        NSString *line = [binder criterionLine];
        ok([line hasPrefix:@"[POJAV-PREP]"], @"判据行前缀 [POJAV-PREP]");
        ok([line containsString:@"usable=1"], @"判据行 usable=1");

        // ---- 5. 写盘 ----
        NSError *err = nil;
        ok([binder writeProfilesWithError:&err],
           @"写盘成功（gameDir 可写）");
        NSString *path = [game stringByAppendingPathComponent:@"launcher_profiles.json"];
        ok([NSFileManager.defaultManager fileExistsAtPath:path], @"文件真的落盘了");
        NSDictionary *round = [NSJSONSerialization JSONObjectWithData:
                               [NSData dataWithContentsOfFile:path] options:0 error:NULL];
        ok([round[@"selectedProfile"] isEqualToString:@"inst"], @"读回来的 selectedProfile 一致");
        // ★这条是 2026-12-13 真机的回归判据★：设置层的 renderer 必须落进写盘结果。
        //   不落盘的后果不是崩，而是 JavaLauncher 侧读到 nil ⇒ AMETHYST_METAL 不置位
        //   ⇒ 日志 "non-Metal renderer … (render patches disabled)" ⇒ 26.2 永不出画面。
        ok([round[@"profiles"][@"inst"][@"renderer"] isEqualToString:@"libmetallum.dylib"],
           @"写盘结果里带 renderer（JavaLauncher 的 resolveKey 读的就是它）");

        // ---- 6. 缺 javaHome：errors 非空、usable=0 ----
        A2PojavSessionBinder *noJava =
            [A2PojavSessionBinder binderWithVersionID:@"26.2" gameDir:game pojavHome:home
                                         instanceName:@"inst" accountName:@"a"
                                             javaHome:nil javaMajor:25
                                           rendererID:nil javaArgs:nil graphicsApi:nil serverIP:nil];
        ok(noJava.errors.count > 0, @"javaHome 为空 ⇒ errors 非空（JLI 会 -14，必须提前报）");
        ok([[noJava criterionLine] containsString:@"usable=0"], @"判据行 usable=0");

        printf("\n[summary] PASS=%d FAIL=%d\n", gPass, gFail);
        return gFail == 0 ? 0 : 1;
    }
}
