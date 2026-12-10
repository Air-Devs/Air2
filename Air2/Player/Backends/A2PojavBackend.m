//
//  A2PojavBackend.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2PojavBackend.h"

#import <stdlib.h>

#import "A2PojavArgvBuilder.h"
#import "A2JvmHost.h"
#import "A2BackendCapabilities.h"
#import "A2Log.h"
// ★A2LaunchInput★（Natives/Context，C 结构体）：JLI 定位 libjli 的唯一来源。
//   只 import 头、不引 native 实现 —— 门面仍然只经 A2JvmHost 建 VM（O1）。
#import "a2_launch.h"

NSString *const A2PojavBackendErrorDomain = @"A2PojavBackendErrorDomain";

/// 「是否允许真启动」的注入点。★默认 nil = 关★。
///
/// 用静态变量 + `@synchronized` 而不是实例属性：协调方可能在主线程装配、在启动
/// 线程里读。这是本类**唯一**一处跨线程状态（与 `A2JvmHost` 的函数表同款做法）。
static BOOL (^gA2PojavEnablementProvider)(void) = nil;

@interface A2PojavBackend ()
/// 同步失败时补报一次 `DidFail`（协议没有 `NSError **`，原因只能这么带出去）。
- (void)reportSyncFailure:(A2PojavBackendErrorCode)code
                  message:(NSString *)message
                  onEvent:(nullable void (^)(A2BackendEvent event, NSError *_Nullable error))onEvent;
@end

#pragma mark - 环境注入

/// 把 `request.environment` 写进进程环境。返回成功写入的键数。
///
/// ★为什么必须做、且只在这一层做★：Pojav 的 Java 侧用
/// `System.getenv("POJAV_HOME")` 之类定位游戏目录与 JRE，而 JVM 继承**进程**环境 ——
/// 所以这些键必须在建 VM 之前落到 `environ` 里，晚一步就再也设不进去。
///
/// 副作用是进程级的，但**不会跨启动泄漏**：O1 保证一个进程只建一次 VM，因此这次
/// 写入之后不会再有"另一次启动"被它影响。每一处改动都记进 `changes`（旧值 → 新值），
/// 因为"环境不对"在真机上只能靠这条线索定位（游戏目录变默认值、JRE 找不到）。
static NSUInteger A2ApplyEnvironment(NSDictionary<NSString *, NSString *> *environment,
                                     NSMutableArray<NSString *> *changes) {
    NSUInteger applied = 0;
    for (NSString *key in environment) {
        if (key.length == 0) continue;
        NSString *value = environment[key];
        if (![value isKindOfClass:NSString.class]) continue;
        const char *ck = key.UTF8String;
        const char *cv = value.UTF8String;
        if (ck == NULL || cv == NULL) continue;

        const char *previous = getenv(ck);
        NSString *previousDesc = previous ? @(previous) : @"(未设)";
        if (setenv(ck, cv, 1) == 0) {
            applied++;
            [changes addObject:[NSString stringWithFormat:@"%@: %@ → %@", key, previousDesc, value]];
        } else {
            // 不阻断：单个键设不进去（几乎只有 ENOMEM）不该让整个启动失败，
            // 但必须留痕 —— 否则现象是"游戏目录变成默认值"，跟环境一点关系都看不出来。
            [changes addObject:[NSString stringWithFormat:@"%@: setenv 失败（errno=%d）", key, errno]];
        }
    }
    return applied;
}

#pragma mark - argv → char *const *

/// `NSArray<NSString *>` → 以 NULL 结尾的 C 数组。调用方负责 `A2FreeArgv`。
///
/// 逐项 `strdup`：`A2JvmHost` 的约定是"指针只需在调用期间存活"，但 native 侧
/// 会把 argv 一路传到 `JLI_Launch`，中间层的存活承诺并不明确。与其赌，不如给一份
/// 独立的、生命周期明确的拷贝 —— 这块内存出问题的表现是"启动参数随机乱掉"，无从排查。
static char **A2CreateArgv(NSArray<NSString *> *arguments) {
    NSUInteger count = arguments.count;
    char **argv = calloc(count + 1, sizeof(char *));
    if (argv == NULL) return NULL;
    for (NSUInteger i = 0; i < count; i++) {
        argv[i] = strdup(arguments[i].UTF8String);
        if (argv[i] == NULL) {
            // 中途失败：把已分配的释放掉，返回 NULL（调用方按"没组出来"处理）。
            for (NSUInteger j = 0; j < i; j++) free(argv[j]);
            free(argv);
            return NULL;
        }
    }
    return argv;
}

