//
//  A2CrashGuard.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  This program is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
//  This program is distributed in the hope that it will be useful,
//  but WITHOUT ANY WARRANTY; without even the implied warranty of
//  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
//  GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License
//  along with this program. If not, see <https://www.gnu.org/licenses/gpl-3.0.txt>.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2CrashGuard.h"
#import "A2SlidePresentationAnimator.h"   // 全屏 modal 的 iOS 横向推入
#import "A2Log.h"
#import "A2LaunchAlertPresenter.h"   // 场景感知的宿主查找（不要再读 UIApplication.keyWindow）
#import "A2CrashReportViewController.h"
#include <stdlib.h>
#include <string.h>
#import <UIKit/UIKit.h>
#include <execinfo.h>
#include <pthread.h>
#include <signal.h>
#include <unistd.h>
#include <fcntl.h>
#include <stdio.h>
#include <time.h>

/// SIGTRAP 温和陷阱守卫（实现位置随树不同：Natives/Support/A2JITEnvironment.m
/// 或 Natives/Context/a2_signal_guard.m；符号名一致，故只前置声明，避免 App 依赖具体实现文件）。
extern void a2_jit_install_graceful_trap(void);

/// ObjC 未捕获异常处理器（前置声明，install 里要用）
static void A2HandleException(NSException *exception);

/// 信号处理器里能安全调用的东西很有限（必须异步信号安全），
/// 所以这里只用 open / write / close / snprintf / backtrace_symbols_fd，
/// 不碰 ObjC —— 路径从 A2Log 的纯 C 访问器取，也不再拼时间字符串。
/// 崩溃报告文件路径（启动时设一次，信号处理器里只读 —— 异步信号安全）
static char gA2CrashReportPath[1024] = {0};
/// 最近一次崩溃信号（0 = 没崩）；主线程靠它决定是否弹崩溃页
static volatile sig_atomic_t gA2CrashSignal = 0;
/// 主线程轮询 timer 必须由进程持有：dispatch_source_t 是 ARC 对象，
/// 只放局部变量会在 +install 返回时被释放（崩溃页永远不会弹）。
static dispatch_source_t gA2CrashPollTimer = nil;

static void A2SignalHandler(int sig) {
    const char *path = a2_log_current_path();
    if (path && path[0] != '\0') {
        int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (fd >= 0) {
            char head[160];
            int n = snprintf(head, sizeof(head),
                             "\n=== 信号崩溃 ===\n信号: %d\n时间戳: %ld\n\n栈:\n",
                             sig, (long)time(NULL));
            if (n > 0) {
                size_t len = (size_t)n < sizeof(head) ? (size_t)n : sizeof(head) - 1;
                ssize_t ignored = write(fd, head, len);
                (void)ignored;
            }
            void *callstack[64];
            int frames = backtrace(callstack, 64);
            backtrace_symbols_fd(callstack, frames, fd);
            close(fd);
        }
    }

    // ★崩溃界面（2026-10-18，按用户要求）★
    //   老 Air 的做法是「进程内拦下崩溃并把界面留住」，不是等下次启动。这里照做：
    //     · 任何线程崩 ⇒ 写崩溃摘要到 Documents/.a2_crash_report.txt 并置标志
    //     · ★非主线程★崩 ⇒ 只结束该线程（pthread_exit），进程继续活着，主线程弹崩溃页
    //     · ★主线程★崩 ⇒ UIKit 在信号上下文里不能调用，只能落盘（下次启动会展示）
    {
        int fd2 = open(gA2CrashReportPath, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd2 >= 0) {
            char head[192];
            int n2 = snprintf(head, sizeof(head), "崩溃信号: %d\n时间戳: %ld\n\n栈:\n", sig, (long)time(NULL));
            if (n2 > 0) { ssize_t w = write(fd2, head, (size_t)n2); (void)w; }
            void *stack2[64];
            int frames2 = backtrace(stack2, 64);
            backtrace_symbols_fd(stack2, frames2, fd2);
            close(fd2);
        }
        gA2CrashSignal = sig;
    }

    if (pthread_main_np() == 0) {
        // 非主线程：让这条线程安静退出，进程留着给主线程弹崩溃页
        pthread_exit(NULL);
    }

    // 恢复默认处理器后重新触发，让系统也记录一份
    signal(sig, SIG_DFL);
    raise(sig);
}

