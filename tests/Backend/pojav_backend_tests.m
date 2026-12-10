//
//  pojav_backend_tests.m
//  Air2 —— tests/Backend：Pojav 门面的三态（关 / 开但 request 非法 / 开且能启动）
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  测什么（★直接链接真实实现★）：
//    Air2/Player/Backends/A2PojavBackend.m
//    Air2/Player/Backends/A2PojavArgvBuilder.m
//    Air2/Player/Jvm/A2JvmHost.m（用假 native 函数表，不碰真 JLI）
//
//  为什么这组测试存在：
//    门面接线这一步（S5b）**没有真机可验**。能做的是把"启动前的全部判断"钉死：
//      · 开关没开时一个字节的 native 都不许碰（否则默认关就是假的）；
//      · request 非法时不许进入 native（诊断信息只会变成"JVM 起不来"）；
//      · 开关开了以后，**入口策略必须是 request 里那一个**（Pojav 要 JLI，
//        退化成 JNI 能跑一阵再崩，最难查）；
//      · 环境变量在调用 native 之前就生效（JVM 继承进程环境，晚一步就设不进去）。
//    这四条全部不需要设备。
//
//  运行：python3 tests/Backend/run_backend_tests.py   （需 macOS + clang）
//

#import <Foundation/Foundation.h>
#import <stdlib.h>

#import "A2PojavBackend.h"
#import "A2PojavBackendDiagnostics.h"
#import "A2BackendRequest.h"
#import "A2JvmHost.h"
#import "a2_launch.h"      // A2LaunchInput —— 断言「载荷里到底有没有 javaHome」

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

// ---------------------------------------------------------------------------
// 假 native：只记账，不建 VM
// ---------------------------------------------------------------------------

static int  gLaunchCalls     = 0;
static int  gForceCalls      = 0;
static int  gForceLastPolicy = -1;
static int  gForceLastArgc   = 0;
static char gForceArg0[512];
static char gForceArgvJoined[2048];
static int  gNativeRC        = 0;
/// 传给 forceEntry 的载荷（★上一次调用原样存下来，供断言★）。
/// 只存 C 值与 C 串、不存 ObjC 对象：静态变量持有 strong 成员的结构体在 ARC 下
/// 虽然能编译，但会永久 retain 上一次启动的对象，测试里纯属噪音。
static BOOL gForceSawPayload = NO;
static char gForcePayloadJavaHome[512];
static char gForcePayloadGameDir[512];
/// 路径注入三项（gameDir / userHome / tmpDir）里非空的个数（★期望 3★，见 ADR-034）。
static int  gForcePayloadPathFields = 0;
/// classpath 相关四项（frameworksPath / librariesPath / lwjglDir / frontJar）里非空的个数
/// （★期望 0★：权威 classpath 已在 margv 的 -cp 里，R4 不许再算一份）。
static int  gForcePayloadClasspathFields = 0;

static void ResetFakeCounters(void) {
    gLaunchCalls = 0;
    gForceCalls = 0;
    gForceLastPolicy = -1;
    gForceLastArgc = 0;
    gForceArg0[0] = '\0';
    gForceArgvJoined[0] = '\0';
    gNativeRC = 0;
    gForceSawPayload = NO;
    gForcePayloadJavaHome[0] = '\0';
    gForcePayloadGameDir[0] = '\0';
    gForcePayloadPathFields = 0;
    gForcePayloadClasspathFields = 0;
}

/// 记下 argv 的前几项，供"argv 里到底有什么"的断言使用。
static void CaptureArgv(int argc, const char *const argv[]) {
    gForceLastArgc = argc;
    gForceArg0[0] = '\0';
    gForceArgvJoined[0] = '\0';
    if (argc > 0 && argv != NULL && argv[0] != NULL) {
        strncpy(gForceArg0, argv[0], sizeof(gForceArg0) - 1);
    }
    NSString *joined = @"";
    for (int i = 0; i < argc && argv != NULL && argv[i] != NULL; i++) {
        joined = [joined stringByAppendingFormat:@"%s|", argv[i]];
    }
    strncpy(gForceArgvJoined, joined.UTF8String ?: "", sizeof(gForceArgvJoined) - 1);
}

