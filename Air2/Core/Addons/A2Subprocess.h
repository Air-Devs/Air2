//
//  A2Subprocess.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  最小子进程封装：posix_spawn + stdout/stderr 重定向到文件 + 父进程轮询等待 + 可 kill。
//
//  ★为什么需要它★
//    Forge / NeoForge / Cleanroom 的官方安装包只给了 installer jar，规范做法是
//       java -jar forge-<mc>-<ver>-installer.jar --installClient <gameHome>
//    由 installer 自己跑 processors 生成 versions/<id>/<id>.json 与
//    libraries/…/forge-<ver>-client.jar —— 这些文件 maven 上根本没有
//    （实测 `-client.jar` 是 404），只能由 installer 现算出来。
//    本类就是「把那个 java 进程跑起来并看住它」的那一层。
//
//  ★不用 NSTask★
//    iOS 上没有 NSTask（AppKit/Foundation 的 NSTask 属 macOS 独有）。可用的是
//    POSIX 的 posix_spawn（<spawn.h> 在 iOS SDK 里）。★能不能真跑起来取决于
//    平台策略（见 A2ModLoaderInstaller 的 [A2-FORGE] 探测行与失败说明）★，
//    但本层只负责「按 POSIX 语义正确发起 + 收尸 + 超时 + 取消」，不假装成功。
//
//  职责边界（单一职责）：
//    · 本文件：spawn / 重定向 / 等待 / kill / 读输出尾部。
//    · 调用方：决定跑什么、解释退出码、写业务日志。
//
//  调用方（唯一）：Air2/Core/Addons/A2ModLoaderInstaller.m
//    -runForgeInstallerWithInstallerPath:（发起）
//    -forgeInstallerDidExitWithResult:startedAt:（收尾）
//    -cancel（取消 → kill 子进程）

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 一次子进程运行的结局。★只在 -waitUntilExitWithTimeout: 返回后读★。
@interface A2SubprocessResult : NSObject

/// 是否正常退出（WIFEXITED）。NO 且 termSignal>0 ⇒ 被信号杀掉。
@property (nonatomic, assign) BOOL exited;
/// 正常退出时的退出码（exited=NO 时为 -1）
@property (nonatomic, assign) NSInteger exitCode;
/// 被信号终止时的信号号（0 = 没有）
@property (nonatomic, assign) int termSignal;
/// 是否因为超时被本层杀掉
@property (nonatomic, assign) BOOL timedOut;
/// 是否因为调用方 -cancel 被杀掉
@property (nonatomic, assign) BOOL cancelled;
/// 子进程 pid
@property (nonatomic, assign) int pid;
/// stdout + stderr 合并落盘的文件
@property (nonatomic, copy) NSString *outputPath;
/// 从发起到收尸的墙钟耗时（秒）
@property (nonatomic, assign) NSTimeInterval duration;

/// 输出文件最后 count 行（非 UTF-8 时按 Latin-1 兜底，绝不返回 nil）。
- (NSArray<NSString *> *)tailLines:(NSUInteger)count;

/// 输出文件全部行（同上兜底）。文件不存在返回空数组。
- (NSArray<NSString *> *)allLines;

@end

@interface A2Subprocess : NSObject

/// 发起子进程。stdout 与 stderr **都**追加写到 outputPath（先截断），stdin 接 /dev/null。
///
/// @param executable      绝对路径；必须存在且可执行
/// @param arguments       不含 argv[0] 的参数表
/// @param workingDirectory 子进程 cwd。★iOS 上无效★：iOS SDK 没有
///                        posix_spawn_file_actions_addchdir_np（实测不可用），
///                        子进程只能继承父进程 cwd ⇒ 调用方一律传绝对路径。
///                        macOS 上生效（10.15+）。
/// @param environment     完整环境表（nil ⇒ 继承父进程环境）
/// @param outputPath      输出落点（父目录不存在会自动建）
///
/// @return nil 表示没起来（error 说明原因：不可执行 / posix_spawn 的 errno 文本）
+ (nullable instancetype)spawnExecutable:(NSString *)executable
                               arguments:(NSArray<NSString *> *)arguments
                        workingDirectory:(nullable NSString *)workingDirectory
                             environment:(nullable NSDictionary<NSString *, NSString *> *)environment
                              outputPath:(NSString *)outputPath
                                   error:(NSError **)error;

@property (nonatomic, readonly) int pid;
@property (nonatomic, readonly, copy) NSString *outputPath;

/// 阻塞轮询到子进程结束 / 超时 / 被取消。
///   超时与被取消都会先 SIGTERM，2 秒后仍在则 SIGKILL。
///   ★必须在后台线程调用★（内部是 usleep 轮询）。
- (A2SubprocessResult *)waitUntilExitWithTimeout:(NSTimeInterval)timeout;

/// 取消：对本进程组发 SIGTERM（installer 若有子进程一并带走）。
/// 可从任意线程调用；真正的收尾仍在 -waitUntilExitWithTimeout: 里做。
/// ★不保证进程内 JVM 之类「非本层发起的东西」可被杀★ —— 本层只杀自己 spawn 的 pid。
- (void)cancel;

@end

NS_ASSUME_NONNULL_END
