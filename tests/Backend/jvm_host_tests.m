//
//  jvm_host_tests.m
//  Air2 —— tests/Backend：JVM 宿主单测（ADR-026 / O1）
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  测什么：Air2/Player/Jvm/A2JvmHost.m 的
//    · JVM-once（★最重要★）
//    · 线程策略（Main 策略必须在主线程）
//    · argv 组装（黄金串）
//    · 入参校验与 native 缺失
//
//  为什么值得真编译来测：JVM-once 失效的后果是二次建 VM ⇒ SIGTRAP，属于「必崩」
//  级。而它失效的方式极其安静 —— 比如有人把「先置位再调用」改成「成功后再置位」，
//  代码看起来更"正确"，实际是在失败之后留了一个可以再建一次的窗口。
//  真机复现这个要"启动失败 → 再点一次启动"，几乎没人会去做。
//
//  运行：python3 tests/Backend/run_backend_tests.py   （需 macOS + clang）
//

#import <Foundation/Foundation.h>

#import "A2JvmHost.h"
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

// ---------------------------------------------------------------------------
// 假 native
// ---------------------------------------------------------------------------

static int  gFakeLaunchCalls = 0;
static int  gFakeLaunchRC    = 0;
static BOOL gFakeCreatedFlag = NO;
static int  gFakeMarkCalls   = 0;
static int  gFakeLastArgc    = 0;
static char gFakeLastArg0[256];
static char gFakeLastArgLast[256];

static int FakeLaunch(int argc, const char *const argv[]) {
    gFakeLaunchCalls++;
    gFakeLastArgc = argc;
    gFakeLastArg0[0] = '\0';
    gFakeLastArgLast[0] = '\0';
    if (argc > 0 && argv[0] != NULL) {
        strncpy(gFakeLastArg0, argv[0], sizeof(gFakeLastArg0) - 1);
    }
    if (argc > 0 && argv[argc - 1] != NULL) {
        strncpy(gFakeLastArgLast, argv[argc - 1], sizeof(gFakeLastArgLast) - 1);
    }
    // ★真实 native 的行为：建 VM 之后自己也会置位★。这里照做，否则测不到
    //   「native 已置位、host 也记账」时的幂等性。
    gFakeCreatedFlag = YES;
    return gFakeLaunchRC;
}

static BOOL FakeCreated(void) { return gFakeCreatedFlag; }
static void FakeMarkCreated(void) { gFakeMarkCalls++; gFakeCreatedFlag = YES; }

static void InstallFakeOps(void) {
    [A2JvmHost resetForTesting];
    // ★整表 {0} 再逐项赋值★：结构体是栈上局部变量，少赋一个字段就是野指针，
    //   而它只在某条分支里才会被读 —— 崩不崩取决于测试顺序（以前就这么踩过）。
    A2JvmHostNativeOps ops = { 0 };
    ops.launch          = FakeLaunch;
    ops.launchWithInput = NULL;
    ops.created         = FakeCreated;
    ops.markCreated     = FakeMarkCreated;
    ops.forceEntry      = NULL;   // 默认「不支持强制入口」，由专测自己填
    [A2JvmHost setNativeOps:ops];
    gFakeLaunchCalls = 0;
    gFakeLaunchRC    = 0;
    gFakeCreatedFlag = NO;
    gFakeMarkCalls   = 0;
    gFakeLastArgc    = 0;
    gFakeLastArg0[0] = '\0';
    gFakeLastArgLast[0] = '\0';
}

static NSArray<NSString *> *TwoArgv(void) {
    return @[ @"/jre/bin/java", @"-version" ];
}

static const char **MakeCArgv(NSArray<NSString *> *argv, int *outCount) {
    return (const char **)[A2JvmHost cArgvWithArray:argv count:outCount];
}

// ---------------------------------------------------------------------------
// 1. 正常启动一次
// ---------------------------------------------------------------------------