static int FakeLaunch(int argc, const char *const argv[]) {
    gLaunchCalls++;
    return gNativeRC;
}

static int FakeForceEntry(int argc, const char *const argv[], const void *nativeInput, int policy) {
    gForceCalls++;
    gForceLastPolicy = policy;
    CaptureArgv(argc, argv);
    // ★必须把载荷存下来★：上一版的假实现把 nativeInput 直接丢掉，于是「门面传了 NULL
    //   载荷」这个会直接导致 -14 的缺陷，41 条断言全绿也抓不到（测试证明了错的东西）。
    gForceSawPayload = (nativeInput != NULL);
    gForcePayloadJavaHome[0] = '\0';
    gForcePayloadGameDir[0] = '\0';
    gForcePayloadPathFields = 0;
    gForcePayloadClasspathFields = 0;
    if (nativeInput != NULL) {
        const A2LaunchInput *in = (const A2LaunchInput *)nativeInput;
        if (in->javaHome.length > 0) {
            strncpy(gForcePayloadJavaHome, in->javaHome.UTF8String ?: "",
                    sizeof(gForcePayloadJavaHome) - 1);
        }
        if (in->gameDir.length > 0) {
            strncpy(gForcePayloadGameDir, in->gameDir.UTF8String ?: "",
                    sizeof(gForcePayloadGameDir) - 1);
        }
        // ★两组分开数★（ADR-034）：
        //   · 路径三项必须**有**（缺 ⇒ -Duser.dir / -Duser.home / -Djava.io.tmpdir 全不下发）；
        //   · classpath 四项必须**没有**（有 ⇒ R4 重算 classpath，与 margv 权威份对不上就 BLOCK）。
        if (in->gameDir.length  > 0) gForcePayloadPathFields++;
        if (in->userHome.length > 0) gForcePayloadPathFields++;
        if (in->tmpDir.length   > 0) gForcePayloadPathFields++;
        if (in->frameworksPath.length > 0) gForcePayloadClasspathFields++;
        if (in->librariesPath.length  > 0) gForcePayloadClasspathFields++;
        if (in->lwjglDir.length       > 0) gForcePayloadClasspathFields++;
        if (in->frontJar.length       > 0) gForcePayloadClasspathFields++;
    }
    return gNativeRC;
}

static BOOL FakeCreated(void) { return NO; }
static void FakeMarkCreated(void) {}

static void InstallFakeOps(void) {
    [A2JvmHost resetForTesting];
    // 整表 {0} 再逐项赋值：结构体是栈上局部变量，少赋一个字段就是野指针。
    A2JvmHostNativeOps ops = { 0 };
    ops.launch          = FakeLaunch;
    ops.launchWithInput = NULL;
    ops.created         = FakeCreated;
    ops.markCreated     = FakeMarkCreated;
    ops.forceEntry      = FakeForceEntry;
    [A2JvmHost setNativeOps:ops];
    ResetFakeCounters();
}

// ---------------------------------------------------------------------------
// 造 request
// ---------------------------------------------------------------------------

static A2BackendRequest *MakePojavRequest(NSString *classpath) {
    return [[A2BackendRequest alloc] initWithBackendID:@"pojav"
                                             versionID:@"1.16.5"
                                              javaHome:@"/A2T/jre-21"
                                             javaMajor:21
                                          threadPolicy:A2JvmThreadPolicyMain
                                           entryPolicy:A2JvmEntryPolicyJLI
                                              memoryMB:2048
                                             mainClass:@"net.kdt.pojavlaunch.PojavLauncher"
                                             classpath:classpath ?: @""
                                          jvmArguments:@[ @"-Dpojav.home=/A2T/pojav" ]
                                      programArguments:@[ @"-username", @"Steve" ]
                                               gameDir:@"/A2T/pojav/instances/default"
                                              dataHome:@"/A2T/pojav"
                                           environment:@{ @"POJAV_HOME" : @"/A2T/pojav" }
                                     accountProjection:nil];
}

