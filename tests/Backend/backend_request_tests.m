//
//  backend_request_tests.m
//  Air2 —— tests/Backend：不可变启动请求单测
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  测什么：Air2/Core/Backend/A2BackendRequest.m
//
//  「全 readonly」这件事由编译器保证（没有 setter 就编译不过），这里测三件
//  编译期管不到的事：
//    1. `-JSONObject` 的键集固定 —— 真机排障脚本会按键取值，键少一个就解析不出；
//    2. 传入的可变容器被 copy，之后改原容器不影响 request（不可变语义）；
//    3. accountProjection 缺失时用 NSNull 占位（保持键集固定，不用「键消失」表达空）。
//
//  运行：python3 tests/Backend/run_backend_tests.py   （需 macOS + clang）
//

#import <Foundation/Foundation.h>

#import "A2BackendRequest.h"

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

static A2BackendRequest *MakeRequest(NSArray<NSString *> *jvmArgs,
                                     NSArray<NSString *> *programArgs,
                                     NSDictionary *account) {
    return [[A2BackendRequest alloc] initWithBackendID:@"pojav"
                                             versionID:@"1.12.2"
                                              javaHome:@"/tmp/jre8"
                                             javaMajor:8
                                          threadPolicy:A2JvmThreadPolicyMain
                                           entryPolicy:A2JvmEntryPolicyJLI
                                              memoryMB:2048
                                             mainClass:@"net.kdt.pojavlaunch.PojavLauncher"
                                             classpath:@"/tmp/a.jar:/tmp/b.jar"
                                          jvmArguments:jvmArgs
                                      programArguments:programArgs
                                               gameDir:@"/tmp/game"
                                              dataHome:@"/tmp/data"
                                           environment:@{ @"POJAV_HOME" : @"/tmp/data" }
                                     accountProjection:account];
}

static void testJSONShape(void) {
    A2BackendRequest *req = MakeRequest(@[ @"-Dpojav.home=/tmp/data" ],
                                        @[ @"--username", @"Steve" ],
                                        @{ @"name" : @"Steve" });
    NSDictionary *json = [req JSONObject];

    NSSet *expected = [NSSet setWithArray:@[
        @"backendID", @"versionID", @"javaHome", @"javaMajor", @"threadPolicy",
        @"entryPolicy", @"memoryMB", @"mainClass", @"classpath", @"jvmArguments",
        @"programArguments", @"gameDir", @"dataHome", @"environment", @"accountProjection",
    ]];
    // 15 = 14 + entryPolicy（2026-12-08 新增）。★这条断言故意写死数字★：
    //   键集是排障脚本的接口，多一个少一个都要人看一眼再改，不能随代码悄悄变。
    ok([[NSSet setWithArray:json.allKeys] isEqualToSet:expected], @"JSON 键集固定为 15 个");

    ok([json[@"backendID"] isEqual:@"pojav"], @"JSON backendID = pojav");
    ok([json[@"javaMajor"] isEqual:@8], @"JSON javaMajor 是数字 8");
    ok([json[@"threadPolicy"] isEqual:@"main"], @"JSON threadPolicy 是字符串 main（不是裸数字）");
    ok([json[@"entryPolicy"] isEqual:@"jli"],
       @"JSON entryPolicy 是字符串 jli —— B2 从 JLI 退化成 JNI 只能从这一项看出来");
    ok([json[@"jvmArguments"] count] == 1 && [json[@"programArguments"] count] == 2,
       @"JSON 保留两组参数的数量");
    ok([NSJSONSerialization isValidJSONObject:json], @"JSONObject 可直接序列化（无非法类型）");
}

static void testNilAccountKeepsKeys(void) {
    A2BackendRequest *req = MakeRequest(@[], @[], nil);
    NSDictionary *json = [req JSONObject];
    ok(json[@"accountProjection"] == [NSNull null], @"accountProjection 缺失 ⇒ NSNull 占位");
    ok(json.count == 15, @"缺失 account 时键数仍是 15（键集不随数据变）");
    ok([NSJSONSerialization isValidJSONObject:json], @"含 NSNull 时仍可序列化");
}

