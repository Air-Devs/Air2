//
//  A2JvmHost.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  ★ADR-026 / O1★ 进程级 JVM 的**唯一所有者**。
//
//  ## 它解决的不是"接口缺失"，是"两个所有者"
//
//  自研链的 `a2_launch.m` 有一个 `gA2JvmCreated`，Pojav 的 `JavaLauncher.m` 有一个
//  `gJvmUsedInProcess`。两份标记各自为政的后果不是"多一行代码"，而是：
//  自研建过 VM 之后切到 Pojav，Pojav 认为"没建过"⇒ 再建一次 ⇒ `JNI_EEXIST` /
//  SIGTRAP。这类 bug 无法靠加锁解决，只能靠**一个资源一个所有者**。
//
//  ## 为什么 native 依赖要被抽成函数表
//
//  `a2_launch_jvm_with_argv` 一旦被直接调用，"两次启动第二次被拦"这条断言就只能
//  上真机验。而这条恰恰是最容易在重构里悄悄失效、且失效后果最严重（必崩）的一条。
//  抽成表之后，`tests/Backend` 用一个假 launch 就能把它钉死，真机只用来验"能启动"。
//
//  生产环境的函数表由 `Air2/Bridge/A2JvmHostNative.m` 装配（Bridge 是唯一贴 Natives
//  的层，见 ADR-002）；本文件因此不 import 任何 Natives 头。
//
//  ## 线程策略
//
//  `A2JvmThreadPolicy` 由 policy 决定并写进 request，后端无权改（ADR-026 §5.2）。
//  本类只负责**兑现**：`Main` 策略要求在调用线程上直接跑，若当前不是主线程就明确
//  失败 —— 而不是偷偷 dispatch 到主队列。「偷偷换个线程跑 4000 行 JVM 初始化」
//  正是上一代最难查的一类问题。
//

#import <Foundation/Foundation.h>
#import "A2BackendRequest.h"

NS_ASSUME_NONNULL_BEGIN

/// host 的错误域。
FOUNDATION_EXPORT NSString *const A2JvmHostErrorDomain;

/// `error.code` 取值。
typedef NS_ENUM(NSInteger, A2JvmHostErrorCode) {
    /// argv 为空 / argc <= 0 / argv 里有 NULL。
    A2JvmHostErrorInvalidArgv = 1,
    /// 没有注入 native 函数表（生产环境说明 `A2JvmHostNative` 没被链接或没被调用）。
    A2JvmHostErrorNativeOpsMissing = 2,
    /// `Main` 策略被非主线程调用。
    A2JvmHostErrorNotMainThread = 3,
    /// native 建 VM 返回非 0。
    A2JvmHostErrorLaunchFailed = 4,
    /// 本进程已建过 VM，本次被拒（★不是失败★，UI 应引导重启而不是报错）。
    A2JvmHostErrorAlreadyCreated = 5,
};

/// 一次启动的结论。★不要用 BOOL★：「已建过」不等于「失败」——前者要引导用户
/// 重启 App，后者要显示错误原因。压成 BOOL 之后这两种情况只能靠 message 区分。
typedef NS_ENUM(NSInteger, A2JvmLaunchOutcome) {
    A2JvmLaunchOutcomeOK = 0,
    /// 本进程已经建过 VM（或已经尝试过），本次**没有**调用 native。
    A2JvmLaunchOutcomeAlreadyCreated = 1,
    /// 校验失败或 native 返回非 0。
    A2JvmLaunchOutcomeFailed = 2,
};

/// native 依赖表。生产环境填 `a2_launch_*` 的真实函数（见 `A2JvmHostNative`）。
/// 任一项为 NULL 表示"这一项不可用"，host 会按缺失处理而不是崩。
typedef struct {
    /// `int a2_launch_jvm_with_argv(int argc, const char *const argv[])`。
    /// ★只够 Pojav 用★：Pojav 的路径全在 argv 的 `-D` 里，不需要额外载荷。
    int  (*_Nullable launch)(int argc, const char *const argv[]);
    /// 同一次调用 + 一个**不透明载荷**（self 链要传 `A2LaunchInput`）。
    ///
    /// 为什么必须有这一项：native 的入口是 3 参数，第三个是 `A2LaunchInput`，
    /// 里面装着 `gameDir/userHome/tmpDir/librariesPath/lwjglDir/frontJar`。
    /// R4 靠它注入 `-Duser.dir` / `-Duser.home` / `-Djava.io.tmpdir` —— 真机 B1
    /// 的 45 条 options 里第 41/42/43 条正是这三条（见 docs/baseline）。传 NULL
    /// 不会报错，只会让游戏目录变成 JVM 的默认值，症状是「存档不见了」。
    ///
    /// `nativeInput` 的类型由 Bridge 解释（这里只能是 `const void *`：
    /// ADR-002 规定 Player 层不贴 Natives，能贴的只有 Bridge）。
    int  (*_Nullable launchWithInput)(int argc, const char *const argv[],
                                      const void *_Nullable nativeInput);
    /// `int a2_launch_jvm_created(void)`。
    BOOL (*_Nullable created)(void);
    /// `void a2_launch_mark_jvm_created(void)`。
    void (*_Nullable markCreated)(void);
} A2JvmHostNativeOps;