static void A2FreeArgv(char **argv) {
    if (argv == NULL) return;
    for (size_t i = 0; argv[i] != NULL; i++) free(argv[i]);
    free(argv);
}

#pragma mark -

@implementation A2PojavBackend

+ (void)setEnablementProvider:(BOOL (^)(void))provider {
    @synchronized (self) {
        gA2PojavEnablementProvider = [provider copy];
    }
}

+ (BOOL)a2_isEnabled {
    BOOL (^provider)(void) = nil;
    @synchronized (self) {
        provider = gA2PojavEnablementProvider;
    }
    return provider != nil && provider();
}

#pragma mark - A2GameBackend

- (A2BackendCapabilities *)capabilities {
    // 返回注册表里的**同一份**常量对象：协议要求「两次调用返回等价对象」，
    // 而这里返回的是同一个对象 —— 比"等价"更强，也顺带保证没人能改出一份副本。
    return [A2BackendCapabilities pojavCapabilities];
}

- (BOOL)launchWithRequest:(A2BackendRequest *)request
                  onEvent:(nullable void (^)(A2BackendEvent event, NSError *_Nullable error))onEvent {
    NSParameterAssert(request != nil);

    // ---- ① 装错后端属于编程错误，不是运行期状况 ----
    // 协调方按 `A2BackendPolicy` 选后端再实例化；拿到的 request 与门面不匹配，
    // 说明接线代码写错了。明确报出来，而不是"凑合用自己的能力声明去跑一遍"。
    if (![request.backendID isEqualToString:A2BackendIDPojav]) {
        [self reportSyncFailure:A2PojavBackendErrorWrongBackend
                        message:[NSString stringWithFormat:
                                 @"A2PojavBackend 收到 backendID=%@ 的 request（应为 pojav）",
                                 request.backendID]
                        onEvent:onEvent];
        return NO;
    }

    // ---- ② 开关 ----
    // ★默认关★：这条路上的代码（argv / 环境 / JLI）还没有一次真机启动验证过。
    // 关着的时候一个字节的 native 都不碰 —— 生产行为与接线前逐字相同。
    if (![A2PojavBackend a2_isEnabled]) {
        [self reportSyncFailure:A2PojavBackendErrorDisabled
                        message:@"Pojav 后端已接线但未启用（enablement provider 未注入或返回 NO）"
                        onEvent:onEvent];
        return NO;
    }

    // ---- ③ argv（纯函数 + 八条启动前判据）----
    NSError *argvError = nil;
    A2PojavArgvPlan *plan = [A2PojavArgvBuilder planWithRequest:request error:&argvError];
    if (plan == nil) {
        [self reportSyncFailure:A2PojavBackendErrorInvalidRequest
                        message:argvError.localizedDescription ?: @"request 组不出可用命令行"
                        onEvent:onEvent];
        return NO;
    }

    // ---- ④ 环境（必须在建 VM 之前）----
    NSMutableArray<NSString *> *changes = [NSMutableArray array];
    NSUInteger envCount = A2ApplyEnvironment(request.environment ?: @{}, changes);

    // ---- ⑤ 交给唯一的 JVM 入口 ----
    char **argv = A2CreateArgv(plan.arguments);
    if (argv == NULL) {
        [self reportSyncFailure:A2PojavBackendErrorInvalidRequest
                        message:@"argv 内存分配失败（calloc/strdup 返回 NULL）"
                        onEvent:onEvent];
        return NO;
    }

    // ---- ⑥ 载荷 ----
    // ★两条独立的硬依赖，早期注释把它们混成了一条★（见 ADR-033 / ADR-034）：
    //
    //  ① `input.javaHome` —— JLI 的**入参**。`a2_jli_candidate_paths` 只从它拼
    //     `<home>/lib[/jli]/libjli.dylib`，没有环境变量兜底 ⇒ 空它必然
    //     `A2JLIRCBadArgs` ⇒ `a2_launch` 返回 -14「JLI 入口入参非法」。
    //
    //  ② `input.gameDir` / `input.userHome` / `input.tmpDir` —— native R4 的
    //     **`-D` 注入来源**（`a2_resourcepaths.m:115-120`）。这三项为 nil 时对应
    //     的 `-Duser.dir` / `-Duser.home` / `-Djava.io.tmpdir` 一条都不会下发。
    //     缺 `-Duser.dir` ⇒ `new File(".")` 指向 App 的 cwd；缺 `-Djava.io.tmpdir`
    //     ⇒ `/tmp` 在沙盒里不可写（热力引擎/日志/解压临时文件全走它）。
    //
    // ★为什么现在要填②（ADR-033 时故意留空）★：
    //   ADR-033 留空的理由是「`-D` 已由 `JavaLauncher.m:2005-2019` 自己 push 进 margv，
    //   再填一遍就是同一语义两条来源」。该理由只在 **mainClass = PojavLauncher
    //   （走搬进来的 Java 侧）** 时成立。而协调方当前唯一可行的形态是
    //   **mainClass = A2Entry + `--plan <json>`**（复用包内 air2-launch.jar，
    //   `JavaLauncher` 那 3526 行依赖 Pojav 的 preference/instance 体系，尚未接入）
    //   ⇒ 那种形态下 `JavaLauncher` 一行都不执行，②的三条 `-D` 全缺。
    //   填 ② 对两种形态都安全：形态 A 补上缺失，形态 B 由 R3 按 key 去重（先来的 margv 值胜）。
    //
    // ★为什么仍然不填 `librariesPath` / `lwjglDir` / `frontJar`★：
    //   那三项是 R4 **重算 classpath** 的输入，而权威 classpath 已在 margv 的 `-cp` 里
    //   （`a2_launch.m` 的 R4 段会逐项对齐，集合不一致 ⇒ BLOCK 启动）。
    //   让 R4 用另一份输入重算一份，等于把「唯一拼装点」变成两个 —— 正是它要防的。
    A2LaunchInput input = { nil, nil, nil, nil, nil, nil, nil, nil };
    input.javaHome = request.javaHome;
    // 与 `A2LaunchSession.m:803-805` 同口径（Documents / NSTemporaryDirectory）——
    // 这两处取的都是系统 API 的唯一答案，不存在"两个真相"，但口径必须一致，
    // 否则同一个版本换后端跑，`user.dir` 会指向两个不同目录。
    input.gameDir  = (request.gameDir.length > 0) ? request.gameDir : nil;
    input.userHome = request.dataHome.length > 0
        ? request.dataHome
        : [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    input.tmpDir   = NSTemporaryDirectory();

    // 门面自己再判一次：argv builder 已经拒过空 javaHome，但那条判据若被将来改动放宽，
    // 这里漏下去的症状是 native 侧 -14「JLI 入口入参非法」——离现场太远。fail closed。
    if (input.javaHome.length == 0) {
        A2FreeArgv(argv);
        [self reportSyncFailure:A2PojavBackendErrorInvalidRequest
                        message:@"request.javaHome 为空：JLI 无法定位 libjli（<home>/lib/jli/libjli.dylib）"
                        onEvent:onEvent];
        return NO;
    }

    NSError *hostError = nil;
    A2JvmLaunchOutcome outcome = [A2JvmHost launchWithArgv:(const char *const *)argv
                                                    count:(int)plan.arguments.count
                                             threadPolicy:request.threadPolicy
                                              entryPolicy:request.entryPolicy
                                              nativeInput:&input
                                                    error:&hostError];
    A2FreeArgv(argv);

    // 判据行：真机上"起不来"的第一份证据就是这一行（含 env 改动与 argv 摘要）。
    // ★走 A2Log 而不是 NSLog★：与诊断层同一通道；单文件模式下两者都进 lastlog.txt，
    //   但只有 A2Log 这一条在"stderr 尚未归档"时也不会丢（判据行丢了 = 白测一轮）。
    // 判据行：真机上"起不来"的第一份证据就是这一行（含 env 改动与 argv 摘要）。
    // ★走 A2Log 而不是 NSLog★：与诊断层同一通道；单文件模式下两者都进 lastlog.txt，
    //   但只有 A2Log 这一条在"stderr 尚未归档"时也不会丢（判据行丢了 = 白测一轮）。
    // ★`paths=n/3`★：gameDir / userHome / tmpDir 三项里填了几项（见 ⑥）。三项全填是
    //   形态 A 的要求；只有 1 项（javaHome）而 `paths=0/3` 说明调用方给的 request 缺
    //   gameDir/dataHome —— 那不是崩溃，症状是「存档写到别处 / 临时目录不可写」，离现场很远。
    const int pathCount = (input.gameDir.length > 0 ? 1 : 0)
                        + (input.userHome.length > 0 ? 1 : 0)
                        + (input.tmpDir.length > 0 ? 1 : 0);
    [A2Log criterion:@"[POJAV-BACKEND] launch argc=%lu env=%lu entry=%@ payload=%d paths=%d/3 outcome=%ld "
     @"notes=[%@] env=[%@]",
     (unsigned long)plan.arguments.count, (unsigned long)envCount,
     A2JvmEntryPolicyName(request.entryPolicy), 1 /* payload: 一定带 javaHome，见 ⑥ */,
     pathCount, (long)outcome,
     [plan.notes componentsJoinedByString:@"; "],
     [changes componentsJoinedByString:@"; "]];

    if (outcome == A2JvmLaunchOutcomeOK) {
        if (onEvent) onEvent(A2BackendEventDidLaunch, nil);
        return YES;
    }

    if (outcome == A2JvmLaunchOutcomeAlreadyCreated) {
        // ★不是失败★：本进程已建过 VM。协议没有"需重启"这个事件，用 DidFail 承载
        // 原因文本，并把该走哪条路写清楚 —— 否则 UI 只会显示"未知错误"。
        [self reportSyncFailure:A2PojavBackendErrorAlreadyCreated
                        message:@"本进程已经建过 JVM，本次没有启动。请重启 App 后再进入游戏"
                        onEvent:onEvent];
        return NO;
    }

    [self reportSyncFailure:A2PojavBackendErrorLaunchFailed
                    message:hostError.localizedDescription ?: @"JVM 启动失败（rc != 0）"
                    onEvent:onEvent];
    return NO;
}

- (void)requestStop {
    // 幂等且无状态。★刻意不在这里做「标记已停止」★：JVM 归 host，会话状态归
    // `A2BackendSession`，后端再存一份就是第三份真相。
    //
    // 注意：Pojav 的 JLI_Launch 在调用线程里阻塞跑完主类（`threadPolicy=Main`），
    // 也就是说"停"在 JLI 语义下**没有单独入口** —— 只能等 main 返回或杀进程。
    // 真要支持它需要 SurfaceViewController 的 surface 销毁（Phase 5 / S7），这里不假装。
}

#pragma mark - 同步失败的上报

/// 同步失败同时补一次 `DidFail`。
///
/// ★这是协议里的一个已知缺口，不是随手多写一行★：`launchWithRequest:onEvent:`
/// 只有 BOOL 返回值，没有 `NSError **`。返回 `NO` 时协调方拿不到**原因**，
/// 只能显示一句"未知错误"；而这里的原因恰恰是必须能显示给用户的那一类
/// （「该版本需要 Pojav 后端，但后端未启用」）。
///
/// 约定（协调方按此处理，别让它变成两套语义）：
///   · **以返回值为准**：`NO` = 本次没有启动，不要进入"等待事件"的状态；
///   · 事件只用于取 `error` 显示原因，**不得**据此再触发一次失败流程/重启。
/// 将来若给协议加 `NSError **`，这个补报就可以删掉 —— 那才是干净解。
- (void)reportSyncFailure:(A2PojavBackendErrorCode)code
                  message:(NSString *)message
                  onEvent:(nullable void (^)(A2BackendEvent event, NSError *_Nullable error))onEvent {
    if (onEvent == nil) return;
    NSError *error = [NSError errorWithDomain:A2PojavBackendErrorDomain
                                         code:code
                                     userInfo:@{ NSLocalizedDescriptionKey : message ?: @"" }];
    onEvent(A2BackendEventDidFail, error);
}

#pragma mark - 诊断

- (NSString *)statusLine {
    A2BackendCapabilities *caps = self.capabilities;
    return [NSString stringWithFormat:
            @"[POJAV-BACKEND] wired=YES armed=%d thread=%@ entry=%@ java=%@",
            [A2PojavBackend a2_isEnabled] ? 1 : 0,
            caps.threadPolicy == A2JvmThreadPolicyMain ? @"main" : @"dedicated",
            A2JvmEntryPolicyName(caps.entryPolicy),
            [[[caps.javaMajors allObjects] sortedArrayUsingSelector:@selector(compare:)]
                componentsJoinedByString:@","]];
}

@end
