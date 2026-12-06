//
//  main.m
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
//
//  应用入口。
//
//  语言策略：本项目主用 Objective-C，Swift 仅保留为极少量衔接点。
//  入口保持 ObjC，是为了让启动路径上不引入 Swift 运行时初始化开销
//  （iOS 上 Swift runtime 首次加载约几十毫秒，对启动器来说没必要付这个成本）。
//

#import <UIKit/UIKit.h>
#include <limits.h>
#import "A2AppDelegate.h"
#import "A2CrashGuard.h"
#import "A2Log.h"
#import "a2_jli_launch.h"   // ★macOS JLI 二段式：libjli 会回调宿主 main
// Natives/Support：native 层判据行的统一出口（a2_log_criterion / a2_log_set_sink）。
// ★App → Natives 是允许方向★（见 docs/ARCHITECTURE.md 顶层表：`Air2/` 允许依赖 `Natives`）。
// 装配点放在这里，是因为只有 main() 同时看得到两侧：Natives 侧不认识 A2Log（它只依赖 Libraries），
// 所以「判据行落进会话日志文件」这件事必须由这里把 A2Log 的落点注进去。
#import "a2_log.h"

__attribute__((visibility("default"))) int main(int argc, char *argv[]) {
    // ★macOS JLI 二段式★ libjli 第一次 JLI_Launch 会 dlsym(RTLD_DEFAULT,"main")
    //   在 pthread 上回调宿主 main（argv 是 java 参数）。这里必须识别并再调一次
    //   JLI_Launch；否则会把 UIApplicationMain 在后台线程再跑一遍。
    int jliRC = a2_jli_reentry_if_pending(argc, (const char **)argv);
    if (jliRC != INT_MIN) {
        return jliRC;
    }

    NSString *delegateName = NSStringFromClass([A2AppDelegate class]);
    @autoreleasepool {
        // 崩溃兜底要在最早时机注册 —— 之后任何一行代码崩溃都能留下线索。
        // 这个环境没有调试器，日志是唯一的定位手段。
        [A2CrashGuard install];

        // ★控制台归档★：把 stderr 接进 Documents/latestlog.txt（启动时轮转、运行中超上限就地轮转）。
        // 接上之后，native 层（NSLog / a2_log_* / printf）与控制台的每一行都落文件，
        // 不再只存在于 Xcode / Console.app。放在 startSession 之前 —— 越早接上漏得越少。
        // ★顺序★：先 startSession（轮转 lastlog.txt 并打开句柄），再把 stderr dup2 到
        //   同一个文件 —— 反过来会把 stderr 接到刚被改名成 .old 的那份上。
        [A2Log startSession];

        // 再轮转日志（上一次会话留档为 lastlog.old.txt）。
        // 必须早于任何业务日志，否则上一轮的日志会被本轮内容污染。
        [A2Log archiveStderr];

        // ★2026-11-08 MG 配置（对齐老 Air tree510 的 JavaLauncher.init_loadMobileGluesConfig）★
        //   关键：customGLVersion=40 让 MG 对外声称 GL 4.0（十进制 40 = 4.0.0），
        //   MC 才会走桌面 GL 路径；否则按 GLES 语义渲染 ⇒ 有声音无画面。
        //   ★enableExtDirectStateAccess 必须为 0★：老 Air 的 A/B 实证（同机同 MG 2.0.17）
        //   DSA=1 → swap 健康、render-texture 探针全零、黑屏；DSA=0 → 正常出画面。
        //   enableExtGL43 老 Air 不写（MG Apple 分支不读这键），这里也删掉。
        //   ★用户可调★：设置 → 游戏 → MobileGlues（实验）里的值从这里读；不再写死。
        {
            NSString *mgRoot = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
            NSString *mgDir = [mgRoot stringByAppendingPathComponent:@"MG"];
            [[NSFileManager defaultManager] createDirectoryAtPath:mgDir
                                      withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *cfgPath = [mgDir stringByAppendingPathComponent:@"config.json"];
            NSUserDefaults *mgDefaults = NSUserDefaults.standardUserDefaults;
            BOOL dsa = [mgDefaults objectForKey:@"A2MGDSA"] ? [mgDefaults boolForKey:@"A2MGDSA"] : NO;
            NSInteger glVersion = [mgDefaults objectForKey:@"A2MGGLVersion"]
                ? [mgDefaults integerForKey:@"A2MGGLVersion"] : 40;
            NSInteger cacheMB = [mgDefaults objectForKey:@"A2MGCacheMB"]
                ? [mgDefaults integerForKey:@"A2MGCacheMB"] : 128;
            NSInteger ignoreError = [mgDefaults objectForKey:@"A2MGIgnoreError"]
                ? [mgDefaults integerForKey:@"A2MGIgnoreError"] : 1;
            NSDictionary *cfg = @{ @"enableAngle": @2,
                                   @"enableExtDirectStateAccess": @(dsa),
                                   @"maxGlslCacheSize": @(cacheMB),
                                   @"customGLVersion": @(glVersion),
                                   @"ignoreError": @(ignoreError) };
            NSData *d = [NSJSONSerialization dataWithJSONObject:cfg options:0 error:nil];
            [d writeToFile:cfgPath atomically:YES];
            setenv("MG_DIR_PATH", mgDir.UTF8String, 1);
            // 后端不在这里写死：空 = 让 MG 走自己的默认（老 Air/Amethyst 就是这样）；
            // 用户在 MobileGlues 面板里显式选了才由 A2LaunchSession 下发。
        }   // stderr → 同一个 lastlog.txt（单文件模式）

        // ★接线★：native 侧的判据行（[RXPC]/[FRAME]/native 的 [A2-PAIRPIN]）
        // 经 a2_log_criterion → a2_log_session_sink 落进会话日志文件 lastlog.txt，
        // 与 Air2 侧的 [A2Log criterion:] 同一个落点 ⇒ 「运行日志」页一处看全。
        a2_log_set_sink(a2_log_session_sink);

        [A2Log log:@"main: 进入 UIApplicationMain"];
    // ★构建戳★：日志第一屏就能看到装的是哪一次构建（打包时 CFBundleVersion = 提交短 sha）
    {
        NSDictionary *info = NSBundle.mainBundle.infoDictionary;
        [A2Log log:@"[A2-BUILD] Air2 %@ (%@)",
                     info[@"CFBundleShortVersionString"] ?: @"?",
                     info[@"CFBundleVersion"] ?: @"?"];
        [A2Log log:@"[A2-BUILD] 日志文件：%@ | 控制台归档：%@",
                     [A2Log currentLogPath], [A2Log consoleLogPath]];
    }

        return UIApplicationMain(argc, argv, nil, delegateName);
    }
}
