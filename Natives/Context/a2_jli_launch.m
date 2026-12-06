// ============================================================================
// Natives/Context/a2_jli_launch.m
// ★ [JLI-LAUNCH] dlopen(libjli) → dlsym(JLI_Launch) → 调用（实现）
// ----------------------------------------------------------------------------
// 调用约定（与老线验过的那条一致，逐项说明「为什么」）：
//   · dlopen 用 RTLD_GLOBAL：libjli 之后要自己去 dlopen libjvm 并让 JNI 符号互相可见，
//     RTLD_LOCAL 会把符号表关在本镜像内（老线同款）。
//   · 调前 setenv("INTERNAL_JLI_PATH", <选中的 libjli>)：libjli 靠它定位自身/同源目录，
//     而不是去算「主可执行文件路径」（iOS 上那是 Air2.app/Air2，推出错的 java.home）。
//   · 调前把 SIGSEGV/SIGBUS/SIGILL/SIGFPE/SIGPIPE/SIGTRAP 复位为 SIG_DFL：
//     HotSpot 要用 SIGSEGV 做隐式空指针检查/安全点轮询，App 的崩溃兜底 handler 占着它就停在那儿。
//   · argv 里的 C 字符串必须活到 JLI_Launch 返回：本函数用 strong 的 NSArray 强引用每条
//     NSString，再由它取 UTF8String —— 不依赖 autorelease pool 什么时候 drain（悬垂指针 = 随机崩）。
//   · 14 个实参：jargs/appclasspath 全空（classpath 走 argv 的 -cp），版本串仅 Java 8 布局有意义
//     （Java 17+ 忽略），cpwildcard=JNI_TRUE（允许 `<dir>/*`），ergo=JNI_TRUE。
// ============================================================================
#import "a2_jli_launch.h"
#import "a2_log.h"        // 判据行统一出口（J1/J2/J3 默认可见）
#import "a2_signal_guard.h"   // a2_vm_reset_signal_handlers（与 JNI 路径共用同一份复位实现）

#include <dlfcn.h>
#include <limits.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <mach/mach.h>
#include <mach/arm/thread_status.h>

#include "jni.h"          // jboolean / JNI_TRUE / JNI_FALSE（含 include_directories 的 Natives/）

// JLI_Launch 的函数签名（OpenJDK 启动器导出，Java 8 与 9+ 一致）：
//   argc/argv                 完整 java 命令行（argv[0] = java 可执行路径）
//   jargc/jargv               JAVA_ARGS 区（我们不用 ⇒ 0/NULL）
//   appclassc/appclassv       app classpath 区（同上 ⇒ 0/NULL，classpath 走 -cp）
//   fullversion/dotversion    版本串（Java 17+ 忽略，Java 8 布局用它做 ergonomics）
//   pname/lname               程序名/启动器名
//   javaargs/cpwildcard/javaw/ergo  启动器策略位
typedef jint (*a2_jli_launch_fn)(int argc, const char **argv,
                                 int jargc, const char **jargv,
                                 int appclassc, const char **appclassv,
                                 const char *fullversion, const char *dotversion,
                                 const char *pname, const char *lname,
                                 jboolean javaargs, jboolean cpwildcard,
                                 jboolean javaw, jint ergo);

// ★macOS JLI 二段式状态★（见文件末尾 a2_jli_launch_raw 的说明）：
//   第一次 JLI_Launch 不会建 VM，而是 dlsym(RTLD_DEFAULT,"main") 在 pthread 上
//   回调宿主 main。宿主 main 必须识别这次回调、用回调 argv 再调一次 JLI_Launch。
//   这里记录第一次调用的 javaHome + pending 标志，供 main() 的钩子读取。
static char gA2JLIJavaHome[PATH_MAX];
static volatile int gA2JLIPendingReentry = 0;

// ★二段式第二次 JLI_Launch 的卡死探针★：JLI 路径没有 a2_vmloader 的心跳/栈抓取，
//   真机上「阶段7 等待游戏画面」但没有 Java 日志时，靠它在 20s 后指出卡在哪。
static mach_port_t gA2JLIThreadPort = MACH_PORT_NULL;
static atomic_int gA2JLIInFlight = 0;

static const char *a2_jli_short_image(uintptr_t addr, Dl_info *info, long *offsetOut) {
    if (addr == 0 || dladdr((void *)addr, info) == 0) {
        if (offsetOut) *offsetOut = 0;
        return "?";
    }
    const char *path = info->dli_fname ?: "?";
    const char *slash = strrchr(path, '/');
    if (offsetOut) *offsetOut = (long)(addr - (uintptr_t)info->dli_fbase);
    return slash ? slash + 1 : path;
}

