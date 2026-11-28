// ============================================================================
// Natives/Context/a2_signal_guard.m
// ★建 VM 前的信号准备（实现）★ —— 单一实现，主 App 与 helper appex 共用
// ----------------------------------------------------------------------------
// 两块内容逐字搬自原处（只把日志出口从 a2_jit_log 换成 a2_log_f，动机见 .h）：
//   · a2_vm_reset_signal_handlers()  ← 原 Natives/Context/a2_vmloader.m:66-77
//   · 温和陷阱守卫 + 安装入口 + 计数 ← 原 Natives/Support/A2JITEnvironment.m:1020-1087
// 行为一字未改：信号集合、SA_SIGINFO|SA_ONSTACK、brk 编码判定、x0/pc 改写、prev 回抛。
//
// ★日志出口为什么是 a2_log_f★：a2_jit_log 住在 A2JITEnvironment.m（那一份依赖 UIKit /
// 使能器 / remotexpc，链不进 appex）。a2_log_f 只写 stderr，前缀 [RT] —— 与 a2_vmloader.m
// 里其它建 VM 判据行同一出口，真机 grep 起来还是一串。
// ============================================================================
#import "a2_signal_guard.h"
#import "a2_log.h"

#include <errno.h>
#include <signal.h>
#include <string.h>

// ----------------------------------------------------------------------------
// 温和陷阱守卫
// ----------------------------------------------------------------------------
static struct sigaction gA2GracefulTrapPrev;
static volatile sig_atomic_t gA2GracefulTrapSwallowed = 0;
/// ★幂等★ 启动早期（A2CrashGuard）和建 VM 前（a2_vm_reset_signal_handlers）都会调；
/// 第二次绝不能把 prev 改成“守卫自己”，否则非 brk 的 SIGTRAP 会自递归。
static volatile sig_atomic_t gA2GracefulTrapInstalled = 0;

static void a2_graceful_trap_handler(int sig, siginfo_t *info, void *ctx) {
    (void)info;
    ucontext_t *uc = (ucontext_t *)ctx;
    if (uc != NULL) {
        uint32_t *pc = (uint32_t *)uc->uc_mcontext->__ss.__pc;
        uint32_t insn = (pc != NULL) ? *pc : 0;
        // arm64: brk #imm16 编码 0xD4200000 | (imm16 << 5)
        if ((insn & 0xFFE0001Fu) == 0xD4200000u) {
            uc->uc_mcontext->__ss.__x[0] = 0;          // 建区失败
            uc->uc_mcontext->__ss.__pc += 4;           // 跳过 brk 本身
            gA2GracefulTrapSwallowed++;
            return;
        }
    }
    struct sigaction prev = gA2GracefulTrapPrev;
    if (prev.sa_handler != NULL || prev.sa_sigaction != NULL) {
        sigaction(sig, &prev, NULL);
    } else {
        signal(sig, SIG_DFL);
    }
    raise(sig);
}

void a2_jit_install_graceful_trap(void) {
    if (gA2GracefulTrapInstalled) {
        return;   // 已装过：保留第一次捕获的 prev，不覆盖成自己
    }
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sa.sa_sigaction = a2_graceful_trap_handler;
    sigemptyset(&sa.sa_mask);
    if (sigaction(SIGTRAP, &sa, &gA2GracefulTrapPrev) != 0) {
        a2_log_f(@"[A2JVM] 温和陷阱守卫安装失败: %s", strerror(errno));
    } else {
        gA2GracefulTrapInstalled = 1;
        a2_log_f(@"[A2JVM] 温和陷阱守卫已安装（无人接的 brk ⇒ x0=0 并跳过，进程不死）");
    }
}

size_t a2_jit_swallowed_trap_count(void) {
    return (size_t)gA2GracefulTrapSwallowed;
}

// ----------------------------------------------------------------------------
// 复位崩溃信号（建 VM 前）
// ----------------------------------------------------------------------------
void a2_vm_reset_signal_handlers(void) {
    signal(SIGSEGV, SIG_DFL);
    signal(SIGBUS,  SIG_DFL);
    signal(SIGILL,  SIG_DFL);
    signal(SIGFPE,  SIG_DFL);
    signal(SIGPIPE, SIG_DFL);
    // ★SIGTRAP 不设 DFL★：调试器不在岗时，libjvm 的 BreakGetJITMapping(brk #0x69)
    //   会变成一发没人接的陷阱 ⇒ 进程直接死（ips: EXC_BREAKPOINT）。
    //   改由温和陷阱守卫接管：跳过 brk 并把 x0 置 0（Henge henge_trap_handler 同款）。
    a2_jit_install_graceful_trap();
    a2_log_f(@"[A2JVM] 信号处理器已复位 SIGSEGV/SIGBUS/SIGILL/SIGFPE/SIGPIPE -> SIG_DFL"
             @"（SIGTRAP 交给温和陷阱守卫，JVM 要自己接管其余）");
}