/// 一次调用的结果快照（避免测试里到处写 __block 变量）。
@interface LaunchProbe : NSObject
@property (nonatomic, assign) BOOL started;
@property (nonatomic, assign) NSInteger events;
@property (nonatomic, strong) NSError *error;
@property (nonatomic, assign) A2BackendEvent lastEvent;
@end
@implementation LaunchProbe
@end

static LaunchProbe *Run(A2PojavBackend *backend, A2BackendRequest *request) {
    LaunchProbe *probe = [[LaunchProbe alloc] init];
    probe.lastEvent = (A2BackendEvent)0;
    probe.started = [backend launchWithRequest:request
                                       onEvent:^(A2BackendEvent event, NSError *error) {
        probe.events++;
        probe.error = error;
        probe.lastEvent = event;
    }];
    return probe;
}

// ---------------------------------------------------------------------------
// 1. 关闭态：默认 + provider 返回 NO
// ---------------------------------------------------------------------------

static void TestDisabledByDefault(void) {
    InstallFakeOps();
    [A2PojavBackend setEnablementProvider:nil];   // 默认

    A2PojavBackend *backend = [[A2PojavBackend alloc] init];
    LaunchProbe *probe = Run(backend, MakePojavRequest(@"/A2T/cp.jar"));

    ok(probe.started == NO, @"未注入 provider ⇒ 返回 NO");
    ok(probe.events == 1 && probe.lastEvent == A2BackendEventDidFail, @"补报一次 DidFail");
    eqInt(probe.error.code, A2PojavBackendErrorDisabled, @"错误码 = Disabled");
    ok([probe.error.localizedDescription containsString:@"未启用"], @"文案说明「未启用」（能显示给用户）");

    // ★这一条是"默认关"的全部意义★：不碰 native。
    eqInt(gForceCalls, 0, @"关闭态：一次 forceEntry 都没调");
    eqInt(gLaunchCalls, 0, @"关闭态：一次 launch 都没调");
}

static void TestDisabledByProvider(void) {
    InstallFakeOps();
    [A2PojavBackend setEnablementProvider:^BOOL{ return NO; }];

    A2PojavBackend *backend = [[A2PojavBackend alloc] init];
    LaunchProbe *probe = Run(backend, MakePojavRequest(@"/A2T/cp.jar"));
    ok(probe.started == NO, @"provider 返回 NO ⇒ 仍然不启动");
    eqInt(probe.error.code, A2PojavBackendErrorDisabled, @"错误码 = Disabled");
    eqInt(gForceCalls, 0, @"provider=NO 也不碰 native");
    [A2PojavBackend setEnablementProvider:nil];
}

// ---------------------------------------------------------------------------
// 2. 开但 request 非法：不许进 native
// ---------------------------------------------------------------------------

static void TestEnabledButInvalidRequest(void) {
    InstallFakeOps();
    [A2PojavBackend setEnablementProvider:^BOOL{ return YES; }];

    A2PojavBackend *backend = [[A2PojavBackend alloc] init];
    // classpath 为空 ⇒ argv 组装阶段拒绝（A2PojavArgvErrorNoClasspath）
    LaunchProbe *probe = Run(backend, MakePojavRequest(nil));

    ok(probe.started == NO, @"开但 request 非法 ⇒ 返回 NO");
    eqInt(probe.error.code, A2PojavBackendErrorInvalidRequest, @"错误码 = InvalidRequest");
    ok([probe.error.localizedDescription containsString:@"classpath"],
       @"文案点出具体字段（不是「未知错误」）");
    eqInt(gForceCalls, 0, @"argv 没组出来 ⇒ 一次 native 都没进");

    [A2PojavBackend setEnablementProvider:nil];
}