// 枚举进程内所有线程，打印「栈里含 libjvm/libjli/JavaMain」的那条（就是 Java main 线程）。
// JLI 线程本身停在 ContinueInNewThread0（等 Java main 返回），不是它卡住。
static void a2_jli_dump_java_thread(void) {
    thread_act_array_t threads = NULL;
    mach_msg_type_number_t count = 0;
    if (task_threads(mach_task_self(), &threads, &count) != KERN_SUCCESS) {
        a2_log_criterion(@"[A2JVM] J4d 线程枚举失败");
        return;
    }
    thread_t self = pthread_mach_thread_np(pthread_self());
    for (mach_msg_type_number_t i = 0; i < count; i++) {
        thread_t th = threads[i];
        if (th == self) continue;
        thread_suspend(th);
        arm_thread_state64_t st;
        mach_msg_type_number_t cnt = ARM_THREAD_STATE64_COUNT;
        kern_return_t kr = thread_get_state(th, ARM_THREAD_STATE64,
                                            (thread_state_t)&st, &cnt);
        if (kr != KERN_SUCCESS) {
            thread_resume(th);
            continue;
        }
        uintptr_t frames[16] = {0};
        int nframes = 0;
        uintptr_t frameFP = (uintptr_t)st.__fp;
        for (int depth = 0; depth < 16 && frameFP != 0; depth++) {
            uintptr_t *rec = (uintptr_t *)frameFP;
            uintptr_t nextFP = rec[0];
            uintptr_t retAddr = rec[1];
            if (retAddr == 0) break;
            frames[nframes++] = retAddr;
            if (nextFP <= frameFP) break;
            frameFP = nextFP;
        }
        BOOL interesting = NO;
        for (int j = 0; j < nframes; j++) {
            Dl_info fi = {0};
            if (dladdr((void *)frames[j], &fi) == 0) { interesting = YES; break; }
            const char *fname = fi.dli_fname ?: "";
            const char *sname = fi.dli_sname ?: "";
            if (strstr(fname, "libjvm") || strstr(fname, "libjli") ||
                strstr(sname, "JavaMain") || strstr(sname, "JavaCalls")) {
                interesting = YES; break;
            }
        }
        if (interesting) {
            a2_log_criterion(@"[A2JVM] J4d Java 线程候选 thread#%u pc=0x%lx lr=0x%lx sp=0x%lx fp=0x%lx",
                             (unsigned)i, (unsigned long)(uintptr_t)st.__pc,
                             (unsigned long)(uintptr_t)st.__lr,
                             (unsigned long)(uintptr_t)st.__sp,
                             (unsigned long)(uintptr_t)st.__fp);
            for (int j = 0; j < nframes; j++) {
                Dl_info fi = {0};
                long foff = 0;
                const char *fimg = a2_jli_short_image(frames[j], &fi, &foff);
                a2_log_criterion(@"[A2JVM]   jframe#%d ret=0x%lx (%s+%ld sym=%s)",
                                 j, (unsigned long)frames[j], fimg, foff, fi.dli_sname ?: "?");
            }
        }
        thread_resume(th);
    }
    if (threads) {
        vm_deallocate(mach_task_self(), (vm_address_t)threads,
                      (vm_size_t)(count * sizeof(thread_t)));
    }
}

