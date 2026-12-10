//
//  A2DiagnosticsSettings.m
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
//  运行日志的读侧。日志由 Utils 的 A2Log 落盘（Documents/lastlog.txt，
//  上次会话留档为 lastlog.old.txt），崩溃信息也写进同一份日志。
//  这里直接调 A2Log 取路径，不再自己拼文件名 —— 层向上 UI 依赖 Utils
//  是允许的（Utils 是全层共用的叶子），路径只有一个出口。
//

#import "A2DiagnosticsSettings.h"
#import "A2SettingsSection.h"
#import "A2SettingsRow.h"
#import "A2Toast.h"
#import "A2ThemeManager.h"
#import "A2Log.h"
#import "A2PojavBackendDiagnostics.h"   // 开关与探测的唯一读写点（UI 只调用，不拼 key）
#import "A2RuntimeBundleCheck.h"       // 包内清单（只读）

@implementation A2DiagnosticsSettings

#pragma mark - JVM 入口三态

// ★`A2ForceJNIPath` 是「键存在与否 + 值」两维语义，两态开关表达不了★：
//   nil = 自动（java-8 ⇒ JLI / 现代 ⇒ JNI）；@NO = 强制 JLI；@YES = 强制 JNI。
//   ★这里不新增偏好键★：native 侧 a2_launch.m 读的就是这个键，再开一个就是两份真相
//   （而且是"哪个优先"都说不清的那种两份真相）。
+ (NSInteger)entryModeIndex {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if ([d objectForKey:@"A2ForceJNIPath"] == nil) return 0;              // 自动
    return [d boolForKey:@"A2ForceJNIPath"] ? 2 : 1;                      // 2=JNI 1=JLI
}

+ (NSString *)entryModeText {
    switch ([self entryModeIndex]) {
        case 1:  return @"强制 JLI（pJLI_Launch）";
        case 2:  return @"强制 JNI（JNI_CreateJavaVM）";
        default: return @"自动（java-8→JLI / 现代→JNI）";
    }
}

+ (A2SettingsSection *)buildWithHost:(UIViewController *)host {
    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:@"运行日志"];
    [section addRow:[self rowForTitle:@"本次会话日志"
                                 path:[A2Log currentLogPath]
                                 host:host]];
    [section addRow:[self rowForTitle:@"上次会话日志"
                                 path:[A2Log previousLogPath]
                                 host:host]];
    section.footerText = @"崩溃信息写入同一份日志。可在「文件」App 的 Air2 目录里打开、导出。";
    return section;
}

/// 一行对应一个日志文件：无文件则置灰不可点。
+ (A2SettingsRow *)rowForTitle:(NSString *)title
                          path:(NSString *)path
                          host:(UIViewController *)host {
    A2SettingsRow *row = [[A2SettingsRow alloc] init];
    row.symbolName = @"doc.text";
    row.title = title;

    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    BOOL hasLog = attrs != nil;
    if (hasLog) {
        NSNumber *size = attrs[NSFileSize];
        NSDate *date = attrs[NSFileModificationDate];
        NSString *sizeText = [self displaySize:size.longLongValue];
        NSString *dateText = date ? [self displayDate:date] : @"";
        row.subtitle = [NSString stringWithFormat:@"%@ · %@", sizeText, dateText];
    } else {
        row.subtitle = @"暂无";
    }
    row.accessory = hasLog
        ? A2SettingsRowAccessoryDisclosure
        : A2SettingsRowAccessoryNone;
    if (hasLog) {
        row.onTap = ^{
            [self showLogAtPath:path title:title from:host];
        };
    }
    return row;
}

+ (void)showLogAtPath:(NSString *)path
                title:(NSString *)title
                 from:(UIViewController *)host {
    NSString *log = [NSString stringWithContentsOfFile:path
                                              encoding:NSUTF8StringEncoding
                                                 error:nil];
    if (!log.length) {
        [A2Toast show:@"日志为空" inView:host.view];
        return;
    }
    // 日志可能很长（堆栈），弹窗只看前 2000 字，全文走文件 App 取。
    NSString *preview = log.length > 2000
        ? [[log substringToIndex:2000] stringByAppendingString:@"\n…（已截断）"] : log;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:(title.length ? title : @"日志")
                                                                   message:preview
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"关闭"
                                            style:UIAlertActionStyleCancel handler:nil]];
    [host presentViewController:alert animated:YES completion:nil];
}