static void TestLaunchOnce(void) {
    printf("\n-- 1. 正常启动一次 --\n");
    InstallFakeOps();
    NSError *err = nil;
    NSArray<NSString *> *argv = TwoArgv();
    int argc = 0;
    const char **cargv = MakeCArgv(argv, &argc);

    A2JvmLaunchOutcome outcome = [A2JvmHost launchWithArgv:cargv count:argc
                                              threadPolicy:A2JvmThreadPolicyDedicated
                                                     error:&err];
    ok(outcome == A2JvmLaunchOutcomeOK, @"首次启动返回 OK");
    ok(err == nil, @"首次启动无 error");
    ok(gFakeLaunchCalls == 1, @"native launch 被调用 1 次");
    ok(gFakeLastArgc == 2, @"native 收到 argc=2");
    ok(strcmp(gFakeLastArg0, "/jre/bin/java") == 0, @"argv[0] 是 java 可执行文件");
    ok([A2JvmHost jvmAlreadyCreated], @"启动后 jvmAlreadyCreated == YES");
    free((void *)cargv);
}

// ---------------------------------------------------------------------------
// 2. JVM-once：第二次必须被拦，且**不**调 native
// ---------------------------------------------------------------------------

static void TestSecondLaunchBlocked(void) {
    printf("\n-- 2. JVM-once --\n");
    InstallFakeOps();
    NSArray<NSString *> *argv = TwoArgv();
    int argc = 0;
    const char **cargv = MakeCArgv(argv, &argc);

    NSError *err = nil;
    [A2JvmHost launchWithArgv:cargv count:argc threadPolicy:A2JvmThreadPolicyDedicated error:NULL];
    ok(gFakeLaunchCalls == 1, @"第一次进 native");

    err = nil;
    A2JvmLaunchOutcome second = [A2JvmHost launchWithArgv:cargv count:argc
                                             threadPolicy:A2JvmThreadPolicyDedicated
                                                    error:&err];
    ok(second == A2JvmLaunchOutcomeAlreadyCreated, @"第二次返回 AlreadyCreated（不是 Failed）");
    ok(gFakeLaunchCalls == 1, @"★第二次没有进 native★");
    ok(err != nil && err.code == A2JvmHostErrorAlreadyCreated, @"error.code 是 AlreadyCreated");
    free((void *)cargv);
}

// ---------------------------------------------------------------------------
// 3. ★先置位再调用★：native 失败之后也不许再建一次
// ---------------------------------------------------------------------------

static void TestMarkBeforeLaunch(void) {
    printf("\n-- 3. 失败后仍算已建（先置位再调用）--\n");
    InstallFakeOps();
    // 让 native 明确置位，但返回失败 —— 模拟「JLI_Launch 建了 VM 之后才失败」。
    // 这一步之所以必须测：真实世界里这种失败确实存在（主类抛异常、GL 初始化失败），
    // 而那时进程里已经有 VM 了。若 host 等返回值成功才置位，用户再点一次启动就二次建 VM。
    A2JvmHostNativeOps ops = [A2JvmHost nativeOps];
    ops.created = NULL;                 // ★故意让 native 的 created 不可用★
    [A2JvmHost setNativeOps:ops];
    gFakeLaunchRC = -4;

    NSArray<NSString *> *argv = TwoArgv();
    int argc = 0;
    const char **cargv = MakeCArgv(argv, &argc);

    NSError *err = nil;
    A2JvmLaunchOutcome first = [A2JvmHost launchWithArgv:cargv count:argc
                                            threadPolicy:A2JvmThreadPolicyDedicated
                                                   error:&err];
    ok(first == A2JvmLaunchOutcomeFailed, @"native 返回 -4 ⇒ Failed");
    ok(err != nil && err.code == A2JvmHostErrorLaunchFailed, @"error.code 是 LaunchFailed");
    ok(gFakeMarkCalls == 1, @"调用前已 mark（native 侧也置位）");
    ok([A2JvmHost jvmAlreadyCreated], @"★失败之后 jvmAlreadyCreated 仍为 YES★");

    A2JvmLaunchOutcome again = [A2JvmHost launchWithArgv:cargv count:argc
                                            threadPolicy:A2JvmThreadPolicyDedicated
                                                   error:NULL];
    ok(again == A2JvmLaunchOutcomeAlreadyCreated, @"失败之后再启动被拦（不会二次建 VM）");
    ok(gFakeLaunchCalls == 1, @"native 仍只被调用 1 次");
    free((void *)cargv);
}

// ---------------------------------------------------------------------------
// 4. 线程策略
// ---------------------------------------------------------------------------

