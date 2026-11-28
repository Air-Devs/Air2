//
//  A2Subprocess.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  实现见头文件。★只用 Foundation + POSIX★（Core 不得 import UIKit）。
//
//  ── 落点为什么是「文件」而不是「管道」──
//  安装器的输出量不可预期（官方 Forge installer 会打几十到几百行），管道有
//  读写两端缓冲与死锁问题（父进程读得慢、子进程写阻塞）。这里直接
//  posix_spawn_file_actions_addopen 让子进程的 stdout/stderr 落到同一个文件，
//  父进程只管等进程结束再整段读 —— 不需要 select/轮询管道，也不会丢一截。
//  ★进程被信号杀掉时，已经 flush 到文件的输出仍然完整可读★（这是排查「装到一半
//  被杀」的唯一证据来源）。
//
//  ── 为什么放进独立进程组 ──
//  取消/超时要能「连 installer 派生的子进程一起带走」。pgroup=0 ⇒ 子进程的
//  pgid 就是它自己的 pid，于是 kill(-pid, …) 覆盖整组。

#import "A2Subprocess.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#include <TargetConditionals.h>   // TARGET_OS_IPHONE（决定能否设 cwd）

extern char **environ;

/// 轮询间隔：100ms。子进程安装动辄几分钟，这个粒度对 CPU 与响应都够。
static const useconds_t kA2SubprocessPollMicroseconds = 100 * 1000;
/// SIGTERM 之后等多久再 SIGKILL
static const NSTimeInterval kA2SubprocessKillGrace = 2.0;

@implementation A2SubprocessResult

- (NSArray<NSString *> *)allLines {
    if (self.outputPath.length == 0) return @[];
    NSString *text = [NSString stringWithContentsOfFile:self.outputPath
                                              encoding:NSUTF8StringEncoding
                                                 error:nil];
    if (text.length == 0) {
        // ★不丢证据★：installer / JVM 在非 UTF-8 locale 下会写出非 UTF-8 字节，
        //   UTF-8 解码失败时退回 Latin-1（单字节映射，永远成功），而不是当作空文件。
        NSData *data = [NSData dataWithContentsOfFile:self.outputPath];
        if (data.length == 0) return @[];
        text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding] ?: @"";
    }
    NSMutableArray<NSString *> *lines =
        [[text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] mutableCopy];
    while (lines.count > 0 && lines.lastObject.length == 0) [lines removeLastObject];
    return lines;
}

- (NSArray<NSString *> *)tailLines:(NSUInteger)count {
    if (count == 0) return @[];
    NSArray<NSString *> *lines = [self allLines];
    if (lines.count <= count) return lines;
    return [lines subarrayWithRange:NSMakeRange(lines.count - count, count)];
}

- (NSString *)description {
    return [NSString stringWithFormat:
            @"<A2SubprocessResult pid=%d exited=%d rc=%ld sig=%d timeout=%d cancel=%d %0.1fs>",
            self.pid, self.exited, (long)self.exitCode, self.termSignal,
            self.timedOut, self.cancelled, self.duration];
}

@end

@implementation A2Subprocess {
    int _pid;
    NSString *_outputPath;
    NSDate *_startedAt;
    /// 取消请求与 pid 的跨线程护栏（-cancel 任意线程 → -waitUntilExitWithTimeout: 轮询线程）
    NSLock *_stateLock;
    BOOL _cancelRequested;
}

+ (nullable instancetype)spawnExecutable:(NSString *)executable
                               arguments:(NSArray<NSString *> *)arguments
                        workingDirectory:(nullable NSString *)workingDirectory
                             environment:(nullable NSDictionary<NSString *, NSString *> *)environment
                              outputPath:(NSString *)outputPath
                                   error:(NSError **)error {

    if (executable.length == 0) {
        if (error) *error = [self errWithMessage:@"可执行文件路径为空"];
        return nil;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm isExecutableFileAtPath:executable]) {
        if (error) {
            *error = [self errWithMessage:[NSString stringWithFormat:
                @"%@ 不存在或不可执行", executable]];
        }
        return nil;
    }
    if (outputPath.length == 0) {
        if (error) *error = [self errWithMessage:@"输出文件路径为空"];
        return nil;
    }
    NSString *outputDir = outputPath.stringByDeletingLastPathComponent;
    if (outputDir.length > 0 &&
        ![fm fileExistsAtPath:outputDir]) {
        [fm createDirectoryAtPath:outputDir withIntermediateDirectories:YES attributes:nil error:nil];
    }

    // ---- argv ----
    NSMutableArray<NSString *> *argvList = [NSMutableArray arrayWithObject:executable];
    [argvList addObjectsFromArray:arguments ?: @[]];
    size_t argc = argvList.count;
    char **argv = (char **)calloc(argc + 1, sizeof(char *));
    if (argv == NULL) {
        if (error) *error = [self errWithMessage:@"argv 内存分配失败"];
        return nil;
    }
    for (size_t i = 0; i < argc; i++) {
        argv[i] = strdup(argvList[i].UTF8String ?: "");
    }
    argv[argc] = NULL;

    // ---- envp（nil ⇒ 继承父进程）----
    char **envp = environ;
    char **envAllocated = NULL;
    size_t envCount = 0;
    if (environment) {
        envCount = environment.count;
        envAllocated = (char **)calloc(envCount + 1, sizeof(char *));
        if (envAllocated == NULL) {
            for (size_t i = 0; i < argc; i++) free(argv[i]);
            free(argv);
            if (error) *error = [self errWithMessage:@"envp 内存分配失败"];
            return nil;
        }
        size_t i = 0;
        for (NSString *key in environment) {
            NSString *pair = [NSString stringWithFormat:@"%@=%@", key, environment[key]];
            envAllocated[i++] = strdup(pair.UTF8String ?: "");
        }
        envAllocated[envCount] = NULL;
        envp = envAllocated;
    }

    // ---- 文件动作：stdin=/dev/null, stdout=stderr=输出文件 ----
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    char *outPath = strdup(outputPath.fileSystemRepresentation ?: "");
    char *devNull = strdup("/dev/null");
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, devNull, O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, outPath,
                                     O_WRONLY | O_CREAT | O_TRUNC, 0644);
    // stderr 复刻 stdout 的 fd ⇒ 两个流落进同一份文件，顺序即真实交错顺序
    posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO);

