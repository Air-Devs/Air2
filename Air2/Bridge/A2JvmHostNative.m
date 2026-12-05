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

@implementation A2JvmHostNative

+ (void)install {
    A2JvmHostNativeOps ops;
    ops.launch          = a2_host_launch_bridge;
    ops.launchWithInput = a2_host_launch_with_input_bridge;
    ops.created         = a2_host_created_bridge;
    ops.markCreated     = a2_host_mark_created_bridge;
    [A2JvmHost setNativeOps:ops];
}

@end