static void TestThreadPolicy(void) {
    printf("\n-- 4. 线程策略 --\n");

    // 4a：主线程 + Main 策略 ⇒ 放行
    InstallFakeOps();
    ok(NSThread.isMainThread, @"测试进程本身在主线程");
    NSArray<NSString *> *argv = TwoArgv();
    int argc = 0;
    const char **cargv = MakeCArgv(argv, &argc);
    NSError *err = nil;
    A2JvmLaunchOutcome mainOK = [A2JvmHost launchWithArgv:cargv count:argc
                                             threadPolicy:A2JvmThreadPolicyMain
                                                    error:&err];
    ok(mainOK == A2JvmLaunchOutcomeOK, @"主线程 + Main 策略 ⇒ OK");
    free((void *)cargv);

    // 4b：后台线程 + Main 策略 ⇒ 拒绝，且不调 native
    InstallFakeOps();
    __block A2JvmLaunchOutcome bgOutcome = A2JvmLaunchOutcomeOK;
    __block NSInteger bgCode = 0;
    __block int bgCalls = -1;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<NSString *> *a = TwoArgv();
        int c = 0;
        const char **cc = MakeCArgv(a, &c);
        NSError *e = nil;
        bgOutcome = [A2JvmHost launchWithArgv:cc count:c
                                 threadPolicy:A2JvmThreadPolicyMain
                                        error:&e];
        bgCode = e.code;
        bgCalls = gFakeLaunchCalls;
        free((void *)cc);
        dispatch_semaphore_signal(sem);
    });
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    ok(bgOutcome == A2JvmLaunchOutcomeFailed, @"后台线程 + Main 策略 ⇒ Failed");
    ok(bgCode == A2JvmHostErrorNotMainThread, @"error.code 是 NotMainThread");
    ok(bgCalls == 0, @"★被拒时不调 native★");

    // 4c：后台线程 + Dedicated 策略 ⇒ 放行（native 自带大栈线程）
    InstallFakeOps();
    __block A2JvmLaunchOutcome bgDed = A2JvmLaunchOutcomeFailed;
    dispatch_semaphore_t sem2 = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<NSString *> *a = TwoArgv();
        int c = 0;
        const char **cc = MakeCArgv(a, &c);
        bgDed = [A2JvmHost launchWithArgv:cc count:c
                             threadPolicy:A2JvmThreadPolicyDedicated
                                    error:NULL];
        free((void *)cc);
        dispatch_semaphore_signal(sem2);
    });
    dispatch_semaphore_wait(sem2, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    ok(bgDed == A2JvmLaunchOutcomeOK, @"后台线程 + Dedicated 策略 ⇒ OK");
}

// ---------------------------------------------------------------------------
// 5. 入参校验
// ---------------------------------------------------------------------------

static void TestValidation(void) {
    printf("\n-- 5. 入参校验 --\n");
    InstallFakeOps();
    NSError *err = nil;
    A2JvmLaunchOutcome o1 = [A2JvmHost launchWithArgv:NULL count:0
                                         threadPolicy:A2JvmThreadPolicyDedicated
                                                error:&err];
    ok(o1 == A2JvmLaunchOutcomeFailed && err.code == A2JvmHostErrorInvalidArgv, @"argv=NULL ⇒ InvalidArgv");

    err = nil;
    const char *bad[] = { "/java", NULL, "-x" };
    A2JvmLaunchOutcome o2 = [A2JvmHost launchWithArgv:bad count:3
                                         threadPolicy:A2JvmThreadPolicyDedicated
                                                error:&err];
    ok(o2 == A2JvmLaunchOutcomeFailed && err.code == A2JvmHostErrorInvalidArgv, @"argv 中间有 NULL ⇒ InvalidArgv");
    ok(gFakeLaunchCalls == 0, @"校验失败不调 native");
    ok(![A2JvmHost jvmAlreadyCreated], @"校验失败不置位（否则会白白要求用户重启）");
}

// ---------------------------------------------------------------------------
// 6. native 未注入
// ---------------------------------------------------------------------------