+ (NSString *)displaySize:(long long)n {
    if (n < 1024) return [NSString stringWithFormat:@"%lld B", n];
    if (n < 1024 * 1024) return [NSString stringWithFormat:@"%.1f KB", n / 1024.0];
    return [NSString stringWithFormat:@"%.1f MB", n / 1048576.0];
}

+ (NSString *)displayDate:(NSDate *)date {
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"M-d HH:mm";
    });
    return [fmt stringFromDate:date];
}

#pragma mark - iPhone Duo 形态模拟

+ (NSString *)duoModeText:(NSInteger)mode {
    switch (mode) {
        case 1: return @"内屏 · 整屏";
        case 2: return @"内屏 · 分屏(占一半)";
        case 3: return @"折叠 · 外屏";
        default: return @"关闭";
    }
}

+ (NSString *)duoOrientationText:(NSInteger)o {
    switch (o) {
        case 1: return @"竖屏";
        case 2: return @"横屏";
        default: return @"跟随设备";
    }
}

/// 诊断页的「Duo 形态模拟」区：点一下循环切换，下次进游戏即生效；
/// 已在游戏内则发通知让窗口立刻重排（原生侧监听 A2DuoSimChanged）。
+ (A2SettingsSection *)buildLaunchChainSectionWithHost:(UIViewController *)host {
    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:@"启动链"];

    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    BOOL on = [d boolForKey:@"debug.rt_p1_runtime"];

    A2SettingsRow *row = [[A2SettingsRow alloc] init];
    row.symbolName = @"bolt.horizontal.circle";
    row.title = @"自研启动链（实验）";
    row.subtitle = @"开：走 runtime_native 自研链；关：走原启动链（默认关）";
    row.accessory = A2SettingsRowAccessorySwitch;
    row.on = on;
    row.onToggle = ^(BOOL isOn) {
        [d setBool:isOn forKey:@"debug.rt_p1_runtime"];
        [d synchronize];
        [A2Log log:@"[RT-P1][SWITCH] 设置页切换：runtime 链=%@", isOn ? @"开" : @"关"];
        [A2Toast show:(isOn ? @"自研启动链：开（下次启动生效）" : @"自研启动链：关（下次启动生效）")
               inView:host.view];
    };
    [section addRow:row];

    section.footerText = @"仅供排障使用：两条链的行为差异会影响 JIT/渲染器加载，非必要不要长期开启。";
    return section;
}

