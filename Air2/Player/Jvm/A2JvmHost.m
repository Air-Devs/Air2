//
//  A2JvmHost.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2JvmHost.h"
#import "A2Log.h"

NSString *const A2JvmHostErrorDomain = @"A2JvmHostErrorDomain";

/// 函数表 + 本地记账。
/// ★static 而非单例★：本类没有实例状态需要跨进程共享，用单例只会多一层转发。
static A2JvmHostNativeOps gA2Ops = { NULL, NULL, NULL, NULL, NULL };

/// host 自己的记账。只在 native 的 `created` 不可用时兜底 ——
/// 但它同时承担一个更强的作用：native 返回 0 之后立刻置位，保证「同一次运行里
/// 连点两次启动」不会因为 native 端慢半拍而穿过去。
static BOOL gA2HostMarked = NO;

@interface A2JvmHost ()
+ (NSError *)errorWithCode:(NSInteger)code message:(NSString *)message;
@end

@implementation A2JvmHost

+ (void)setNativeOps:(A2JvmHostNativeOps)ops {
    gA2Ops = ops;
}

+ (A2JvmHostNativeOps)nativeOps {
    return gA2Ops;
}

+ (BOOL)jvmAlreadyCreated {
    if (gA2Ops.created != NULL && gA2Ops.created()) return YES;
    return gA2HostMarked;
}

+ (void)markExternalJvmCreated {
    // 两个记账都要写：
    //   · native 的（`a2_launch_mark_jvm_created`）—— UI 的「请重启 App」判据读它；
    //   · host 自己的（`gA2HostMarked`）—— native 未注入时的兜底，且能立刻拦住
    //     「同一瞬间连点两次」这种 native 端慢半拍的情况。
    if (gA2Ops.markCreated != NULL) gA2Ops.markCreated();
    gA2HostMarked = YES;
    [A2Log log:@"[A2JVM] 外部建 VM 已记账（Pojav 链自走 pJLI_Launch，不经 launchWithArgv）"];
}

+ (void)resetForTesting {
    gA2Ops = (A2JvmHostNativeOps){ NULL, NULL, NULL, NULL, NULL };
    gA2HostMarked = NO;
}

#pragma mark - 启动

+ (A2JvmLaunchOutcome)launchWithArgv:(const char *const *_Nullable)argv
                               count:(int)argc
                        threadPolicy:(A2JvmThreadPolicy)policy
                               error:(NSError *_Nullable *_Nullable)error {
    return [self launchWithArgv:argv count:argc threadPolicy:policy nativeInput:NULL error:error];
}

+ (A2JvmLaunchOutcome)launchWithArgv:(const char *const *_Nullable)argv
                               count:(int)argc
                        threadPolicy:(A2JvmThreadPolicy)policy
                         nativeInput:(const void *_Nullable)nativeInput
                               error:(NSError *_Nullable *_Nullable)error {
    // 入口策略缺省为 Auto：与加入该字段之前**逐字节相同**的行为。
    return [self launchWithArgv:argv
                          count:argc
                   threadPolicy:policy
                    entryPolicy:A2JvmEntryPolicyAuto
                    nativeInput:nativeInput
                          error:error];
}