static void TestOpsMissing(void) {
    printf("\n-- 6. native 未注入 --\n");
    [A2JvmHost resetForTesting];
    NSArray<NSString *> *argv = TwoArgv();
    int argc = 0;
    const char **cargv = MakeCArgv(argv, &argc);
    NSError *err = nil;
    A2JvmLaunchOutcome o = [A2JvmHost launchWithArgv:cargv count:argc
                                        threadPolicy:A2JvmThreadPolicyDedicated
                                               error:&err];
    ok(o == A2JvmLaunchOutcomeFailed && err.code == A2JvmHostErrorNativeOpsMissing,
       @"未注入 ⇒ NativeOpsMissing（而不是崩）");
    free((void *)cargv);
}

// ---------------------------------------------------------------------------
// 6b. 带 native 载荷（self 链的 A2LaunchInput）
// ---------------------------------------------------------------------------
//
// 为什么单独立一组：self 链的 R4 注入（-Duser.dir / -Duser.home / -Djava.io.tmpdir）
// 完全依赖这个载荷。它一旦被静默丢掉，进程照常启动，只是存档写到别处 ——
// 这种失败在真机上极难回溯，必须在这里钉死。

static int         gFakeInputCalls = 0;
static const void *gFakeLastInput  = NULL;

static int FakeLaunchWithInput(int argc, const char *const argv[], const void *opaque) {
    gFakeInputCalls++;
    gFakeLastInput = opaque;
    gFakeLaunchCalls++;
    gFakeCreatedFlag = YES;
    return gFakeLaunchRC;
}

static void TestNativeInputPayload(void) {
    printf("\n-- 6b. 带 native 载荷 --\n");

    NSArray<NSString *> *argv = TwoArgv();
    int argc = 0;
    const char **cargv = MakeCArgv(argv, &argc);

    // (1) 载荷非空，但函数表只有 launch ⇒ 必须明确失败，绝不能退化成 launch(argv)
    InstallFakeOps();
    NSError *err = nil;
    char fakeInput[8] = {0};
    A2JvmLaunchOutcome o1 = [A2JvmHost launchWithArgv:cargv count:argc
                                         threadPolicy:A2JvmThreadPolicyDedicated
                                          nativeInput:fakeInput
                                                error:&err];
    ok(o1 == A2JvmLaunchOutcomeFailed && err.code == A2JvmHostErrorNativeOpsMissing,
       @"载荷非空但无 launchWithInput ⇒ 明确失败（不静默丢载荷）");
    ok(gFakeLaunchCalls == 0, @"失败时没有调用 native launch");

    // (2) 两项都在，载荷原样传下去
    InstallFakeOps();
    A2JvmHostNativeOps ops = [A2JvmHost nativeOps];
    ops.launchWithInput = FakeLaunchWithInput;
    [A2JvmHost setNativeOps:ops];
    gFakeInputCalls = 0;
    gFakeLastInput  = NULL;
    err = nil;
    A2JvmLaunchOutcome o2 = [A2JvmHost launchWithArgv:cargv count:argc
                                         threadPolicy:A2JvmThreadPolicyDedicated
                                          nativeInput:fakeInput
                                                error:&err];
    ok(o2 == A2JvmLaunchOutcomeOK, @"带载荷启动 ⇒ OK");
    ok(gFakeInputCalls == 1 && gFakeLastInput == (const void *)fakeInput,
       @"载荷指针原样传给 native（不是副本、不是 NULL）");

    // (3) 载荷为空、只装了带载荷的那一项 ⇒ 透传 NULL，仍能启动
    [A2JvmHost resetForTesting];
    ops = (A2JvmHostNativeOps){ NULL, FakeLaunchWithInput, NULL, NULL, NULL };
    [A2JvmHost setNativeOps:ops];
    gFakeInputCalls = 0;
    gFakeLastInput  = (const void *)0x1;   // 故意留个脏值
    err = nil;
    A2JvmLaunchOutcome o3 = [A2JvmHost launchWithArgv:cargv count:argc
                                         threadPolicy:A2JvmThreadPolicyDedicated
                                                error:&err];
    ok(o3 == A2JvmLaunchOutcomeOK && gFakeInputCalls == 1 && gFakeLastInput == NULL,
       @"只装 launchWithInput 且无载荷 ⇒ 透传 NULL");

    free((void *)cargv);
}