// ---------------------------------------------------------------------------
// 3. 开且能启动：入口策略 / argv / 环境三件事都得对
// ---------------------------------------------------------------------------

static void TestEnabledLaunch(void) {
    InstallFakeOps();
    unsetenv("POJAV_HOME");
    [A2PojavBackend setEnablementProvider:^BOOL{ return YES; }];

    A2PojavBackend *backend = [[A2PojavBackend alloc] init];
    LaunchProbe *probe = Run(backend, MakePojavRequest(@"/A2T/cp.jar"));

    ok(probe.started == YES, @"开且合法 ⇒ 返回 YES");
    ok(probe.events == 1 && probe.lastEvent == A2BackendEventDidLaunch, @"报一次 DidLaunch");
    ok(probe.error == nil, @"成功时不带 error");

    eqInt(gForceCalls, 1, @"走的是 forceEntry（不是按版本分流的 launch）");
    eqInt(gLaunchCalls, 0, @"没有走 launch");
    // ★最关键的一条★：Pojav 要 JLI，就必须是 JLI(1)；退化成 Auto(0) 或 JNI(2)
    //   都能"跑一阵"，然后崩在很远的地方。
    eqInt(gForceLastPolicy, 1, @"传给 native 的 entryPolicy = JLI(1)");

    eqStr(@(gForceArg0), @"/A2T/jre-21/bin/java", @"argv[0] = <javaHome>/bin/java");
    NSString *joined = @(gForceArgvJoined);
    ok([joined containsString:@"-cp|/A2T/cp.jar|"], @"argv 里有且只有一处 -cp + classpath");
    ok([joined containsString:@"-Xmx2048M"], @"memoryMB=2048 ⇒ 补了 -Xmx2048M");
    ok([joined containsString:@"net.kdt.pojavlaunch.PojavLauncher"], @"主类在 argv 里");
    ok([joined hasSuffix:@"-username|Steve|"], @"程序参数原序排在最后");

    // ---- ★载荷（ADR-033 + ADR-034）★ ----
    // 这一组是"补上才绿"的：`a2_vm_launch_with_jli` 只从 `input.javaHome` 定位 libjli，
    // 传空载荷 ⇒ A2JLIRCBadArgs ⇒ -14。
    ok(gForceSawPayload, @"forceEntry 收到了非空载荷（空载荷 ⇒ JLI 必然 -14）");
    eqStr(@(gForcePayloadJavaHome), @"/A2T/jre-21",
          @"载荷里的 javaHome == request.javaHome（JLI 靠它定位 libjli）");

    // ★路径三项必须有（ADR-034）★：native R4 只从这三项产 `-Duser.dir` /
    //   `-Duser.home` / `-Djava.io.tmpdir`。协方当前用的形态是 mainClass=A2Entry
    //   （复用包内 air2-launch.jar），`JavaLauncher` 一行都不执行 ⇒ 不在这里填，
    //   那三条 `-D` 一条都不会下发（症状：存档写到别处 / /tmp 不可写）。
    eqInt(gForcePayloadPathFields, 3,
          @"载荷填满 gameDir/userHome/tmpDir（三项缺一 ⇒ 对应 -D 不下发）");
    eqStr(@(gForcePayloadGameDir), @"/A2T/pojav/instances/default",
          @"载荷里的 gameDir == request.gameDir（-Duser.dir 的唯一来源）");

    // ★classpath 四项必须全空★：权威 classpath 已在 margv 的 `-cp` 里，
    //   native R4 若拿到另一份输入就会重算并逐项比对，集合不一致 ⇒ BLOCK 启动。
    eqInt(gForcePayloadClasspathFields, 0,
          @"载荷不带 frameworksPath/librariesPath/lwjglDir/frontJar（不许 R4 重算 classpath）");

    // 环境：门面必须在调用 native **之前**写进进程环境
    const char *home = getenv("POJAV_HOME");
    ok(home != NULL && strcmp(home, "/A2T/pojav") == 0,
       @"POJAV_HOME 在建 VM 之前已写进进程环境");

    // statusLine 要能区分"开了"与"没开" —— 真机排障第一眼就看它
    ok([[backend statusLine] containsString:@"armed=1"], @"statusLine 里 armed=1");

    [A2PojavBackend setEnablementProvider:nil];
}

