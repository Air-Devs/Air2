//
//  LauncherPreferences.m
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
//  ★这是一个「壳」，不是一份实现★（与 ADR-029 对 PLProfiles 的口径相同）：
//  上游 `LauncherPreferences.m` 有二十多个函数、各自读 NSUserDefaults 的私有键；
//  本仓的真源只有两个（`A2Settings` 的通用对象读写 + `A2JavaRuntimeCatalog` 的目录表），
//  所以这里只做「形状翻译」，不新建任何一份偏好真相（O5）。
//
//  ★为什么只有这 5 个函数★：隔离区里只有 `JavaLauncher.m` 会进编译，它实际调用的
//  就这 5 个（2026-12-12 实测：getPrefObject 17 次 / getPrefBool 13 次 /
//  getEntitlementValue 4 次 / getSelectedJavaHome 3 次 / setPrefObject 2 次）。
//  头里另外二十多个一次都没被调用 —— ★不要顺手实现★：未被调用的 C 函数不会造成
//  链接缺失，实现了反而多一份「看起来有语义、其实没人验」的代码。
//

#import "LauncherPreferences.h"

#import "A2Settings.h"
#import "A2JavaRuntimeCatalog.h"
#import "A2LaunchContract.h"

#import <Security/Security.h>

#pragma mark - 通用对象读写

id getPrefObject(NSString *key) {
    if (key.length == 0) return nil;
    return [A2Settings.shared objectValueForKey:key];
}

BOOL getPrefBool(NSString *key) {
    id value = getPrefObject(key);
    if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value boolValue];
    // ★字符串形态要认★：Pojav 的旧配置文件里有 "true"/"false"/"1"/"0"。
    // A2Settings 只保证「能进 JSON」，不保证类型 —— 不认字符串的话，老用户把开关
    // 从 ON 改成 OFF 会静默失效（读到 @"false" 当 NO 还行，读到 @"true" 也当 NO 就错了）。
    if ([value isKindOfClass:NSString.class]) return [(NSString *)value boolValue];
    return NO;
}

void setPrefObject(NSString *key, id value) {
    if (key.length == 0) return;
    NSError *error = nil;
    if (![A2Settings.shared updateObjectValue:value forKey:key error:&error]) {
        // ★写失败必须留痕★：A2Settings 的失败方式是「整次保存静默跳过」
        // （`dataWithJSONObject:` 返回 nil ⇒ 不写盘），用户看到的是
        // 「改了设置，重启又变回去」，而日志里什么都没有。这里把原因打出来。
        NSLog(@"[PREF] 写入失败 key=%@ err=%@", key, error.localizedDescription ?: @"(未给原因)");
    }
}

#pragma mark - entitlements

BOOL getEntitlementValue(NSString *key) {
    if (key.length == 0) return NO;

    // 沙盒里读自己的 entitlements 需要 SecTask —— `SecTaskCreateFromSelf` 在 iOS 上
    // 是公开 API（与上游 JavaLauncher 的用法一致）。读不到就返回 NO，
    // ★不要猜 YES★：`increased-memory-limit` 被误判为 YES 会让 JVM 按更大堆启动，
    // 最终由 jetsam 静默杀掉（无崩溃报告、日志突然截断）。
    SecTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (task == NULL) return NO;

    CFTypeRef value = SecTaskCopyValueForEntitlement(task, (__bridge CFStringRef)key, NULL);
    CFRelease(task);
    if (value == NULL) return NO;

    BOOL granted = NO;
    if (CFGetTypeID(value) == CFBooleanGetTypeID()) {
        granted = CFBooleanGetValue((CFBooleanRef)value) ? YES : NO;
    } else if (CFGetTypeID(value) == CFStringGetTypeID()) {
        granted = [(__bridge NSString *)value boolValue];
    }
    CFRelease(value);
    return granted;
}

#pragma mark - JRE 选择

NSString *getSelectedJavaHome(NSString *defaultJRETag, int minVersion) {
    // ★上游的 `tag` 槽位（1_17_newer / 1_16_5_older / execute_jar）在本仓不存在★：
    //  本仓的运行时是随包的四个目录（java-8/17/21/25-openjdk），选择口径是
    //  「major >= minVersion 且 libjvm 布局可用」。tag 只用来打日志，
    //  免得以后有人以为「tag 没生效 = 选错了」。
    (void)defaultJRETag;

    NSString *root = [[[NSBundle mainBundle] bundlePath]
                      stringByAppendingPathComponent:[A2JavaRuntimeCatalog javaRuntimesDirectoryName]];
    if (root.length == 0) return nil;

    // ① 用户显式选过的目录名优先 —— 但必须同时满足「版本够 + 布局可用」，
    //    否则用户选了 java-8 去跑要求 17 的版本，这里会静默返回 nil 让上层报
    //    「未内置运行时」，那种错误信息会把人引到「包缺 JRE」上，与真实原因无关。
    NSString *selected = [[NSUserDefaults standardUserDefaults] stringForKey:A2SelectedJavaRuntimePrefKey];
    if (selected.length > 0) {
        NSInteger major = [A2JavaRuntimeCatalog majorVersionForDirectoryName:selected];
        NSString *home = [root stringByAppendingPathComponent:selected];
        if (major >= minVersion && [A2JavaRuntimeCatalog isUsableJavaHome:home]) {
            return home;
        }
        NSLog(@"[PREF] 用户选择的运行时不可用于本次启动：%@（major=%ld 需要 >=%d，usable=%d）",
              selected, (long)major, minVersion,
              [A2JavaRuntimeCatalog isUsableJavaHome:home] ? 1 : 0);
    }

    // ② 没选 / 选了但不够 ⇒ 取「满足要求的最小档」。
    //    ★不要取最新的★：java-25 起 VM 的常驻开销明显大于 java-17，
    //    老版本（1.13–1.16）本来只要 8/17，拿 25 去跑只会更容易撞内存上限。
    NSInteger bestMajor = NSIntegerMax;
    NSString *bestHome = nil;
    for (NSString *name in [A2JavaRuntimeCatalog allDirectoryNames]) {
        NSInteger major = [A2JavaRuntimeCatalog majorVersionForDirectoryName:name];
        if (major <= 0 || major < minVersion || major >= bestMajor) continue;
        NSString *home = [root stringByAppendingPathComponent:name];
        if (![A2JavaRuntimeCatalog isUsableJavaHome:home]) continue;
        bestMajor = major;
        bestHome = home;
    }
    return bestHome;
}