static void *a2_jli_stuck_probe(void *ctx) {
    (void)ctx;
    for (int waited = 0; waited < 20; waited += 2) {
        sleep(2);
        if (atomic_load(&gA2JLIInFlight) == 0) return NULL;
    }
    if (gA2JLIThreadPort == MACH_PORT_NULL) return NULL;
    thread_suspend(gA2JLIThreadPort);
    arm_thread_state64_t st;
    mach_msg_type_number_t cnt = ARM_THREAD_STATE64_COUNT;
    kern_return_t kr = thread_get_state(gA2JLIThreadPort, ARM_THREAD_STATE64,
                                        (thread_state_t)&st, &cnt);
    if (kr == KERN_SUCCESS) {
        uintptr_t pc = (uintptr_t)st.__pc, lr = (uintptr_t)st.__lr;
        Dl_info ipc = {0}, ilr = {0};
        long offPC = 0, offLR = 0;
        const char *imgPC = a2_jli_short_image(pc, &ipc, &offPC);
        const char *imgLR = a2_jli_short_image(lr, &ilr, &offLR);
        a2_log_criterion(@"[A2JVM] J4c 二段式卡住(20s)：pc=0x%lx (%s+%ld sym=%s) lr=0x%lx (%s+%ld sym=%s) sp=0x%lx fp=0x%lx",
                         (unsigned long)pc, imgPC, offPC, ipc.dli_sname ?: "?",
                         (unsigned long)lr, imgLR, offLR, ilr.dli_sname ?: "?",
                         (unsigned long)(uintptr_t)st.__sp, (unsigned long)(uintptr_t)st.__fp);
        uintptr_t frameFP = (uintptr_t)st.__fp;
        for (int depth = 0; depth < 12 && frameFP != 0; depth++) {
            uintptr_t *rec = (uintptr_t *)frameFP;
            uintptr_t nextFP = rec[0];
            uintptr_t retAddr = rec[1];
            if (retAddr == 0) break;
            Dl_info fi = {0};
            long foff = 0;
            const char *fimg = a2_jli_short_image(retAddr, &fi, &foff);
            a2_log_criterion(@"[A2JVM]   frame#%d ret=0x%lx (%s+%ld sym=%s)",
                             depth, (unsigned long)retAddr, fimg, foff, fi.dli_sname ?: "?");
            if (nextFP <= frameFP) break;
            frameFP = nextFP;
        }
    } else {
        a2_log_criterion(@"[A2JVM] J4c 二段式卡住(20s)：thread_get_state 失败 kr=%d", (int)kr);
    }
    thread_resume(gA2JLIThreadPort);
    // JLI 线程停在 ContinueInNewThread0 是「等 Java main 返回」，不是 VM 没建出来。
    // 先枚举 Java main 线程的 native 栈（不依赖 SIGQUIT 是否被调试器吞掉），
    // 再补发 SIGQUIT 让 HotSpot 打 Java 栈（若系统允许）。
    a2_jli_dump_java_thread();
    a2_log_criterion(@"[A2JVM] J4c 发送 SIGQUIT ⇒ 请 JVM 打印 Full thread dump（看 Java main 卡在哪个类/锁）");
    kill(getpid(), SIGQUIT);
    return NULL;
}

