// SPDX-License-Identifier: GPL-3.0-or-later
//  Air2 — 在 helper appex 进程内跑 Forge 官方 installer（实现）
//  Copyright (C) 2026 Air-Devs and contributors.
// ---------------------------------------------------------------------------
//  调用约定（每一条都对应一个会在真机上炸的点）：
//   · ★建 VM 之前先把 stdout/stderr 抢到文件★：installer 的输出全走 System.out/err，
//     而 appex 自己的 NSLog 走 os_log（不受影响）。JVM 在启动时把 fd 1/2 包成
//     FileOutputStream ⇒ 必须在**调用前** dup2，调用后再抢回来（否则后面的 NSLog/fprintf
//     全落进 installer 日志）。
//   · ★信号★：a2_vm_launch_with_jli 内部已把 SIGSEGV/SIGBUS/… 复位为 SIG_DFL（HotSpot 要
//     拿 SIGSEGV 做隐式空指针检查/安全点轮询），本文件不重复做。
//   · ★字符串生命周期★：argv 由 a2_jli_build_argv 组好后交给 a2_vm_launch_with_jli，
//     后者自己 copy 一份 NSString 撑到 JLI_Launch 返回，本文件不需要额外保活。
//   · ★不改进程环境★：老的 posix_spawn 版本会给子进程钉 HOME/TMPDIR/JAVA_HOME；
//     进程内改 setenv 会污染 appex 自己（Foundation 的缓存路径会跟着变），
//     所以这些全部改用 -D 系统属性表达（user.home / user.dir / java.io.tmpdir）。
// ---------------------------------------------------------------------------
#import "A2JITHelperInstallerRunner.h"

#import "a2_jli_entry.h"    // a2_jli_build_argv / a2_jli_resolve_libjli / A2JLIRC
#import "a2_jli_launch.h"   // a2_vm_launch_with_jli（它自己会打 J1/J2/J3 判据行，落到 stderr）

#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>

/// installer 输出落点（appex 自己的临时目录；★每次运行覆盖★）。
static NSString *const kA2InstallerLogFileName = @"forge-installer.log";
/// 回传行数缺省值（主 App 没指定时）。
static const NSUInteger kA2InstallerDefaultTailLines = 200;
/// 读回输出的上限：installer 正常也就几十 KB，超过 4MB 只留尾巴。
static const NSUInteger kA2InstallerReadCap = 4u * 1024u * 1024u;

#pragma mark - 结果容器

@interface A2InstallerRunResult ()
@property (nonatomic, readwrite) int status;
@property (nonatomic, readwrite) int jliRC;
@property (nonatomic, copy, readwrite) NSString *logPath;
@property (nonatomic, copy, readwrite) NSArray<NSString *> *tail;
@end

@implementation A2InstallerRunResult
@end

static A2InstallerRunResult *A2Result(int status, int jliRC, NSString *logPath,
                                      NSArray<NSString *> *tail) {
    A2InstallerRunResult *r = [A2InstallerRunResult new];
    r.status = status;
    r.jliRC = jliRC;
    r.logPath = logPath ?: @"";
    r.tail = tail ?: @[];
    return r;
}

#pragma mark - 输出读回

/// 读回日志末 `limit` 行。★先 close 再读★：调用方保证写端已关，否则读到半截行。
static NSArray<NSString *> *A2ReadTailLines(NSString *path, NSUInteger limit) {
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (fh == nil) return @[];
    unsigned long long size = [fh seekToEndOfFile];
    unsigned long long start = 0;
    if (size > kA2InstallerReadCap) start = size - kA2InstallerReadCap;
    [fh seekToFileOffset:start];
    NSData *data = [fh readDataToEndOfFile];
    [fh closeFile];

    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (text.length == 0) {
        // installer 可能输出非 UTF-8 字节（编码错的 jar 名/中文路径）⇒ 退到有损解码，
        // 不让「日志读不回来」把一次成功的安装判成失败。
        text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding] ?: @"";
    }
    NSMutableArray<NSString *> *lines =
        [[text componentsSeparatedByString:@"\n"] mutableCopy] ?: [NSMutableArray array];
    // 末尾那个换行会切出一个空串：去掉（只去一个，保留 installer 自己打的空行语义）
    if (lines.count > 0 && [(NSString *)lines.lastObject length] == 0) [lines removeLastObject];
    if (start > 0) {
        [lines insertObject:[NSString stringWithFormat:@"…（只保留末 %llu 字节）", (unsigned long long)(size - start)]
                    atIndex:0];
    }
    if (limit > 0 && lines.count > limit) {
        NSRange tailRange = NSMakeRange(lines.count - limit, limit);
        return [lines subarrayWithRange:tailRange];
    }
    return lines;
}

#pragma mark - 主体