static void testDefensiveCopy(void) {
    NSMutableArray<NSString *> *jvmArgs = [NSMutableArray arrayWithObject:@"-Xmx2G"];
    NSMutableArray<NSString *> *progArgs = [NSMutableArray arrayWithObject:@"--username"];
    NSMutableDictionary *account = [NSMutableDictionary dictionaryWithObject:@"Steve" forKey:@"name"];

    A2BackendRequest *req = MakeRequest(jvmArgs, progArgs, account);

    // 构造后改原容器：request 必须不受影响（否则「不可变」只是口头的）
    [jvmArgs addObject:@"-Dlate=1"];
    [progArgs addObject:@"Alex"];
    account[@"name"] = @"Herobrine";

    ok(req.jvmArguments.count == 1, @"外部改 jvmArguments 不影响 request");
    ok(req.programArguments.count == 1, @"外部改 programArguments 不影响 request");
    ok([req.accountProjection[@"name"] isEqual:@"Steve"], @"外部改 accountProjection 不影响 request");
}

static void testThreadPolicySurface(void) {
    A2BackendRequest *req = MakeRequest(@[], @[], nil);
    ok(req.threadPolicy == A2JvmThreadPolicyMain, @"threadPolicy 原样保留（由 policy 决定，后端无权改）");
    ok(req.javaMajor == 8, @"javaMajor 原样保留");
    ok([req.mainClass isEqual:@"net.kdt.pojavlaunch.PojavLauncher"], @"mainClass 原样保留");
    ok([req.description containsString:@"pojav"], @"description 含后端 ID（便于日志定位）");
    ok(req.entryPolicy == A2JvmEntryPolicyJLI, @"entryPolicy 原样保留（Pojav 要 JLI）");
}

// 旧初始化器必须等价于 Auto：它是 self 链的语义，也是所有既有调用点的现状。
// ★这条测试的意义★：将来有人给旧初始化器「顺手补个默认 JLI」时，self 链就变了。
static void testLegacyInitializerIsAuto(void) {
    A2BackendRequest *req = [[A2BackendRequest alloc] initWithBackendID:@"self"
                                                              versionID:@"26.2"
                                                               javaHome:@"/tmp/jre25"
                                                              javaMajor:25
                                                           threadPolicy:A2JvmThreadPolicyDedicated
                                                               memoryMB:4096
                                                              mainClass:@"net.minecraft.client.main.Main"
                                                              classpath:@"/tmp/c.jar"
                                                           jvmArguments:@[]
                                                       programArguments:@[]
                                                                gameDir:@"/tmp/game"
                                                               dataHome:@"/tmp/data"
                                                            environment:@{}
                                                      accountProjection:nil];
    ok(req.entryPolicy == A2JvmEntryPolicyAuto, @"旧初始化器 ⇒ entryPolicy = Auto（self 链语义）");
    ok([[req JSONObject][@"entryPolicy"] isEqual:@"auto"], @"JSON 里也是 auto");
}

// 未知枚举值不许被静默当成 Auto（日志里必须能看出「有人传了个野值」）。
static void testEntryPolicyNameUnknown(void) {
    ok([A2JvmEntryPolicyName((A2JvmEntryPolicy)99) isEqual:@"unknown(99)"],
       @"未知 entryPolicy 打印 unknown(99)，不静默当 auto");
}

int main(void) {
    @autoreleasepool {
        printf("== JSON 形状 ==\n");
        testJSONShape();
        printf("== 缺失 account 时的键集 ==\n");
        testNilAccountKeepsKeys();
        printf("== 防御性拷贝 ==\n");
        testDefensiveCopy();
        printf("== 字段原样保留 ==\n");
        testThreadPolicySurface();
        printf("== 旧初始化器 = Auto ==\n");
        testLegacyInitializerIsAuto();
        printf("== 未知入口策略 ==\n");
        testEntryPolicyNameUnknown();

        printf("\n[backend_request_tests] PASS=%d FAIL=%d\n", gPass, gFail);
    }
    return gFail == 0 ? 0 : 1;
}