@interface A2JvmHost : NSObject

/// 注入 native 函数表。★必须在第一次启动前调用一次★（`A2JvmHostNative` 在
/// `+load` 之外显式装配，避免静态初始化顺序问题）。
+ (void)setNativeOps:(A2JvmHostNativeOps)ops;

/// 当前函数表（测试用）。
+ (A2JvmHostNativeOps)nativeOps;

/// 本进程是否已建过 VM。★唯一真值来源★：native 的 `a2_launch_jvm_created()`。
/// native 未注入时退化为 host 自己的记账（避免"没注入就当没建过"导致二次建 VM）。
+ (BOOL)jvmAlreadyCreated;

/// 启动 JVM（★全工程唯一调用 `a2_launch_jvm_with_argv` 的地方★）。
///
/// @param argv   含 `argv[0]`（`<javaHome>/bin/java`）。指针只需在调用期间有效。
/// @param argc   条目数。
/// @param policy `Dedicated` = native 内部自建大栈线程（现有行为）；
///                `Main` = 在当前线程上跑，且要求当前是主线程。
+ (A2JvmLaunchOutcome)launchWithArgv:(const char *const *_Nullable)argv
                               count:(int)argc
                        threadPolicy:(A2JvmThreadPolicy)policy
                               error:(NSError *_Nullable *_Nullable)error;

/// 同上，但携带 native 侧载荷（`A2LaunchInput` 的地址，由 Bridge 解释）。
///
/// ★self 链切换时**必须**用这个入口★。`nativeInput` 为 NULL 时行为与上一个方法
/// 完全相同；非 NULL 但函数表没有 `launchWithInput` 时**明确失败**，不会退化成
/// 「静默丢掉载荷」—— 那会让 `-Duser.dir` 等三条消失，而现象是游戏存到别处去。
+ (A2JvmLaunchOutcome)launchWithArgv:(const char *const *_Nullable)argv
                               count:(int)argc
                        threadPolicy:(A2JvmThreadPolicy)policy
                         nativeInput:(const void *_Nullable)nativeInput
                               error:(NSError *_Nullable *_Nullable)error;

/// Pojav 链入口：把 request 拆成 argv 后走 `launchWithArgv:`，
/// 因此两个后端共享同一套 JVM 生命周期代码（O1 的全部意义）。
+ (A2JvmLaunchOutcome)launchWithRequest:(A2BackendRequest *)request
                                  error:(NSError *_Nullable *_Nullable)error;

/// request → argv。★纯函数，不碰 native、不记账★，因此可以单独测黄金串。
///
/// 形态：`<javaHome>/bin/java` + jvmArguments + `-cp` + classpath + mainClass
///       + programArguments。
/// 与 `A2LaunchRunner` 的自研链形态**一致**（同一套 JVM 语义），但自研链的 argv
/// 仍由 `A2LaunchRunner` 自己产出 —— 重写一段已经清晰且能跑的代码只会引入回归。
+ (NSArray<NSString *> *)argvWithRequest:(A2BackendRequest *)request;

/// 把 argv 转成 C 数组。调用方负责 `free()` 返回值；元素指针指向入参数组的
/// UTF8String，因此**原数组必须在调用期间存活**（这是 ARC 下最容易踩的一个坑）。
/// @return NULL 表示分配失败或入参为空。
+ (const char *_Nullable *_Nullable)cArgvWithArray:(NSArray<NSString *> *)argv
                                             count:(int *_Nullable)outCount;

/// ★测试专用★：清掉记账与函数表。生产代码不得调用。
+ (void)resetForTesting;

@end

NS_ASSUME_NONNULL_END