// ---------------------------------------------------------------------------
// 4. native 返回非 0 与「已建过 VM」
// ---------------------------------------------------------------------------

static void TestLaunchFailed(void) {
    InstallFakeOps();
    [A2PojavBackend setEnablementProvider:^BOOL{ return YES; }];
    gNativeRC = -4;   // 假装 native 建 VM 失败

    A2PojavBackend *backend = [[A2PojavBackend alloc] init];
    LaunchProbe *probe = Run(backend, MakePojavRequest(@"/A2T/cp.jar"));

    ok(probe.started == NO, @"native 非 0 ⇒ 返回 NO");
    eqInt(probe.error.code, A2PojavBackendErrorLaunchFailed, @"错误码 = LaunchFailed");
    eqInt(gForceCalls, 1, @"确实调了一次 native（失败也是调过）");

    [A2PojavBackend setEnablementProvider:nil];
}

static void TestAlreadyCreated(void) {
    InstallFakeOps();
    [A2PojavBackend setEnablementProvider:^BOOL{ return YES; }];

    A2PojavBackend *backend = [[A2PojavBackend alloc] init];
    LaunchProbe *first = Run(backend, MakePojavRequest(@"/A2T/cp.jar"));
    ok(first.started == YES, @"第一次启动成功");

    LaunchProbe *second = Run(backend, MakePojavRequest(@"/A2T/cp.jar"));
    ok(second.started == NO, @"同一进程第二次启动 ⇒ 返回 NO（JVM 只能建一次）");
    eqInt(second.error.code, A2PojavBackendErrorAlreadyCreated, @"错误码 = AlreadyCreated（不是 LaunchFailed）");
    ok([second.error.localizedDescription containsString:@"重启"],
       @"文案告诉用户该重启（这一条直接决定 UI 显示什么）");
    eqInt(gForceCalls, 1, @"第二次没有进 native");

    [A2PojavBackend setEnablementProvider:nil];
}

// ---------------------------------------------------------------------------
// 5. 其它协议行为
// ---------------------------------------------------------------------------

static void TestWrongBackend(void) {
    InstallFakeOps();
    [A2PojavBackend setEnablementProvider:^BOOL{ return YES; }];

    A2BackendRequest *wrong = [[A2BackendRequest alloc] initWithBackendID:@"self"
                                                                versionID:@"26.2"
                                                                 javaHome:@"/A2T/jre-21"
                                                                javaMajor:21
                                                             threadPolicy:A2JvmThreadPolicyDedicated
                                                              entryPolicy:A2JvmEntryPolicyAuto
                                                                 memoryMB:0
                                                                mainClass:@"net.minecraft.client.main.Main"
                                                                classpath:@"/A2T/cp.jar"
                                                             jvmArguments:@[]
                                                         programArguments:@[]
                                                                  gameDir:@"/A2T/g"
                                                                 dataHome:@"/A2T/d"
                                                              environment:@{}
                                                        accountProjection:nil];
    A2PojavBackend *backend = [[A2PojavBackend alloc] init];
    LaunchProbe *probe = Run(backend, wrong);

    ok(probe.started == NO, @"backendID=self 的 request 被拒");
    eqInt(probe.error.code, A2PojavBackendErrorWrongBackend, @"错误码 = WrongBackend");
    eqInt(gForceCalls, 0, @"装错后端时也不碰 native");

    [A2PojavBackend setEnablementProvider:nil];
}