int a2_vm_launch_with_jli(NSString *javaHome,
                          NSArray<NSString *> *argv,
                          NSString *classpath,
                          NSString *mainClass,
                          int *outJLIRC) {
    if (outJLIRC) *outJLIRC = 0;
    if (javaHome.length == 0 || argv.count == 0 || mainClass.length == 0) {
        a2_log_criterion(@"[A2JVM] J1 dlopen libjli 未尝试：入参非法（javaHome=%@ argv=%lu main=%@）",
                         javaHome.length ? javaHome : @"(空)",
                         (unsigned long)argv.count,
                         mainClass.length ? mainClass : @"(空)");
        return A2JLIRCBadArgs;
    }

    // 1) 定位 + dlopen libjli（Java 8 布局优先，9+ 布局兜底）
    NSArray<NSString *> *candidates = a2_jli_candidate_paths(javaHome);
    NSString *libjliPath = a2_jli_resolve_libjli(javaHome);
    if (libjliPath.length == 0) {
        a2_log_criterion(@"[A2JVM] J1 dlopen libjli 失败：候选路径都不存在（javaHome=%@ 候选=%@）",
                         javaHome, [candidates componentsJoinedByString:@" | "]);
        return A2JLIRCDlopenFailed;
    }

    // HotSpot 需要自己接管这些信号：在 dlopen/建 VM 之前就复位（App 崩溃兜底不挡路）
    a2_vm_reset_signal_handlers();

    setenv("INTERNAL_JLI_PATH", libjliPath.UTF8String, 1);
    // ★2026-12-05 Java 8 Mirror 单变量实验★
    //   Corretto 8u472 的 DeviceRequiresTXMWorkaround() 先 dlsym("DeviceHasTXM")；
    //   App 没导出该符号，于是退到 getenv("XNU_HAS_TXM")。
    //   不置 1 ⇒ false ⇒ Mirror 退回普通 mmap（lastlog-63 的 mapping at 就是这样来的）。
    //   只对 Java 8 置位；其它版本清掉，避免改变已通过的 17/21/25 路径。
    if ([javaHome containsString:@"java-8"]) {
        setenv("XNU_HAS_TXM", "1", 1);
        a2_log_criterion(@"[A2JVM] J1b XNU_HAS_TXM=1（Java 8 mirror → StikJIT 真 JIT 区）");
    } else {
        unsetenv("XNU_HAS_TXM");
    }
    dlerror();                                        // 清陈旧错误，保证下面 dlerror() 说的就是本次
    void *libjli = dlopen(libjliPath.UTF8String, RTLD_GLOBAL);
    if (libjli == NULL) {
        const char *err = dlerror();
        a2_log_criterion(@"[A2JVM] J1 dlopen libjli 失败 path=%@ err=%s",
                         libjliPath, err ? err : "(dlerror 无输出)");
        return A2JLIRCDlopenFailed;
    }
    a2_log_criterion(@"[A2JVM] J1 dlopen libjli ok path=%@", libjliPath);

    // 2) 取 JLI_Launch
    a2_jli_launch_fn launch = (a2_jli_launch_fn)dlsym(libjli, "JLI_Launch");
    if (launch == NULL) {
        const char *err = dlerror();
        a2_log_criterion(@"[A2JVM] J1 dlopen libjli 失败：dlsym(JLI_Launch) 缺失 path=%@ err=%s",
                         libjliPath, err ? err : "(dlerror 无输出)");
        return A2JLIRCDlsymFailed;
    }

    // 3) 组 C argv：★字符串生命周期★
    //    strong 的 keep 持有每条 NSString（先 copy，防调用方回头改可变数组），
    //    cargv 里的指针指向这些 NSString 的 UTF-8 缓冲 ⇒ 只要 keep 活着就有效，
    //    与 autorelease pool 何时 drain 无关；keep 在本函数返回后才释放（> JLI_Launch 返回）。
    NSArray<NSString *> *keep = [argv copy];
    const NSUInteger n = keep.count;
    const char **cargv = (const char **)calloc(n + 1, sizeof(char *));
    if (cargv == NULL) {
        a2_log_criterion(@"[A2JVM] J1 dlopen libjli 失败：argv 分配失败（%lu 条）", (unsigned long)n);
        return A2JLIRCBadArgs;
    }
    for (NSUInteger i = 0; i < n; i++) {
        // UTF8String 非 NULL：NSString 非空即返回 C 串；空串也会返回 ""（保留原样）
        cargv[i] = keep[i].UTF8String ?: "";
    }
    cargv[n] = NULL;   // 防御：JLI 不该依赖它（argc 已给），但让越界读停在 NULL 上

    // 4) ★J2 判据行：在【进入调用前】打印★ ——
    //    JLI_Launch 一旦成功接管就（正常情况下）不再返回本进程；若它内部卡住/崩溃，
    //    这行是唯一能证明「已经进了 JLI」（而不是还停在我们自己的准备阶段）的证据。
    a2_log_criterion(@"[A2JVM] J2 JLI_Launch 已调用 argv=%lu classpathLen=%lu main=%@",
                     (unsigned long)n, (unsigned long)classpath.length, mainClass);

    // ★二段式预备★ libjli 会在第一次调用里回调宿主 main；先记下 javaHome，
    //   回调时 main() 用 a2_jli_reentry_if_pending() 再调一次 JLI_Launch。
    if (javaHome.length > 0) {
        snprintf(gA2JLIJavaHome, sizeof(gA2JLIJavaHome), "%s", javaHome.UTF8String);
        gA2JLIPendingReentry = 1;
    }

    jint rc = launch((int)n, cargv,
                     0, NULL,                 // jargc/jargv：JAVA_ARGS 区（不用）
                     0, NULL,                 // appclassc/appclassv（classpath 走 argv 的 -cp）
                     "1.8.0-internal", "1.8", // fullversion / dotversion（Java 17+ 忽略）
                     "java", "openjdk",       // pname / lname
                     JNI_FALSE,               // javaargs
                     JNI_TRUE,                // cpwildcard：允许 classpath 里的 `<dir>/*`
                     JNI_FALSE,               // javaw（仅 Windows 有意义）
                     JNI_TRUE);               // ergo

    // 5) 走到这里 = 主类 main 已结束（或启动器提前返回）⇒ J3 属「退出时」事件，非卡死判据
    a2_log_criterion(@"[A2JVM] J3 JLI_Launch 返回 rc=%d（主类 main 已结束；本行只在退出时出现）", (int)rc);

    if (outJLIRC) *outJLIRC = (int)rc;
    free(cargv);
    return A2JLIRCCalled;
}