@implementation A2CrashGuard

+ (void)install {
    // 1. ObjC 异常：可以拿到完整的 NSException 信息
    NSSetUncaughtExceptionHandler(&A2HandleException);

    // ★崩溃报告文件路径 + 主线程轮询（崩溃时非主线程退出、主线程弹页）★
    {
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *p = [docs stringByAppendingPathComponent:@".a2_crash_report.txt"];
        snprintf(gA2CrashReportPath, sizeof(gA2CrashReportPath), "%s", p.UTF8String ?: "");
        // 主线程每 0.4s 看一次标志；一旦置位就把崩溃页弹出来（只弹一次）
        if (gA2CrashPollTimer != nil) {
            dispatch_source_cancel(gA2CrashPollTimer);
            gA2CrashPollTimer = nil;
        }
        gA2CrashPollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                   dispatch_get_main_queue());
        dispatch_source_set_timer(gA2CrashPollTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                                  (uint64_t)(0.4 * NSEC_PER_SEC), (uint64_t)(0.05 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(gA2CrashPollTimer, ^{
            if (gA2CrashSignal == 0) return;
            static BOOL shown = NO;
            if (shown) return;
            shown = YES;
            NSString *path = @(gA2CrashReportPath);
            NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
            if (text.length > 4000) text = [text substringFromIndex:text.length - 4000];
            UIViewController *top = [A2LaunchAlertPresenter topViewController];
            // 与「上次启动异常」统一：整页崩溃报告（可滚动 + 导出日志），不用弹窗。
            // ★2026-11-01 默认不弹★（与 A2AppDelegate 同一口径；A2_CRASH_UI=on 才展示）
            const char *cv = getenv("A2_CRASH_UI");
            const BOOL crashUIShown = (cv != NULL &&
                (strcmp(cv, "on") == 0 || strcmp(cv, "1") == 0 || strcmp(cv, "yes") == 0));
            if (!crashUIShown) {
                NSLog(@"[A2-CRASH-UI] 崩溃页默认关闭 ⇒ 只落盘不展示");
                return;
            }
            A2CrashReportViewController *vc =
                [[A2CrashReportViewController alloc] initWithReport:(text ?: @"（无崩溃信息）")
                                                             logPath:A2Log.currentLogPath];
            UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
            [nav a2_presentFromRightFrom:top];   // ★iOS 横向推入★
        });
        dispatch_resume(gA2CrashPollTimer);
    }

    // 2. 信号：捕获野指针访问、断言失败等
    signal(SIGABRT, A2SignalHandler);
    signal(SIGSEGV, A2SignalHandler);
    signal(SIGBUS,  A2SignalHandler);
    signal(SIGILL,  A2SignalHandler);
    signal(SIGFPE,  A2SignalHandler);
    // ★SIGTRAP 绝不能交给 A2SignalHandler★
    //   JIT（StikJIT / 内置 JIT / brk #0x69 / brk #0xf00d）会用 SIGTRAP 做握手；
    //   这个处理器在非主线程上调用 pthread_exit(NULL)，而 GCD 工作线程不是
    //   pthread_create 创建的 ⇒ libpthread 直接 bugtrap：
    //     "pthread_exit() called from a thread not created by pthread_create()"
    //   真机 ips 已实证（Air2-2026-11-28-213207.ips：enableBuiltInJIT → a2_log →
    //   A2SignalHandler → pthread_exit → SIGKILL）。
    //   正确归属：SIGTRAP 交给 a2_signal_guard 的温和陷阱守卫（跳过 brk、x0=0）。
    a2_jit_install_graceful_trap();
}

/// ObjC 未捕获异常处理器
static void A2HandleException(NSException *exception) {
    NSMutableString *log = [NSMutableString string];
    [log appendString:@"=== 未捕获异常 ==="];
    [log appendFormat:@"\n名称: %@", exception.name];
    [log appendFormat:@"\n原因: %@", exception.reason];
    [log appendString:@"\n调用栈:"];
    for (NSString *frame in exception.callStackSymbols) {
        [log appendFormat:@"\n  %@", frame];
    }
    [log appendFormat:@"\n用户信息: %@", exception.userInfo];

    // 用 %@ 透传，避免堆栈里的 % 被当成格式符
    [A2Log log:@"%@", log];
}

@end