// 诊断层（provider 装配 + 只读探测）。
//
// 为什么这组必须存在：真机上「后端起不来」有三种长得一样的形态 —— 没人走到这条路径 /
// 走到了但开关没开 / 开关开了但没人实例化门面去 launch。探测行是唯一能把第一种
// 与前两种区分开的证据（有 probe 行 ⇒ 类已加载、门面能实例化）。
// 同时钉住「provider 每次现取」：改开关后下一次读就必须变，不许缓存。
static void TestDiagnosticsProbe(void) {
    BOOL original = [A2PojavBackendDiagnostics isEnabled];   // 测完复原，不留副作用

    [A2PojavBackendDiagnostics setEnabled:NO];
    [A2PojavBackendDiagnostics installEnablementProvider];
    ok([A2PojavBackendDiagnostics isProviderInstalled], @"注入后 isProviderInstalled = YES");

    NSString *off = [A2PojavBackendDiagnostics diagnosticLine];
    ok([off hasPrefix:@"[POJAV-BACKEND] probe"],
       @"探测行前缀固定（docs/DEVICE-TEST-PLAN.md 的判读依据）");
    ok([off containsString:@"provider=installed"], @"探测行标明 provider 已注入");
    ok([off containsString:@"armed=0"], @"开关关 ⇒ armed=0");
    ok([off containsString:@"wired=YES"], @"探测行原样带门面 statusLine（格式只写一份）");

    [A2PojavBackendDiagnostics setEnabled:YES];
    NSString *on = [A2PojavBackendDiagnostics diagnosticLine];
    ok([on containsString:@"armed=1"], @"开关开 ⇒ armed=1（provider 每次现取，无缓存）");

    [A2PojavBackendDiagnostics setEnabled:NO];
    ok([[A2PojavBackendDiagnostics diagnosticLine] containsString:@"armed=0"],
       @"关回去 ⇒ 立刻回到 armed=0（三态在同一进程里可跑）");

    [A2PojavBackendDiagnostics setEnabled:original];
    [A2PojavBackend setEnablementProvider:nil];
}

static void TestStatusLineArmed(void) {
    [A2PojavBackend setEnablementProvider:nil];
    A2PojavBackend *backend = [[A2PojavBackend alloc] init];
    ok([[backend statusLine] containsString:@"armed=0"], @"未启用时 statusLine 是 armed=0");
    ok([[backend statusLine] containsString:@"wired=YES"], @"已接线（与「没接线」区分开）");
    ok([[backend statusLine] containsString:@"entry=jli"], @"能力声明里的入口是 jli");
}

static void TestRequestStopIdempotent(void) {
    A2PojavBackend *backend = [[A2PojavBackend alloc] init];
    [backend requestStop];
    [backend requestStop];
    ok(YES, @"requestStop 连调两次不崩（幂等）");
}

int main(void) {
    @autoreleasepool {
        printf("== A2PojavBackend 门面单测 ==\n");

        printf("== 关闭态 ==\n");
        TestDisabledByDefault();
        TestDisabledByProvider();
        printf("== 开但 request 非法 ==\n");
        TestEnabledButInvalidRequest();
        printf("== 开且能启动 ==\n");
        TestEnabledLaunch();
        printf("== 失败与幂等 ==\n");
        TestLaunchFailed();
        TestAlreadyCreated();
        printf("== 其它协议行为 ==\n");
        TestWrongBackend();
        TestStatusLineArmed();
        TestRequestStopIdempotent();
        printf("== 诊断层（provider 装配 + 探测）==\n");
        TestDiagnosticsProbe();

        printf("\n合计：PASS %d / FAIL %d\n", gPass, gFail);
        return gFail == 0 ? 0 : 1;
    }
}