// ★2026-11-07 macOS JLI 二段式启动★
//   JLI_Launch 在 macOS 上第一次调用不会建 VM：它 dlsym(RTLD_DEFAULT,"main") 把宿主
//   main 用 java 参数再调一次，第二次调用 JLI_Launch 才真正建 VM。
//   ⇒ 宿主 main 被回调时，必须用回调进来的 argv 再调一次本函数。
//   入参 argv[0] 形如 "<javaHome>/bin/java"；javaHome 由调用方剥离 /bin/java 得到。
int a2_jli_launch_raw(const char *javaHomePath, int argc, const char **argv) {
    if (javaHomePath == NULL || argc <= 0 || argv == NULL) {
        return A2JLIRCBadArgs;
    }
    char libjli[PATH_MAX];
    snprintf(libjli, sizeof(libjli), "%s/lib/jli/libjli.dylib", javaHomePath);
    void *h = dlopen(libjli, RTLD_GLOBAL);
    if (h == NULL) {
        snprintf(libjli, sizeof(libjli), "%s/lib/libjli.dylib", javaHomePath);
        h = dlopen(libjli, RTLD_GLOBAL);
    }
    if (h == NULL) {
        a2_log_criterion(@"[A2JVM] J4 二段式：dlopen libjli 失败 path=%s", javaHomePath);
        return A2JLIRCDlopenFailed;
    }
    a2_jli_launch_fn launch = (a2_jli_launch_fn)dlsym(h, "JLI_Launch");
    if (launch == NULL) {
        a2_log_criterion(@"[A2JVM] J4 二段式：dlsym(JLI_Launch) 失败");
        return A2JLIRCDlsymFailed;
    }
    // ★2026-11-07★ 二段式这次调用要去掉 -XstartOnFirstThread：
    //   它的语义是「在第一条线程(主线程)上建 VM」，而主线程此刻在 UIKit runloop 里，
    //   VM 会一直等它让出 ⇒ 卡死在建 VM。这里过滤掉，让 VM 在 libjli 的线程上建。
    const char *filtered[256];
    int fcount = 0;
    for (int i = 0; i < argc && fcount < 255; i++) {
        if (argv[i] != NULL && strcmp(argv[i], "-XstartOnFirstThread") == 0) {
            continue;
        }
        filtered[fcount++] = argv[i];
    }
    filtered[fcount] = NULL;
    a2_log_criterion(@"[A2JVM] J4 二段式：第二次调用 JLI_Launch（argc=%d→%d，已去掉 -XstartOnFirstThread）",
                     argc, fcount);
    // Java 的 -verbose:class 走 stdout；把 stdout 接到 A2Log 已重定向的 stderr，
    // 否则建 VM 期间最后的「加载到哪个类」在 lastlog 里看不到。
    dup2(STDERR_FILENO, STDOUT_FILENO);
    gA2JLIThreadPort = pthread_mach_thread_np(pthread_self());
    atomic_store(&gA2JLIInFlight, 1);
    pthread_t probe;
    pthread_attr_t probeAttr;
    pthread_attr_init(&probeAttr);
    pthread_attr_setdetachstate(&probeAttr, PTHREAD_CREATE_DETACHED);
    if (pthread_create(&probe, &probeAttr, a2_jli_stuck_probe, NULL) != 0) {
        a2_log_criterion(@"[A2JVM] J4c 二段式卡死探针启动失败（不影响启动）");
    }
    pthread_attr_destroy(&probeAttr);
    int rc = (int)launch(fcount, (const char **)filtered, 0, NULL, 0, NULL,
                         "1.8.0-internal", "1.8", "java", "openjdk",
                         JNI_FALSE, JNI_TRUE, JNI_FALSE, JNI_TRUE);
    atomic_store(&gA2JLIInFlight, 0);
    a2_log_criterion(@"[A2JVM] J5 二段式：JLI_Launch 返回 rc=%d", rc);
    return rc;
}

// 宿主 main 的 JLI 二段式钩子：pending 时才动作，否则返回 INT_MIN（未命中）。
// 必须在 main() 最前面调用（早于 UIApplicationMain / A2Log 初始化）。
int a2_jli_reentry_if_pending(int argc, const char **argv) {
    if (!gA2JLIPendingReentry || gA2JLIJavaHome[0] == '\0') {
        return INT_MIN;
    }
    gA2JLIPendingReentry = 0;
    a2_log_criterion(@"[A2JVM] J4 二段式：宿主 main 被 libjli 回调 ⇒ 用回调 argv 再调 JLI_Launch");
    return a2_jli_launch_raw(gA2JLIJavaHome, argc, argv);
}
