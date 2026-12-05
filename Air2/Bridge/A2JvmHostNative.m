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
///   · self 链：需要真实的 gameDir / userHome / lwjglDir（它靠 R4 注入 -Duser.dir
///     等，游戏侧读的就是这些）；
///   · pojav 链：**不需要** —— Pojav 的路径全走自己的 `-Dpojav.home` / `-Dpojav.gamedir`，
///     R4 注入的自研 -D 对它既无用也可能有害。
///
/// 于是这里传全 NULL：让 R4 只做它能从 bundlePath 推出来的那部分（frameworksPath），
/// 其余跳过。★这是 Phase 3 的头号验证项★：如果真机上 Pojav 因为 R4 注入了自研 -D
/// 而行为异常，正确的修法是**在这个文件里按 request.backendID 分流到不同 native 入口**，
/// 而不是去改 a2_launch 的注入逻辑（那会动到已经稳定的自研链）。
static int a2_host_launch_bridge(int argc, const char *const argv[]) {
    A2LaunchInput input = { nil, nil, nil, nil, nil, nil, nil, nil };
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
    ops.launch      = a2_host_launch_bridge;
    ops.created     = a2_host_created_bridge;
    ops.markCreated = a2_host_mark_created_bridge;
    [A2JvmHost setNativeOps:ops];
}

@end
