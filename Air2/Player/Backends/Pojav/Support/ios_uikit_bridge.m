//
//  ios_uikit_bridge.m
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
//  ★桩，不是实现★（B-4.3）：`JavaLauncher.m` 实际只用到 3 个符号（实测）：
//    showDialog（20 处，报错/确认）、UIKit_returnToSplitView（6 处，失败回启动器）、
//    tmpRootVC（1 处，置 nil）。
//  头里另外 7 个（剪贴板、surface VC、方向锁、AWT 输入…）一次都没被调用 ——
//  ★不实现★：未被调用的 C 函数不会造成链接缺失，写了也只是没人验的代码。
//
//  为什么 showDialog 先打成日志而不是弹 UI：T4 阶段必然黑屏（surface 未接，§8），
//  这时弹窗会把「入口是否通了」这件事盖住；而且 `showDialog` 可能从建 VM 的
//  子线程调用，UIAlertController 只能在主线程 —— 现在实现它，等于先埋一个
//  「偶发主线程断言」。等 B-5 接 surface 时按宿主的主线程投递重写。
//

#import "ios_uikit_bridge.h"

/// 上游在多处把它当「当前根 VC」用（这里只被置 nil，没有任何读）。
/// 仍然要定义：它是 `extern` 变量，有 1 处写引用 ⇒ 缺定义会在链接期报 undefined symbol。
UIViewController *tmpRootVC = nil;

/// 宿主回启动器的通知名。`UIKit_returnToSplitView` 的桩只负责发它，
/// 谁来收由协调层决定（B-4.7）—— 桩不该知道 UI 栈长什么样。
NSNotificationName const A2PojavReturnToLauncherNotification = @"A2PojavReturnToLauncher";

void showDialog(NSString *title, NSString *message) {
    NSLog(@"[POJAV-DIALOG] %@ — %@", title ?: @"", message ?: @"");
}

void UIKit_returnToSplitView(void) {
    NSLog(@"[POJAV-UI] returnToSplitView（桩：发通知给协调层）");
    [NSNotificationCenter.defaultCenter postNotificationName:A2PojavReturnToLauncherNotification
                                                      object:nil];
}