+ (A2SettingsSection *)buildBackendSectionWithHost:(UIViewController *)host {
    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:@"游戏后端"];

    // ========================================================================
    // ① JVM 入口（★这一行真的会改变启动行为★，与下面的门面开关不同）
    // ------------------------------------------------------------------------
    // native 的 `Auto` 口径是「java-8 ⇒ JLI、现代 ⇒ JNI」（见 a2_launch.m 的入口选择段）。
    // `A2ForceJNIPath` 这个偏好键早就在，但此前只能靠 `defaults write` 或改代码才能动 ——
    // 设备在场时那是不可接受的成本（改一次要重签一次包）。
    //
    // ★为什么这一行比「Pojav 后端」更值得先测★：两条链真正的差别是 **JVM 入口**，
    //   而不是「另一个启动器」。把 26.2 从 JNI 切到 JLI 只是一次入口替换，
    //   argv / classpath / 计划 / JIT 闰门全部不变 ⇒ 成败能被单一变量解释。
    //   而 pojav 门面那条路还依赖协调方（Phase 2）来产出 request，短期跑不起来。
    //
    // ★三态而不是开关★：`A2ForceJNIPath` 是「有没有这个键 + 值」两维语义
    //   （nil = 自动 / NO = 强制 JLI / YES = 强制 JNI），做成两态开关必然把
    //   「自动」吞掉。★关掉时必须 removeObjectForKey，不能写 NO★ —— 写 NO 是"强制 JLI"。
    // ========================================================================
    A2SettingsRow *entryRow = [[A2SettingsRow alloc] init];
    entryRow.symbolName = @"arrow.triangle.branch";
    entryRow.title = @"JVM 入口";
    entryRow.subtitle = @"自动 = java-8 走 JLI、现代走 JNI；强制项对所有版本生效（★真的会改变下一次启动★）";
    entryRow.accessory = A2SettingsRowAccessoryDisclosure;
    entryRow.valueText = [self entryModeText];
    // ★weak 自引用★：`onTap` 被 row 持有，block 再强引用 row 就是环。
    //   少了这一步，切完三态后行上的值文本还是旧的那一行 —— 而"当前到底是哪一态"
    //   恰恰是这个开关唯一需要看清的东西（toast 会消失，行不会）。
    __weak A2SettingsRow *weakEntryRow = entryRow;
    entryRow.onTap = ^{
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        NSInteger next = ([self entryModeIndex] + 1) % 3;
        switch (next) {
            case 0: [d removeObjectForKey:@"A2ForceJNIPath"]; break;   // 自动
            case 1: [d setBool:NO  forKey:@"A2ForceJNIPath"]; break;   // 强制 JLI
            default: [d setBool:YES forKey:@"A2ForceJNIPath"]; break;  // 强制 JNI
        }
        [d synchronize];
        [A2Log criterion:@"[RT-ENTRY][SWITCH] 设置页切换 JVM 入口 → %@（A2ForceJNIPath=%@）",
         [self entryModeText], ([d objectForKey:@"A2ForceJNIPath"] == nil ? @"未设(自动)" : ([d boolForKey:@"A2ForceJNIPath"] ? @"YES" : @"NO"))];
        weakEntryRow.valueText = [self entryModeText];
        [A2Toast show:[NSString stringWithFormat:@"JVM 入口：%@（下次启动生效）", [self entryModeText]]
               inView:host.view];
    };
    [section addRow:entryRow];

    // ② 包内自检（★只读★：装完包第一件事就是确认该在的都在）
    A2SettingsRow *bundleRow = [[A2SettingsRow alloc] init];
    bundleRow.symbolName = @"shippingbox";
    bundleRow.title = @"包内自检";
    bundleRow.subtitle = @"逐项检查渲染器 / 三件套 / 四套 JRE / JIT 脚本是否真的在包里（只读）";
    bundleRow.accessory = A2SettingsRowAccessoryDisclosure;
    bundleRow.onTap = ^{
        NSString *line = [A2RuntimeBundleCheck logSummary];
        [A2Log log:@"[BUNDLE] 明细：\n%@", [A2RuntimeBundleCheck reportText]];
        // Toast 只放结论：逐项明细在日志里，塞进 Toast 会被截断成一句没用的话。
        [A2Toast show:([A2RuntimeBundleCheck allRequiredPresent]
                       ? @"必需项齐全（明细已写入日志）"
                       : @"★必需项有缺失★（明细已写入日志）")
               inView:host.view];
        (void)line;
    };
    [section addRow:bundleRow];

    // 开关：只调诊断层的 setEnabled（key 的唯一读写点在那儿，这里不拼字符串）
    A2SettingsRow *toggle = [[A2SettingsRow alloc] init];
    toggle.symbolName = @"cpu";
    toggle.title = @"Pojav 后端（实验）";
    toggle.subtitle = @"开：门面允许真启动；关：一个字节的 native 都不碰（默认关）";
    toggle.accessory = A2SettingsRowAccessorySwitch;
    toggle.on = [A2PojavBackendDiagnostics isEnabled];
    toggle.onToggle = ^(BOOL isOn) {
        [A2PojavBackendDiagnostics setEnabled:isOn];
        // ★不要写"下次启动生效"★：协调方（Phase 2）还没接，开了也不会有任何启动变化；
        //   而同一组的 footer 正写着"不会改变任何启动行为" —— 两句话互相打脸时，
        //   测试者只会相信那句更乐观的。
        [A2Toast show:(isOn ? @"Pojav 后端：开（仅记录，尚无调用点）"
                            : @"Pojav 后端：关（与接线前完全相同）")
               inView:host.view];
    };
    [section addRow:toggle];

    // 探测：实例化门面 + 打印 statusLine。★不启动 JVM★
    A2SettingsRow *probe = [[A2SettingsRow alloc] init];
    probe.symbolName = @"stethoscope";
    probe.title = @"打印后端状态";
    probe.subtitle = @"把 armed / entry / java 与 provider 状态写进日志（不启动 JVM）";
    probe.accessory = A2SettingsRowAccessoryDisclosure;
    probe.onTap = ^{
        // ★只调一次★：diagnosticLine 内部已经把判据行写进日志（A2Log.criterion）。
        //   这里再 log 一遍会让同一行出现两次，判读脚本取"最后一条"虽无碍，
        //   但日志里出现成对重复行会把时间线读歪。
        (void)[A2PojavBackendDiagnostics diagnosticLine];
        [A2Toast show:@"已写入日志（设置 › 关于 › 日志）" inView:host.view];
    };
    [section addRow:probe];

    // ★必须写清"打开也不会有启动发生"★：协调方（Phase 2）还没接，
    //   否则测试者会以为开了开关就该走 Pojav，然后把"没变化"读成"开关坏了"。
    // ★同时要说清「JVM 入口」那一行是真的会变★ —— 两句话放在一起才不会被混淆：
    //   同一个分组里，一行真的改行为、另一行不改，只写其中一句都会误导。
    section.footerText = @"「JVM 入口」会真的改变下一次启动（自动 / 强制 JLI / 强制 JNI，对所有版本生效）；"
                         "「Pojav 后端」目前只有开关与探测，还没有调用点会真的走它（协调方属 Phase 2），"
                         "所以打开它不会改变任何启动行为 —— 日志里出现 armed=1 只说明开关链路是通的。";
    return section;
}