// ---------------------------------------------------------------------------
// 7. cArgv 转换
// ---------------------------------------------------------------------------
static void TestCArgv(void) {
    printf("\n-- 7. cArgv 转换 --\n");
    NSArray<NSString *> *argv = @[ @"/jre/bin/java", @"-cp", @"a.jar:b.jar", @"com.example.Main", @"--plan", @"/tmp/p.json" ];
    int argc = 0;
    const char **cargv = MakeCArgv(argv, &argc);
    ok(cargv != NULL, @"cArgv 非 NULL");
    ok(argc == (int)argv.count, @"count 与数组长度一致");
    BOOL allMatch = YES;
    for (int i = 0; i < argc; i++) {
        if (strcmp(cargv[i], argv[(NSUInteger)i].UTF8String) != 0) allMatch = NO;
    }
    ok(allMatch, @"每个元素逐一对应");
    free((void *)cargv);

    int zero = -1;
    ok([A2JvmHost cArgvWithArray:@[] count:&zero] == NULL && zero == 0, @"空数组 ⇒ NULL + count=0");
}

// ---------------------------------------------------------------------------
// 8. request → argv 黄金串
// ---------------------------------------------------------------------------

static A2BackendRequest *MakeRequest(void) {
    return [[A2BackendRequest alloc] initWithBackendID:@"pojav"
                                             versionID:@"1.12.2"
                                              javaHome:@"/jre/java-8"
                                             javaMajor:8
                                          threadPolicy:A2JvmThreadPolicyMain
                                              memoryMB:1024
                                             mainClass:@"net.kdt.pojavlaunch.PojavLauncher"
                                             classpath:@"/libs/a.jar:/libs/b.jar"
                                          jvmArguments:@[ @"-Xms128M", @"-Xmx1024M", @"-Dpojav.home=/data" ]
                                      programArguments:@[ @"--gameDir", @"/games/inst1" ]
                                               gameDir:@"/games/inst1"
                                              dataHome:@"/data"
                                           environment:@{}
                                     accountProjection:nil];
}

static void TestArgvFromRequest(void) {
    printf("\n-- 8. request → argv 黄金串 --\n");
    NSArray<NSString *> *argv = [A2JvmHost argvWithRequest:MakeRequest()];
    NSArray<NSString *> *expected = @[
        @"/jre/java-8/bin/java",
        @"-Xms128M", @"-Xmx1024M", @"-Dpojav.home=/data",
        @"-cp", @"/libs/a.jar:/libs/b.jar",
        @"net.kdt.pojavlaunch.PojavLauncher",
        @"--gameDir", @"/games/inst1",
    ];
    ok([argv isEqualToArray:expected], @"argv 与黄金串逐字相同");
    if (![argv isEqualToArray:expected]) {
        printf("  实际: %s\n", argv.description.UTF8String);
    }

    // 空 classpath 仍要保留 `-cp ""`：少一个 -cp 会让 JVM 用默认 "."，是另一条行为。
    A2BackendRequest *noCp = [[A2BackendRequest alloc] initWithBackendID:@"self"
                                                               versionID:@"1.20.1"
                                                                javaHome:@"/jre/java-21"
                                                               javaMajor:21
                                                            threadPolicy:A2JvmThreadPolicyDedicated
                                                                memoryMB:0
                                                               mainClass:@"com.example.Main"
                                                               classpath:@""
                                                            jvmArguments:@[]
                                                        programArguments:@[]
                                                                 gameDir:@"/g"
                                                                dataHome:@"/d"
                                                             environment:@{}
                                                       accountProjection:nil];
    NSArray<NSString *> *argv2 = [A2JvmHost argvWithRequest:noCp];
    ok([argv2 isEqualToArray:(@[ @"/jre/java-21/bin/java", @"-cp", @"", @"com.example.Main" ])],
       @"空 classpath 仍产出 `-cp \"\"`");

    // 缺 javaHome 或 mainClass ⇒ 空（不产出半截 argv）
    A2BackendRequest *bad = [[A2BackendRequest alloc] initWithBackendID:@"self"
                                                              versionID:@"1.20.1"
                                                               javaHome:@""
                                                              javaMajor:21
                                                           threadPolicy:A2JvmThreadPolicyDedicated
                                                               memoryMB:0
                                                              mainClass:@"X"
                                                              classpath:@"/c"
                                                           jvmArguments:@[]
                                                       programArguments:@[]
                                                                gameDir:@"/g"
                                                               dataHome:@"/d"
                                                            environment:@{}
                                                      accountProjection:nil];
    ok([A2JvmHost argvWithRequest:bad].count == 0, @"javaHome 为空 ⇒ 不产出 argv");
}