+ (A2JvmLaunchOutcome)launchWithArgv:(const char *const *_Nullable)argv
                               count:(int)argc
                        threadPolicy:(A2JvmThreadPolicy)policy
                         entryPolicy:(A2JvmEntryPolicy)entryPolicy
                         nativeInput:(const void *_Nullable)nativeInput
                               error:(NSError *_Nullable *_Nullable)error {
    // ---- ① 入参校验（在任何副作用之前）----
    if (argv == NULL || argc <= 0) {
        if (error) *error = [self errorWithCode:A2JvmHostErrorInvalidArgv
                                        message:@"argv 为空或 argc <= 0"];
        return A2JvmLaunchOutcomeFailed;
    }
    for (int i = 0; i < argc; i++) {
        if (argv[i] == NULL) {
            if (error) *error = [self errorWithCode:A2JvmHostErrorInvalidArgv
                                            message:[NSString stringWithFormat:@"argv[%d] 为 NULL", i]];
            return A2JvmLaunchOutcomeFailed;
        }
    }

    // ---- ② JVM-once：已经建过就明确拒绝，不调 native ----
    //   ★不自动重启、不自动回退★：这里返回 AlreadyCreated，由调用方决定是提示
    //   「请重启 App」还是走重启动线（A2LauncherRelaunch）。静默重启会让
    //   「为什么启动一下就要重启」变成一个没人说得清的行为。
    if ([self jvmAlreadyCreated]) {
        if (error) {
            *error = [self errorWithCode:A2JvmHostErrorAlreadyCreated
                                 message:@"本进程已创建过 JVM（进程内只能建一次），本次启动被拒绝"];
        }
        return A2JvmLaunchOutcomeAlreadyCreated;
    }

    // ---- ③ 线程策略：Main 要求调用方已经在主线程 ----
    //   `-XstartOnFirstThread` 的语义是「在 thread 0 上跑」，不是「随便找个线程跑」。
    //   在别的线程上调用会触发 GLFW/SDL 的 thread0 断言（表现为 SIGABRT，栈里
    //   是 Cocoa 的 UI 调用），比直接返回错误难查得多。
    if (policy == A2JvmThreadPolicyMain && !NSThread.isMainThread) {
        if (error) {
            *error = [self errorWithCode:A2JvmHostErrorNotMainThread
                                 message:@"Main 线程策略被非主线程调用（-XstartOnFirstThread 必须在 thread 0）"];
        }
        return A2JvmLaunchOutcomeFailed;
    }

    // ---- ④ native ----
    // ★载荷非空时不许退化★：没有 `launchWithInput` 就明确失败。
    //   静默改成 `launch(argv)` 会丢掉 A2LaunchInput ⇒ R4 少注入 -Duser.dir /
    //   -Duser.home / -Djava.io.tmpdir 三条，而现象是「进游戏了，但存档/配置
    //   写到了别处」—— 这种 bug 在真机上要花几天才定位得到。
    const BOOL needInput = (nativeInput != NULL);
    // ★强制入口那条分支自己就带载荷★：forceEntry 的签名里已经有 nativeInput，
    //   所以「要求 JLI/JNI 且能兑现」时不需要 launchWithInput 也在场
    //   （第一版漏了这个例外，测试当场红：JLI + 载荷被误判成 NativeOpsMissing）。
    const BOOL usingForceEntry = (entryPolicy != A2JvmEntryPolicyAuto);
    if (!usingForceEntry) {
        if (needInput && gA2Ops.launchWithInput == NULL) {
            if (error) {
                *error = [self errorWithCode:A2JvmHostErrorNativeOpsMissing
                                     message:@"带了 native 载荷，但函数表没有 launchWithInput（会丢 -Duser.dir 等注入）"];
            }
            return A2JvmLaunchOutcomeFailed;
        }
        if (!needInput && gA2Ops.launch == NULL && gA2Ops.launchWithInput == NULL) {
            if (error) {
                *error = [self errorWithCode:A2JvmHostErrorNativeOpsMissing
                                     message:@"未注入 native 函数表（A2JvmHostNative 未装配）"];
            }
            return A2JvmLaunchOutcomeFailed;
        }
    }
    // ★入口策略必须兑现，不许退化★：要求 JLI/JNI 但函数表没有 forceEntry 时，
    //   退化成「按 Java 版本分流」会静默换掉启动器 —— Pojav（java-21）本来要 JLI，
    //   却会走 JNI。这种错不报错、崩得很晚，所以在这里明确失败（fail closed）。
    //   取出局部变量再判空：下面调用点因此不必再读一次全局表（也避开「判空后又被改」）。
    int (*forceEntry)(int, const char *const *, const void *, int) = gA2Ops.forceEntry;
    if (entryPolicy != A2JvmEntryPolicyAuto && forceEntry == NULL) {
        if (error) {
            *error = [self errorWithCode:A2JvmHostErrorEntryUnsupported
                                 message:[NSString stringWithFormat:
                                          @"要求入口=%@，但函数表没有 forceEntry（会静默按 JRE 版本分流）",
                                          A2JvmEntryPolicyName(entryPolicy)]];
        }
        return A2JvmLaunchOutcomeFailed;
    }

    // ★先置位再调用★（与 `a2_launch.m` 在 JLI 调用前置位同一理由）：
    //   JLI_Launch 可能在建 VM 之后才失败，那时进程里同样已经有 VM 了；
    //   等返回值再置位，就给了「失败之后再来一次」这个致命窗口。
    gA2HostMarked = YES;
    if (gA2Ops.markCreated != NULL) gA2Ops.markCreated();

    int rc = 0;
    if (entryPolicy != A2JvmEntryPolicyAuto) {
        // 只有这一条分支能保证「入口就是要求的那一个」——上面已确认 forceEntry 非空。
        rc = forceEntry(argc, argv, nativeInput, (int)entryPolicy);
    } else if (needInput) {
        rc = gA2Ops.launchWithInput(argc, argv, nativeInput);
    } else if (gA2Ops.launch != NULL) {
        rc = gA2Ops.launch(argc, argv);
    } else {
        // 只装了带载荷的那一项：载荷恰好为空，等价于原样透传。
        rc = gA2Ops.launchWithInput(argc, argv, NULL);
    }
    if (rc != 0) {
        if (error) {
            *error = [self errorWithCode:A2JvmHostErrorLaunchFailed
                                 message:[NSString stringWithFormat:@"native 建 VM 返回 rc=%d（VM 可能已创建，需重启 App）", rc]];
        }
        return A2JvmLaunchOutcomeFailed;
    }
    return A2JvmLaunchOutcomeOK;
}

