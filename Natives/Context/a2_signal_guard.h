// ============================================================================
// Natives/Context/a2_signal_guard.h
// ★建 VM 前的信号准备：复位崩溃信号 + 温和陷阱守卫（SIGTRAP）★
// ----------------------------------------------------------------------------
// 为什么单独成模块（原本分散在两处，且把 a2_vmloader 与 A2JITEnvironment 绑死）：
//   · `a2_vm_reset_signal_handlers()` 原来住在 a2_vmloader.m，而它又调
//     `a2_jit_install_graceful_trap()`（住在 Natives/Support/A2JITEnvironment.m）
//     ⇒ 任何只想「建个 VM」的代码（例如 helper appex 里的 installer 启动器）
//     都被迫把整个 JIT 环境模块一起链进来（那一份要 UIKit/使能器/remotexpc，链不进 appex）。
//   · 现在两个函数 + 一个计数器自成一模块，只依赖 a2_log（Foundation + stderr），
//     ★主 App 与 appex 用的是同一份实现，不再有第二份抄写★。
//
// ★谁调它★
//   a2_vm_reset_signal_handlers()  ← a2_jli_launch.m（JLI_Launch 入口，两条链共用）
//                                  ← a2_vmloader.m `a2_vm_create`（JNI_CreateJavaVM 入口）
//   a2_jit_install_graceful_trap() ← 本模块内 a2_vm_reset_signal_handlers()（唯一）
//   a2_jit_swallowed_trap_count()  ← 诊断用计数（真机判据：>0 说明「无人接的 brk」被兜住了）
// ============================================================================
#ifndef A2_SIGNAL_GUARD_H
#define A2_SIGNAL_GUARD_H

#import <Foundation/Foundation.h>
#include <stddef.h>

/// ★建 VM 前必须把崩溃兜底装的信号处理器复位为 SIG_DFL★
/// （SIGSEGV/SIGBUS/SIGILL/SIGFPE/SIGPIPE）。依据：老线 JavaLauncher.m:2762-2771 在
/// JLI_Launch 之前显式复位 —— HotSpot 要靠 SIGSEGV 做隐式空指针检查/安全点轮询，
/// 被 App 的 handler 占着就会停在 VM 初始化里（真机病象：建 VM 不返回）。
/// ★SIGTRAP 不复位成 DFL★：改由温和陷阱守卫接管（见下）。
void a2_vm_reset_signal_handlers(void);

/// 温和陷阱守卫（移植自 Henge henge-ios-jit.c:henge_trap_handler）：
/// 只认「pc 上确实是 brk 指令」的情形，把 pc 跨过这条指令并把 x0 写 0（= 建区失败），
/// 进程继续跑；其余陷阱原样交回上一个处理器并重新抛出，绝不吞真断点。
/// 为什么必须有：调试器不在岗时 libjvm 的 BreakGetJITMapping(brk #0x69) 是一发
/// 没人接的陷阱 ⇒ 进程直接死（真机 ips: EXC_BREAKPOINT / SIGTRAP）。
void a2_jit_install_graceful_trap(void);

/// 被守卫吞掉的陷阱次数（真机判据行用它证明「守卫真的生效过」）。
size_t a2_jit_swallowed_trap_count(void);

#endif /* A2_SIGNAL_GUARD_H */