// ---------------------------------------------------------------------------
// 9. launchWithRequest 走完整路径
// ---------------------------------------------------------------------------

static void TestLaunchWithRequest(void) {
    printf("\n-- 9. launchWithRequest --\n");
    InstallFakeOps();
    NSError *err = nil;
    A2JvmLaunchOutcome o = [A2JvmHost launchWithRequest:MakeRequest() error:&err];
    ok(o == A2JvmLaunchOutcomeOK, @"launchWithRequest ⇒ OK");
    // ★不写魔法数字★：这里要和 golden argv 保持同源，否则改了参数集就得手工数一遍
    //   （第一版就数错了：把 9 条写成 8 条）。
    NSUInteger expectedCount = [A2JvmHost argvWithRequest:MakeRequest()].count;
    ok(gFakeLastArgc == (int)expectedCount,
       [NSString stringWithFormat:@"native 收到的 argc(%d) 与 golden argv 长度(%lu) 一致",
        gFakeLastArgc, (unsigned long)expectedCount]);
    ok(strcmp(gFakeLastArg0, "/jre/java-8/bin/java") == 0, @"argv[0] 正确");
    ok(strcmp(gFakeLastArgLast, "/games/inst1") == 0, @"最后一条是程序参数");
}

// ---------------------------------------------------------------------------
// 6c. 强制入口（JLI / JNI）
// ---------------------------------------------------------------------------
//
// 为什么必须单独钉死：合并主线 cace9bd 之后，native 按 Java 版本分流
// （java-8→JLI、现代→JNI）。Pojav 上游一直用 JLI（java-21 也是），若经统一入口
// 启动就会**静默**变成 JNI —— 不报错、不告警，崩得很晚，日志里也看不出来。
// 所以这里锁两条：① 兑现不了必须失败；② 兑现得了必须真的按要求的入口走。

static int gFakeForceCalls  = 0;
static int gFakeForcePolicy = -1;
static const void *gFakeForceInput = NULL;

static int FakeForceEntry(int argc, const char *const argv[], const void *opaque, int entryPolicy) {
    (void)argc; (void)argv;
    gFakeForceCalls++;
    gFakeForcePolicy = entryPolicy;
    gFakeForceInput = opaque;
    gFakeCreatedFlag = YES;
    return gFakeLaunchRC;
}