+ (A2JvmLaunchOutcome)launchWithRequest:(A2BackendRequest *)request
                                  error:(NSError *_Nullable *_Nullable)error {
    NSArray<NSString *> *argv = [self argvWithRequest:request];
    if (argv.count == 0) {
        if (error) *error = [self errorWithCode:A2JvmHostErrorInvalidArgv message:@"request 无法组成 argv"];
        return A2JvmLaunchOutcomeFailed;
    }

    int argc = 0;
    const char **cargv = [self cArgvWithArray:argv count:&argc];
    if (cargv == NULL) {
        if (error) *error = [self errorWithCode:A2JvmHostErrorInvalidArgv message:@"argv 内存分配失败"];
        return A2JvmLaunchOutcomeFailed;
    }

    // ★argv 必须在调用期间存活★：cargv 里存的是 argv[i].UTF8String 的指针，
    // 数组一旦释放，指针就悬空。ARC 下这个坑很安静（大多数时候内存还没被复用）。
    A2JvmLaunchOutcome outcome = [self launchWithArgv:cargv
                                                count:argc
                                         threadPolicy:request.threadPolicy
                                          entryPolicy:request.entryPolicy
                                          nativeInput:NULL
                                                error:error];
    free((void *)cargv);
    return outcome;
}

#pragma mark - argv

+ (NSArray<NSString *> *)argvWithRequest:(A2BackendRequest *)request {
    if (request.javaHome.length == 0 || request.mainClass.length == 0) return @[];

    NSMutableArray<NSString *> *argv = [NSMutableArray array];
    [argv addObject:[request.javaHome stringByAppendingPathComponent:@"bin/java"]];
    [argv addObjectsFromArray:request.jvmArguments];
    // classpath 为空时仍然给 `-cp ""`：与 `A2LaunchRunner` 的既有形态一致，
    // 少一个 `-cp` 会让 JVM 去用默认的 `.`，那是另一条完全不同的行为。
    [argv addObject:@"-cp"];
    [argv addObject:request.classpath ?: @""];
    [argv addObject:request.mainClass];
    [argv addObjectsFromArray:request.programArguments];
    return [argv copy];
}

+ (const char *_Nullable *_Nullable)cArgvWithArray:(NSArray<NSString *> *)argv
                                             count:(int *_Nullable)outCount {
    if (argv.count == 0) {
        if (outCount) *outCount = 0;
        return NULL;
    }
    NSUInteger n = argv.count;
    const char **cargv = (const char **)calloc(n, sizeof(char *));
    if (cargv == NULL) {
        if (outCount) *outCount = 0;
        return NULL;
    }
    for (NSUInteger i = 0; i < n; i++) {
        cargv[i] = argv[i].UTF8String;
    }
    if (outCount) *outCount = (int)n;
    return cargv;
}

#pragma mark - 错误

+ (NSError *)errorWithCode:(NSInteger)code message:(NSString *)message {
    return [NSError errorWithDomain:A2JvmHostErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @""}];
}

@end