A2InstallerRunResult *A2InstallerRunInProcess(NSString *javaHome,
                                             NSString *installerJarPath,
                                             NSString *gameHome,
                                             NSString *mainClass,
                                             NSArray<NSString *> *programArgs,
                                             NSUInteger tailLines) {
    NSUInteger want = tailLines > 0 ? tailLines : kA2InstallerDefaultTailLines;

    // ---- ① 入参 ----
    if (javaHome.length == 0 || installerJarPath.length == 0 ||
        gameHome.length == 0 || mainClass.length == 0) {
        NSLog(@"[A2-FORGE] ★入参非法★ javaHome=%@ jar=%@ gameHome=%@ main=%@",
              javaHome ?: @"(空)", installerJarPath ?: @"(空)",
              gameHome ?: @"(空)", mainClass ?: @"(空)");
        return A2Result(A2InstallerRunStatusBadArgs, 0, nil, nil);
    }

    // ---- ② 预检（★只看「能不能用」，不猜路径★）----
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL jarExists = [fm fileExistsAtPath:installerJarPath];
    BOOL jarReadable = (access(installerJarPath.fileSystemRepresentation, R_OK) == 0);
    NSDictionary *jarAttrs = [fm attributesOfItemAtPath:installerJarPath error:NULL];
    unsigned long long jarSize = [jarAttrs[NSFileSize] unsignedLongLongValue];
    BOOL homeExists = [fm fileExistsAtPath:gameHome];
    BOOL homeWritable = (access(gameHome.fileSystemRepresentation, W_OK) == 0);
    NSString *libjli = a2_jli_resolve_libjli(javaHome);
    NSLog(@"[A2-FORGE] appex 预检 jar exists=%d readable=%d size=%llu | gameHome exists=%d writable=%d"
          @" | javaHome=%@ libjli=%@",
          jarExists, jarReadable, jarSize, homeExists, homeWritable,
          javaHome, libjli.length ? libjli : @"(没找到)");

    if (!jarExists || !jarReadable || jarSize == 0) {
        NSLog(@"[A2-FORGE] ★预检失败★ installer jar 读不到：%@", installerJarPath);
        return A2Result(A2InstallerRunStatusPrecheckFailed, 0, nil, nil);
    }
    if (!homeWritable) {
        // ★真机最可能卡在这里★：appex 与主 App 是不同的数据容器，
        //   gameHome 在主 App 的 Documents 里 ⇒ 沙盒可能直接拒写。
        //   如实回一个「预检失败」，让主 App 的 [A2-FORGE] 日志一眼看出是沙盒而不是 installer 崩了。
        NSLog(@"[A2-FORGE] ★预检失败★ gameHome 不可写（appex 沙盒与主 App 容器不共享）%@", gameHome);
        return A2Result(A2InstallerRunStatusPrecheckFailed, 0, nil, nil);
    }
    if (libjli.length == 0) {
        NSLog(@"[A2-FORGE] ★预检失败★ javaHome 里找不到 libjli：%@（候选 %@）",
              javaHome, [a2_jli_candidate_paths(javaHome) componentsJoinedByString:@" | "]);
        return A2Result(A2InstallerRunStatusJLIUnavailable, 0, nil, nil);
    }

    // ---- ③ 抢 stdout/stderr ----
    NSString *tmpDir = NSTemporaryDirectory();
    [fm createDirectoryAtPath:tmpDir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *logPath = [tmpDir stringByAppendingPathComponent:kA2InstallerLogFileName];
    int logFD = open(logPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (logFD < 0) {
        NSLog(@"[A2-FORGE] ★预检失败★ installer 日志建不出来：%@", logPath);
        return A2Result(A2InstallerRunStatusPrecheckFailed, 0, logPath, nil);
    }
    int savedOut = dup(STDOUT_FILENO);
    int savedErr = dup(STDERR_FILENO);
    fflush(NULL);
    dup2(logFD, STDOUT_FILENO);
    dup2(logFD, STDERR_FILENO);
    NSLog(@"[A2-FORGE] installer 输出重定向 → %@（JDK 的 System.out/err 也走这两个 fd）", logPath);

    // ---- ④ 组命令行 + 建 VM 跑主类 ----
    NSMutableArray<NSString *> *options = [NSMutableArray array];
    [options addObject:@"-Djava.awt.headless=true"];      // 沙盒里没有窗口系统
    [options addObject:@"-Dfile.encoding=UTF-8"];
    [options addObject:[NSString stringWithFormat:@"-Duser.home=%@", gameHome]];
    [options addObject:[NSString stringWithFormat:@"-Duser.dir=%@", gameHome]];
    [options addObject:[NSString stringWithFormat:@"-Djava.io.tmpdir=%@", tmpDir]];

    NSArray<NSString *> *argv = a2_jli_build_argv(javaHome, options, installerJarPath,
                                                  mainClass, programArgs ?: @[]);
    NSLog(@"[A2-FORGE] appex 内启动 installer argv=%lu 条（classpath=installer jar）：",
          (unsigned long)argv.count);
    for (NSString *a in argv) NSLog(@"[A2-FORGE]   arg | %@", a);

    int jliRC = 0;
    int launchRC = a2_vm_launch_with_jli(javaHome, argv, installerJarPath, mainClass, &jliRC);

    // ---- ⑤ 收回 fd 并读回输出 ----
    fflush(NULL);
    if (savedOut >= 0) { dup2(savedOut, STDOUT_FILENO); close(savedOut); }
    if (savedErr >= 0) { dup2(savedErr, STDERR_FILENO); close(savedErr); }
    close(logFD);

    NSArray<NSString *> *tail = A2ReadTailLines(logPath, want);
    NSLog(@"[A2-FORGE] appex 内 installer 结束 launchRC=%d jliRC=%d 输出 %lu 行（全文 %@）",
          launchRC, jliRC, (unsigned long)tail.count, logPath);

    int status = (launchRC == A2JLIRCCalled) ? A2InstallerRunStatusFinished
                                             : A2InstallerRunStatusJLIUnavailable;
    return A2Result(status, jliRC, logPath, tail);
}