static void TestEntryPolicy(void) {
    printf("\n-- 6c. 强制入口 --\n");

    NSArray<NSString *> *argv = TwoArgv();
    int argc = 0;
    const char **cargv = MakeCArgv(argv, &argc);

    // (1) 要求 JLI，但函数表没有 forceEntry ⇒ 明确失败，且不进 native、不置位
    InstallFakeOps();
    NSError *err = nil;
    A2JvmLaunchOutcome o1 = [A2JvmHost launchWithArgv:cargv count:argc
                                         threadPolicy:A2JvmThreadPolicyMain
                                          entryPolicy:A2JvmEntryPolicyJLI
                                          nativeInput:NULL
                                                error:&err];
    ok(o1 == A2JvmLaunchOutcomeFailed && err.code == A2JvmHostErrorEntryUnsupported,
       @"要求 JLI 但无 forceEntry ⇒ 明确失败（不静默按版本分流）");
    ok(gFakeLaunchCalls == 0, @"★失败时没有进 native launch★");
    ok([A2JvmHost jvmAlreadyCreated] == NO, @"★入口兑现不了时不得置位 jvmCreated★（否则会被误判为需重启）");

    // (2) 装了 forceEntry ⇒ 按要求的入口调用，载荷原样传下去
    InstallFakeOps();
    A2JvmHostNativeOps ops = [A2JvmHost nativeOps];
    ops.forceEntry = FakeForceEntry;
    [A2JvmHost setNativeOps:ops];
    gFakeForceCalls  = 0;
    gFakeForcePolicy = -1;
    gFakeForceInput  = NULL;
    char fakeInput[8] = {0};
    err = nil;
    A2JvmLaunchOutcome o2 = [A2JvmHost launchWithArgv:cargv count:argc
                                         threadPolicy:A2JvmThreadPolicyDedicated
                                          entryPolicy:A2JvmEntryPolicyJLI
                                          nativeInput:fakeInput
                                                error:&err];
    ok(o2 == A2JvmLaunchOutcomeOK, @"有 forceEntry ⇒ 启动 OK");
    ok(gFakeForceCalls == 1, @"走了 forceEntry，没有走按版本分流的旧入口");
    ok(gFakeForcePolicy == (int)A2JvmEntryPolicyJLI, @"★入口策略原样传下去（jli）★");
    ok(gFakeForceInput == (const void *)fakeInput, @"载荷与入口策略可以同时传");
    ok(gFakeLaunchCalls == 0, @"没有额外调用旧入口（否则会建两次 VM）");

    // (3) Auto 仍走旧路径：这一条保证「新增字段没有改变 self 链的行为」
    InstallFakeOps();
    gFakeForceCalls = 0;
    err = nil;
    A2JvmLaunchOutcome o3 = [A2JvmHost launchWithArgv:cargv count:argc
                                         threadPolicy:A2JvmThreadPolicyDedicated
                                          entryPolicy:A2JvmEntryPolicyAuto
                                          nativeInput:NULL
                                                error:&err];
    ok(o3 == A2JvmLaunchOutcomeOK && gFakeLaunchCalls == 1 && gFakeForceCalls == 0,
       @"Auto ⇒ 行为与加字段前完全一致（走 launch，不走 forceEntry）");

    free((void *)cargv);
}

// ---------------------------------------------------------------------------
// 12. 外部建 VM 的记账（Pojav 链：自走 pJLI_Launch，不经 launchWithArgv）
// ---------------------------------------------------------------------------

static void TestExternalMark(void) {
    printf("\n-- 12. 外部记账（Pojav 链）--\n");
    [A2JvmHost resetForTesting];
    InstallFakeOps();

    ok(![A2JvmHost jvmAlreadyCreated], @"记账前：未建过");

    gFakeMarkCalls = 0;
    [A2JvmHost markExternalJvmCreated];
    // ★这条是 UI 判据的来源★：`a2_launch_jvm_created()` 只被 self 链的 native 入口
    //   置位；Pojav 自走 pJLI_Launch 时若漏了这次记账，再点一次启动就是二次建 VM。
    ok(gFakeMarkCalls == 1, @"调到了 native 的 markCreated");
    ok([A2JvmHost jvmAlreadyCreated], @"记账后：已建过");

    // 记账之后再走 launchWithArgv 必须被拦（同一进程只建一次 VM）。
    NSArray<NSString *> *argv = TwoArgv();
    int argc = 0;
    const char **cargv = MakeCArgv(argv, &argc);
    gFakeLaunchCalls = 0;
    NSError *err = nil;
    A2JvmLaunchOutcome outcome = [A2JvmHost launchWithArgv:cargv count:argc
                                             threadPolicy:A2JvmThreadPolicyDedicated
                                                    error:&err];
    ok(outcome == A2JvmLaunchOutcomeAlreadyCreated, @"外部记账后返回 AlreadyCreated");
    ok(gFakeLaunchCalls == 0, @"★没有进 native（否则就是二次建 VM）★");
    free((void *)cargv);
}

// ---------------------------------------------------------------------------

int main(void) {
    @autoreleasepool {
        printf("== A2JvmHost 单测 ==\n");
        TestLaunchOnce();
        TestSecondLaunchBlocked();
        TestMarkBeforeLaunch();
        TestThreadPolicy();
        TestValidation();
        TestOpsMissing();
        TestNativeInputPayload();
        TestEntryPolicy();
        TestExternalMark();
        TestCArgv();
        TestArgvFromRequest();
        TestLaunchWithRequest();
        printf("\n[summary] PASS=%d FAIL=%d\n", gPass, gFail);
        return gFail == 0 ? 0 : 1;
    }
}
