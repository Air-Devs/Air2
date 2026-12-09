//
//  A2JvmHostNative.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2JvmHostNative.h"

#include "a2_launch.h"

// ★两条枚举必须逐值对齐★（`A2JvmEntryPolicy` ↔ `A2LaunchEntry`）：
// 下面的桥接层只做 `(int)` 透传，**不做映射表** —— 那是有意为之（映射表能"修好"单边
// 调值，让错配永远不暴露）。所以把契约钉成编译期断言：谁单边改了值，这里当场红，
// 而不是「传了 JLI、实际走了 JNI」这种要真机才发现的错。
_Static_assert((int)A2JvmEntryPolicyAuto == (int)A2LaunchEntryAuto,
               "A2JvmEntryPolicyAuto 必须与 A2LaunchEntryAuto 同值（0）");
_Static_assert((int)A2JvmEntryPolicyJLI == (int)A2LaunchEntryJLI,
               "A2JvmEntryPolicyJLI 必须与 A2LaunchEntryJLI 同值（1）");
_Static_assert((int)A2JvmEntryPolicyJNI == (int)A2LaunchEntryJNI,
               "A2JvmEntryPolicyJNI 必须与 A2LaunchEntryJNI 同值（2）");

/// `A2JvmHostNativeOps.launch` 的形状是 `(int, const char *const *)`，
/// 而 native 的入口是 `(int, const char *const *, A2LaunchInput)` —— 差一个
/// 「资源路径输入」结构体。两台后端对它的需求不同：
///
///   · self 链：**必须**传真实的 gameDir / userHome / tmpDir / lwjglDir，
///     R4 靠它注入 `-Duser.dir` 等（真机 B1 的 45 条 options 里第 41/42/43 条）；
///   · pojav 链：不需要 —— Pojav 的路径全走自己的 `-Dpojav.home` / `-Dpojav.gamedir`。
///
/// 所以有两条桥：不带载荷的走全 NULL（Pojav），带载荷的由调用方把 `A2LaunchInput`
/// 的地址传进来（self）。★不要让 self 走全 NULL 那条★：不报错，但游戏目录会变成
/// JVM 默认值，症状是「存档不见了」。
static int a2_host_launch_bridge(int argc, const char *const argv[]) {
    A2LaunchInput input = { nil, nil, nil, nil, nil, nil, nil, nil };
    return a2_launch_jvm_with_argv(argc, argv, input);
}

/// `opaque` 是调用方栈上 `A2LaunchInput` 的地址，只在本次调用期间有效
/// （A2JvmHost 的约定：指针只需在调用期间存活）。
static int a2_host_launch_with_input_bridge(int argc, const char *const argv[],
                                            const void *opaque) {
    A2LaunchInput input = { nil, nil, nil, nil, nil, nil, nil, nil };
    if (opaque != NULL) {
        input = *(const A2LaunchInput *)opaque;
    }
    return a2_launch_jvm_with_argv(argc, argv, input);
}

static BOOL a2_host_created_bridge(void) {
    return a2_launch_jvm_created() != 0;
}

static void a2_host_mark_created_bridge(void) {
    a2_launch_mark_jvm_created();
}

/// `A2JvmHostNativeOps.forceEntry` 的实现（★按次入口★）。
///
/// 与 `launchWithInput` 的差别只有一处：多把 `entryPolicy` 透传给 native 的实现，
/// 让「这一次启动走 JLI/JNI」成为**参数**而不是进程级偏好。`opaque` 的语义完全
/// 沿用上面那条：调用方栈上 `A2LaunchInput` 的地址，只需在调用期间存活。
///
/// ★`opaque` 可以为 NULL 吗？—— 只有 self 链那种「输入由 native 自己补」的调用可以★。
/// 走 JLI 的调用方（Pojav）**必须**带 `javaHome`：`a2_vm_launch_with_jli` 只从
/// `input.javaHome` 拼 `<home>/lib[/jli]/libjli.dylib`（`a2_jli_candidate_paths`），
/// 没有环境变量兜底 ⇒ 空载荷会让 JLI 以 `A2JLIRCBadArgs` 失败，最终返回 -14。
/// 注：这里说的是「JLI 的入参」，与「要不要注入 `-Duser.dir` 等」是两件事 ——
/// 后者 Pojav 自己在 `JavaLauncher.m` 里 push，本层不重复注入（见 ADR-033）。
static int a2_host_force_entry_bridge(int argc, const char *const argv[],
                                      const void *opaque, int entryPolicy) {
    A2LaunchInput input = { nil, nil, nil, nil, nil, nil, nil, nil };
    if (opaque != NULL) {
        input = *(const A2LaunchInput *)opaque;
    }
    // ★不做策略"兜底"★：未知值原样交给 native，由它返回 -16 明确失败。
    // 在这里把未知值折成 Auto，等于把「上层传错枚举」变成「静默按版本分流」。
    return a2_launch_jvm_with_argv_entry(argc, argv, input, entryPolicy);
}

@implementation A2JvmHostNative

+ (void)install {
    // ★用 {0} 初始化整表，再逐项赋值★：以前写的是 `A2JvmHostNativeOps ops;`（未初始化），
    //   一旦函数表新增成员而这里忘了赋值，那个成员就是**栈上的随机指针** —— 调用它
    //   等于随机跳转。{0} 让「没赋值」稳定地等于 NULL（host 会按"缺这一项"处理）。
    A2JvmHostNativeOps ops = { 0 };
    ops.launch          = a2_host_launch_bridge;
    ops.launchWithInput = a2_host_launch_with_input_bridge;
    ops.created         = a2_host_created_bridge;
    ops.markCreated     = a2_host_mark_created_bridge;
    // ★按次入口★：native 侧已有 `a2_launch_jvm_with_argv_entry`（`A2LaunchEntry`
    //   0=auto/1=jli/2=jni，与 `A2JvmEntryPolicy` 逐值对齐，上面的 _Static_assert 钉着）。
    //   填上之后 `A2JvmHostErrorEntryUnsupported` 只剩「函数表没装配」这一种触发条件
    //   （单测里手动置 NULL 覆盖），生产路径不再命中 —— Pojav 要 JLI 就能拿到 JLI。
    ops.forceEntry      = a2_host_force_entry_bridge;
    [A2JvmHost setNativeOps:ops];
}

@end