#if !TARGET_OS_IPHONE
    // cwd：macOS 上可用（addchdir_np，10.15+）。
    // ★iOS 上不可用★：iOS SDK 把 posix_spawn_file_actions_addchdir_np 明确标成
    //   unavailable（实测编译报错 "not available on iOS"）⇒ 子进程 cwd 只能继承。
    //   所以本层在 iOS 上**不给**调用方「设 cwd」的承诺：调用方一律传绝对路径。
    if (workingDirectory.length > 0) {
        char *cwd = strdup(workingDirectory.fileSystemRepresentation ?: "");
        posix_spawn_file_actions_addchdir_np(&actions, cwd);
        free(cwd);
    }
#endif

    // ---- attr：独立进程组（取消时连子进程一起杀）----
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    short flags = POSIX_SPAWN_SETPGROUP;
    posix_spawnattr_setflags(&attr, flags);
    posix_spawnattr_setpgroup(&attr, 0);

    pid_t child = 0;
    int rc = posix_spawn(&child, executable.fileSystemRepresentation, &actions, &attr, argv, envp);

    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    free(outPath);
    free(devNull);
    for (size_t i = 0; i < argc; i++) free(argv[i]);
    free(argv);
    if (envAllocated) {
        for (size_t i = 0; i < envCount; i++) free(envAllocated[i]);
        free(envAllocated);
    }

    if (rc != 0) {
        if (error) {
            *error = [self errWithMessage:[NSString stringWithFormat:
                @"posix_spawn 失败 rc=%d (%s)：%@", rc, strerror(rc), executable]];
        }
        return nil;
    }

    A2Subprocess *proc = [[A2Subprocess alloc] init];
    proc->_pid = (int)child;
    proc->_outputPath = [outputPath copy];
    proc->_startedAt = [NSDate date];
    proc->_stateLock = [[NSLock alloc] init];
    return proc;
}

- (int)pid { return _pid; }
- (NSString *)outputPath { return _outputPath; }

- (void)cancel {
    [_stateLock lock];
    _cancelRequested = YES;
    int pid = _pid;
    [_stateLock unlock];
    if (pid > 0) {
        // 先整组（installer 可能派生小进程），再单点兜底
        kill(-pid, SIGTERM);
        kill(pid, SIGTERM);
    }
}

- (BOOL)cancelRequested {
    [_stateLock lock];
    BOOL v = _cancelRequested;
    [_stateLock unlock];
    return v;
}

- (void)sendSignalToGroup:(int)sig {
    int pid = _pid;
    if (pid <= 0) return;
    if (kill(-pid, sig) != 0) {
        kill(pid, sig);
    }
}

- (A2SubprocessResult *)waitUntilExitWithTimeout:(NSTimeInterval)timeout {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:MAX(0.0, timeout)];
    int status = 0;
    BOOL termSent = NO;
    BOOL killSent = NO;
    NSDate *termSentAt = nil;
    BOOL timedOut = NO;

    for (;;) {
        pid_t w = waitpid((pid_t)_pid, &status, WNOHANG);
        if (w == (pid_t)_pid) break;
        if (w < 0 && errno != EINTR) {
            // 已被回收（ECHILD）或别的原因：不再等，按「未知结局」处理
            status = 0;
            break;
        }

        NSDate *now = [NSDate date];
        BOOL cancel = [self cancelRequested];
        if (!timedOut && [now compare:deadline] != NSOrderedAscending) timedOut = YES;

        if ((cancel || timedOut) && !killSent) {
            if (!termSent) {
                [self sendSignalToGroup:SIGTERM];
                termSent = YES;
                termSentAt = now;
            } else if ([now timeIntervalSinceDate:termSentAt] >= kA2SubprocessKillGrace) {
                [self sendSignalToGroup:SIGKILL];
                killSent = YES;
            }
        }
        usleep(kA2SubprocessPollMicroseconds);
    }

    A2SubprocessResult *result = [A2SubprocessResult new];
    result.pid = _pid;
    result.outputPath = _outputPath ?: @"";
    result.duration = _startedAt ? -[_startedAt timeIntervalSinceNow] : 0;
    result.timedOut = timedOut;
    result.cancelled = [self cancelRequested];
    result.exited = WIFEXITED(status) ? YES : NO;
    result.exitCode = WIFEXITED(status) ? (NSInteger)WEXITSTATUS(status) : -1;
    result.termSignal = WIFSIGNALED(status) ? WTERMSIG(status) : 0;
    return result;
}

+ (NSError *)errWithMessage:(NSString *)message {
    return [NSError errorWithDomain:@"A2Subprocess" code:1
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"子进程发起失败"}];
}

@end
