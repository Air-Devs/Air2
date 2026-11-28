// SPDX-License-Identifier: GPL-3.0-or-later
//  Air2 — 在 helper appex 进程内跑 Forge 官方 installer
//  Copyright (C) 2026 Air-Devs and contributors.
// ---------------------------------------------------------------------------
//  ★为什么在这里★
//    包内四份 JRE 都是「只给启动链用的运行镜像」：只有 lib/ + conf/，**没有 bin/java**，
//    所以 installForgeLike 里那条「posix_spawn 跑 java -jar installer」在真机上直接死在
//    `★所有候选都没有 bin/java★`。改成进程内跑 JVM 有两条路：
//      · 主 App 进程内 JLI_Launch —— 进程内 JVM 只能建一次 ⇒ installer 跑完必须重启 App；
//      · **appex 进程内 JLI_Launch** —— 用现成的 Air2JITHelper.appex（独立进程），
//        主 App 的 JVM 不受影响。★本文件就是这条路★（决策：docs 里
//        DECISION-forge-installer-via-appex.md）。
//
//  ★谁调它★
//    Air2JITHelper/A2JITHelperExtension.swift `A2JITHelperWork.handle(_:)` 的
//    `case .runInstaller` → `A2InstallerRunInProcess(...)`（唯一调用方）。
//
//  ★单一职责★
//    本文件只做四件事：① 预检（jar/gameHome/javaHome/libjli 能不能用）
//    ② 把 stdout+stderr 抢到文件 ③ 调仓库现成的 `a2_vm_launch_with_jli` ④ 收回 fd 并读末 N 行。
//    argv 怎么排 = `a2_jli_build_argv`（纯逻辑，已有单测）；dlopen/dlsym = `a2_jli_launch.m`。
//    ★不重写 JLI 调用约定，也不再复制一份 launcher★。
//
//  ★主类为什么是显式给出的★
//    JLI 的 `-jar` 语义（读 MANIFEST 的 Main-Class）会被 a2_jli_build_argv 主动丢掉
//    （classpath 单一来源原则，见 a2_jli_entry.h），所以主类必须由调用方写死：
//    Forge 官方 installer 的是 `net.minecraftforge.installer.ServerInstall`。
// ---------------------------------------------------------------------------
#ifndef A2_JIT_HELPER_INSTALLER_RUNNER_H
#define A2_JIT_HELPER_INSTALLER_RUNNER_H

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 运行结果状态（★数值是主 App 侧 response.code 的输入，改数值等于改 IPC 契约★）。
typedef NS_ENUM(int, A2InstallerRunStatus) {
    /// JLI_Launch 已调用并返回（`jliRC` 才有意义；0 = installer 自己报成功）。
    A2InstallerRunStatusFinished = 0,
    /// 入参非法（jar / gameHome / javaHome / 主类 缺）。
    A2InstallerRunStatusBadArgs = 1,
    /// 预检不过：jar 不可读 / gameHome 不可写（★appex 沙盒最常见的那条★）/ 日志文件建不出来。
    A2InstallerRunStatusPrecheckFailed = 2,
    /// appex 里 JLI 不可用：libjli 定位不到或 dlopen/dlsym 失败。
    A2InstallerRunStatusJLIUnavailable = 3,
};

/// 一次 installer 运行的结果。★只在 appex 进程内使用★（不跨进程编码）。
@interface A2InstallerRunResult : NSObject
/// A2InstallerRunStatus。
@property (nonatomic, readonly) int status;
/// JLI_Launch 的返回码（status == Finished 时有意义）。
@property (nonatomic, readonly) int jliRC;
/// installer 的完整 stdout/stderr 落点（appex 自己的临时目录，主 App 读不到，仅作日志证据）。
@property (nonatomic, copy, readonly) NSString *logPath;
/// 输出末 N 行（N = 调用方给的 tailLines）。
@property (nonatomic, copy, readonly) NSArray<NSString *> *tail;
@end

/// 在本进程（appex）里建 VM 并跑 `mainClass` 的 main，★阻塞到 main 结束★。
///
/// @param javaHome        包内 JRE home（含 lib/libjli.dylib 或 lib/jli/libjli.dylib）
/// @param installerJarPath installer jar 的绝对路径（同时用作 classpath）
/// @param gameHome        游戏根目录（installer 的 `--installClient` 目标，也是 user.home/user.dir）
/// @param mainClass       要跑的主类（Forge：net.minecraftforge.installer.ServerInstall）
/// @param programArgs     主类之后的程序参数（Forge：`--installClient <gameHome>`）
/// @param tailLines       回传多少行输出（0 ⇒ 默认 200）
A2InstallerRunResult *A2InstallerRunInProcess(NSString *javaHome,
                                             NSString *installerJarPath,
                                             NSString *gameHome,
                                             NSString *mainClass,
                                             NSArray<NSString *> *programArgs,
                                             NSUInteger tailLines);

NS_ASSUME_NONNULL_END

#endif /* A2_JIT_HELPER_INSTALLER_RUNNER_H */
