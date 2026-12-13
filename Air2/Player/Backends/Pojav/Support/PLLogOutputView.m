//
//  PLLogOutputView.m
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
//  ★桩，不是实现★（B-4.3）：`JavaLauncher.m` 只调 `+handleExitCode:`（实测 5 处），
//  而真正的日志视图要挂在游戏 surface 上 —— surface 还没接（PHASE3 §8），
//  现在画一个浮层只会挡住后面要接的 `A2GameControlsView`。
//
//  所以这里只做两件事：① 退出码必须留痕（否则「游戏闪退」在日志里就是一行空白）；
//  ② 其它方法保持可调用但不做事，等 B-5 接 surface 时再填。
//

#import "PLLogOutputView.h"

@implementation PLLogOutputView

+ (void)handleExitCode:(int)code {
    // ★这条必须有★：T4 阶段 JVM 起来后会因为 surface 缺失而退出，
    // 没有这行日志，现场只能看到「黑屏然后回到启动器」。
    NSLog(@"[POJAV-EXIT] 游戏进程退出 code=%d（surface 未接，不弹 UI）", code);
}

+ (void)appendToLog:(NSString *)line {
    if (line.length == 0) return;
    NSLog(@"[POJAV-LOG] %@", line);
}

- (void)actionStartStopLogOutput {
}

- (void)actionToggleLogOutput {
}

- (void)dismissAndReturnToLauncher {
    NSLog(@"[POJAV-UI] dismissAndReturnToLauncher（桩）");
}

@end
