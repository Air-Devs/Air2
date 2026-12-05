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
        @"memoryMB", @"mainClass", @"classpath", @"jvmArguments", @"programArguments",
        @"gameDir", @"dataHome", @"environment", @"accountProjection",
    ]];
    ok([[NSSet setWithArray:json.allKeys] isEqualToSet:expected], @"JSON 键集固定为 14 个");

    ok([json[@"backendID"] isEqual:@"pojav"], @"JSON backendID = pojav");
    ok([json[@"javaMajor"] isEqual:@8], @"JSON javaMajor 是数字 8");
    ok([json[@"threadPolicy"] isEqual:@"main"], @"JSON threadPolicy 是字符串 main（不是裸数字）");
    ok([json[@"jvmArguments"] count] == 1 && [json[@"programArguments"] count] == 2,
       @"JSON 保留两组参数的数量");
    ok([NSJSONSerialization isValidJSONObject:json], @"JSONObject 可直接序列化（无非法类型）");
}

static void testNilAccountKeepsKeys(void) {
    A2BackendRequest *req = MakeRequest(@[], @[], nil);
    NSDictionary *json = [req JSONObject];
    ok(json[@"accountProjection"] == [NSNull null], @"accountProjection 缺失 ⇒ NSNull 占位");
    ok(json.count == 14, @"缺失 account 时键数仍是 14（键集不随数据变）");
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

        printf("\n[backend_request_tests] PASS=%d FAIL=%d\n", gPass, gFail);
    }
    return gFail == 0 ? 0 : 1;
}