+ (A2SettingsSection *)buildDuoSimSectionWithHost:(UIViewController *)host {
    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:@"iPhone Duo 形态模拟"];

    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSInteger mode = [d integerForKey:@"A2DuoSimMode"];
    NSInteger orient = [d integerForKey:@"A2DuoSimOrientation"];

    A2SettingsRow *modeRow = [[A2SettingsRow alloc] init];
    modeRow.symbolName = @"rectangle.split.2x1";
    modeRow.title = @"屏幕形态";
    modeRow.subtitle = @"模拟内屏整屏 / 分屏占一半 / 折叠外屏";
    modeRow.valueText = [self duoModeText:mode];
    modeRow.accessory = A2SettingsRowAccessoryDisclosure;
    modeRow.onTap = ^{
        NSInteger next = ([d integerForKey:@"A2DuoSimMode"] + 1) % 4;
        [d setInteger:next forKey:@"A2DuoSimMode"];
        [A2Log log:@"[A2-DUO] 形态模拟 → %@（%ld）", [self duoModeText:next], (long) next];
        [NSNotificationCenter.defaultCenter postNotificationName:@"A2DuoSimChanged" object:nil];
        [host.view setNeedsLayout];
        [A2Toast show:[NSString stringWithFormat:@"形态：%@", [self duoModeText:next]] inView:host.view];
    };
    [section addRow:modeRow];

    A2SettingsRow *orientRow = [[A2SettingsRow alloc] init];
    orientRow.symbolName = @"rectangle.portrait.rotate";
    orientRow.title = @"方向";
    orientRow.subtitle = @"模拟竖屏 / 横屏（折叠与分屏都会遇到）";
    orientRow.valueText = [self duoOrientationText:orient];
    orientRow.accessory = A2SettingsRowAccessoryDisclosure;
    orientRow.onTap = ^{
        NSInteger next = ([d integerForKey:@"A2DuoSimOrientation"] + 1) % 3;
        [d setInteger:next forKey:@"A2DuoSimOrientation"];
        [A2Log log:@"[A2-DUO] 形态方向 → %@（%ld）", [self duoOrientationText:next], (long) next];
        [NSNotificationCenter.defaultCenter postNotificationName:@"A2DuoSimChanged" object:nil];
        [A2Toast show:[NSString stringWithFormat:@"方向：%@", [self duoOrientationText:next]] inView:host.view];
    };
    [section addRow:orientRow];

    section.footerText = @"改完直接进游戏即可看到效果；游戏内切换会立即重排。用来在没有 Duo 真机的条件下验证布局。";
    return section;
}



@end
