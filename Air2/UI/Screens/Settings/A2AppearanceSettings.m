//
//  A2AppearanceSettings.m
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
//  外观分组 —— 主题配色、外观模式、自定义背景。
//
//  主题配色用「大色盘弹窗」选择（对应 ZL2 的颜色主题对话框）：
//  用户在二维色盘上选一个种子色，再选配色风格，
//  由此推导出完整的亮暗两套色板。
//

#import "A2SettingsSections.h"
#import "A2DownloadEngine.h"
#import "A2Log.h"
#import "A2ControlsEditorViewController.h"
#import "A2SettingsSection.h"
#import "A2SettingsRow.h"
#import "A2NavigationController.h"
#import "A2ThemeManager.h"
#import "A2PaletteStyle.h"
#import "A2Metrics.h"
#import "A2Typography.h"
#import "A2Toast.h"
#import "A2OptionSheet.h"
#import "A2BackgroundSettingsViewController.h"
#import "A2ColorThemeDialog.h"
#import "A2CurseForgeAPI.h"
#import "A2MirrorResolver.h"
#import "A2Toast.h"
#import "A2HomeStore.h"   // 主页网格开关（home.ui.gridEnabled，默认 YES）

@implementation A2AppearanceSettings

+ (A2SettingsSection *)buildWithHost:(UIViewController *)host {
    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:@"主题"];

    A2ThemeManager *tm = A2ThemeManager.shared;

    // ---- 颜色主题 ----
    A2SettingsRow *themeRow = [[A2SettingsRow alloc] init];
    themeRow.symbolName = @"paintpalette.fill";
    themeRow.title = @"颜色主题";
    themeRow.subtitle = @"更改启动器的整体颜色";
    themeRow.valueText = tm.theme.displayName;
    themeRow.accessory = A2SettingsRowAccessoryDisclosure;

    // 右侧放当前主题的主色块
    UIView *swatch = [[UIView alloc] initWithFrame:CGRectZero];
    swatch.translatesAutoresizingMaskIntoConstraints = NO;
    swatch.layer.cornerRadius = 6;
    swatch.layer.cornerCurve = kCACornerCurveContinuous;
    [NSLayoutConstraint activateConstraints:@[
        [swatch.widthAnchor constraintEqualToConstant:24],
        [swatch.heightAnchor constraintEqualToConstant:24],
    ]];
    themeRow.customAccessoryView = swatch;
    swatch.backgroundColor = tm.scheme.cPrimary;

    __weak A2SettingsRow *weakRow = themeRow;
    __weak UIView *weakSwatch = swatch;
    themeRow.onTap = ^{
        A2ColorThemeDialog *dialog = nil;
        (void)dialog;
        [A2ColorThemeDialog presentFrom:host
                              seedColor:A2ThemeManager.shared.scheme.cPrimary
                                  style:(A2PaletteStyle)A2ThemeManager.shared.paletteStyle
                             onComplete:^(UIColor *color, A2PaletteStyle style, NSString *pluginThemeId) {
            A2ThemeManager *m = A2ThemeManager.shared;
            if (pluginThemeId.length > 0) {
                // 插件主题已由弹窗按 token 应用（含关自动取色 / 清手动种子色）。
                // ★这里绝不能写 customSeedColor★ —— 写下去插件色板当场被种子色推导覆盖。
                weakRow.valueText = m.theme.displayName;
                weakSwatch.backgroundColor = m.scheme.cPrimary;
                [A2Toast show:@"已应用插件主题" inView:host.view];
                return;
            }
            m.paletteStyle = style;
            m.customSeedColor = color;
            weakRow.valueText = m.theme.displayName;
            weakSwatch.backgroundColor = m.scheme.cPrimary;
            [A2Toast show:@"主题已更新" inView:host.view];
        }];
    };
    [section addRow:themeRow];

    // ---- 自动获取种子色（阿帅 2026-11-06 需求 ①②）----
    //   启用后优先用自定义背景图取色；没有背景图 ⇒ 不允许开启，保持主题色（需求②）。
    //   ★iOS 限制★ 系统壁纸没有公开读取接口，所以「种子图」只有自定义背景这一种来源。
    A2SettingsRow *autoSeedRow = [[A2SettingsRow alloc] init];
    autoSeedRow.symbolName = @"wand.and.stars";
    autoSeedRow.title = @"自动获取种子色";
    autoSeedRow.subtitle = @"用自定义背景图的颜色生成整套主题；没有背景图时不可开启";
    autoSeedRow.accessory = A2SettingsRowAccessorySwitch;
    autoSeedRow.on = A2ThemeManager.shared.autoSeedEnabled;
    __weak A2SettingsRow *weakAutoRow = autoSeedRow;
    __weak A2SettingsRow *weakThemeRow2 = themeRow;
    __weak UIView *weakSwatch2 = swatch;
    autoSeedRow.onToggle = ^(BOOL isOn) {
        A2ThemeManager *m = A2ThemeManager.shared;
        if (![m enableAutoSeed:isOn]) {
            // 需求②：取不到种子图 ⇒ 开关回到关，并说明原因（不静默失败）
            weakAutoRow.on = NO;
            [A2Toast show:@"需要先设置自定义背景图，才能自动取色" inView:host.view];
            return;
        }
        weakThemeRow2.valueText = m.theme.displayName;
        weakSwatch2.backgroundColor = m.scheme.cPrimary;
        [A2Toast show:isOn ? @"已启用自动取色" : @"已改回手动主题" inView:host.view];
    };
    [section addRow:autoSeedRow];

    // ---- 外观模式 ----
    A2SettingsRow *appearanceRow = [[A2SettingsRow alloc] init];
    appearanceRow.symbolName = @"circle.lefthalf.filled";
    appearanceRow.title = @"深色模式";
    switch (tm.appearanceMode) {
        case A2AppearanceModeLight: appearanceRow.valueText = @"浅色"; break;
        case A2AppearanceModeDark:  appearanceRow.valueText = @"深色"; break;
        default:                    appearanceRow.valueText = @"跟随系统"; break;
    }
    appearanceRow.accessory = A2SettingsRowAccessoryDisclosure;
    // row 持有 block，block 里若强引用 row 会循环 —— 用 weak
    __weak A2SettingsRow *weakAppearanceRow = appearanceRow;
    appearanceRow.onTap = ^{
        A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"深色模式" message:nil];
        NSArray<NSString *> *names = @[@"跟随系统", @"浅色", @"深色"];
        A2AppearanceMode current = A2ThemeManager.shared.appearanceMode;
        for (NSInteger i = 0; i < (NSInteger)names.count; i++) {
            NSInteger mode = i;
            [sheet addOptionWithTitle:names[i]
                             selected:(mode == (NSInteger)current)
                          destructive:NO
                              handler:^{
                A2ThemeManager.shared.appearanceMode = (A2AppearanceMode)mode;
                weakAppearanceRow.valueText = names[mode];
            }];
        }
        [sheet presentFrom:host];
    };
    [section addRow:appearanceRow];

    // ---- 转场动画（用户可选）----
    //  落盘 = NSUserDefaults 键 ui.transitionStyle（见 A2NavigationController 的 preferredTransitionStyle）
    A2SettingsRow *transRow = [[A2SettingsRow alloc] init];
    transRow.symbolName = @"rectangle.arrowtriangle.2.inward";
    transRow.title = @"转场动画";
    // ★只列前三种★ 主页那五个入口固定是「放大展开」，不在这里选
    NSArray<NSString *> *transNames = @[@"缩放淡入", @"从底部滑入", @"横向推入"];
    __weak A2SettingsRow *weakTransRow = transRow;
    A2TransitionStyle curTrans = [A2NavigationController preferredTransitionStyle];
    if (curTrans > A2TransitionStylePush) curTrans = A2TransitionStylePush;   // 防越界（列表只有三档）
    transRow.valueText = transNames[(NSUInteger)curTrans];
    transRow.accessory = A2SettingsRowAccessoryDisclosure;
    transRow.onTap = ^{
        A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"转场动画"
                                                     message:@"普通页面进入时的动画（主页五个入口固定用 iOS 放大展开）"];
        for (NSInteger i = 0; i < (NSInteger)transNames.count; i++) {
            NSInteger v = i;
            [sheet addOptionWithTitle:transNames[i]
                             selected:(v == (NSInteger)curTrans)
                          destructive:NO
                              handler:^{
                [A2NavigationController setPreferredTransitionStyle:(A2TransitionStyle)v];
                weakTransRow.valueText = transNames[v];
            }];
        }
        [sheet presentFrom:host];
    };
    [section addRow:transRow];

    // ---- 动画速度（慢 / 标准 / 快）----
    A2SettingsRow *speedRow = [[A2SettingsRow alloc] init];
    speedRow.symbolName = @"speedometer";
    speedRow.title = @"动画速度";
    NSArray<NSString *> *speedNames = @[@"慢", @"标准", @"快"];
    NSInteger curSpeed = [A2NavigationController preferredTransitionSpeed];
    if (curSpeed < 0 || curSpeed > 2) curSpeed = 1;
    speedRow.valueText = speedNames[(NSUInteger)curSpeed];
    speedRow.accessory = A2SettingsRowAccessoryDisclosure;
    __weak A2SettingsRow *weakSpeedRow = speedRow;
    speedRow.onTap = ^{
        A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"动画速度" message:@"页面进入/返回的快慢"];
        for (NSInteger i = 0; i < 3; i++) {
            NSInteger v = i;
            [sheet addOptionWithTitle:speedNames[i]
                             selected:(v == curSpeed)
                          destructive:NO
                              handler:^{
                [A2NavigationController setPreferredTransitionSpeed:v];
                weakSpeedRow.valueText = speedNames[v];
            }];
        }
        [sheet presentFrom:host];
    };
    [section addRow:speedRow];

    // ---- 主页网格（默认开启）----
    //  落盘 = A2HomeStore.gridEnabled（键 home.ui.gridEnabled，走 A2Settings → config.json）；
    //  消费点 = A2LauncherViewController：它监听 A2SettingsDidChangeNotification，切换后当场重画，
    //  不用杀进程重启。
    A2SettingsRow *gridRow = [[A2SettingsRow alloc] init];
    gridRow.symbolName = @"square.grid.2x2";
    gridRow.title = @"主页网格";
    gridRow.subtitle = @"默认开启：主页内容区使用可排版的卡片网格；关闭即回到原来的经典主页。";
    gridRow.accessory = A2SettingsRowAccessorySwitch;
    gridRow.on = A2HomeStore.shared.gridEnabled;
    gridRow.onToggle = ^(BOOL isOn) {
        A2HomeStore.shared.gridEnabled = isOn;
        [A2Toast show:(isOn ? @"已开启主页网格（回到主页即生效）" : @"已关闭主页网格（回到经典主页）")
               inView:host.view];
    };
    [section addRow:gridRow];

    // ---- 主页卡片统一外观 ----
    //  统一开关默认 YES：圆角/透明度/字体/字号只维护一份，所有卡片跟随。
    //  关闭后，单卡「⋯ → 外观 / 字体」里的值才生效。
    A2SettingsRow *unifiedRow = [[A2SettingsRow alloc] init];
    unifiedRow.symbolName = @"square.on.square.dashed";
    unifiedRow.title = @"统一卡片外观";
    unifiedRow.subtitle = @"开启后所有主页卡片共用一套圆角/透明度/字体/字号";
    unifiedRow.accessory = A2SettingsRowAccessorySwitch;
    unifiedRow.on = A2HomeStore.shared.unifiedCardStyle;
    unifiedRow.onToggle = ^(BOOL isOn) {
        A2HomeStore.shared.unifiedCardStyle = isOn;
        [A2Toast show:(isOn ? @"已统一卡片外观" : @"已改为按卡片单独设置")
               inView:host.view];
    };
    [section addRow:unifiedRow];

    A2SettingsRow *cardStyleRow = [[A2SettingsRow alloc] init];
    cardStyleRow.symbolName = @"paintpalette";
    cardStyleRow.title = @"卡片样式…";
    cardStyleRow.subtitle = @"统一开关关闭时，单卡「外观 / 字体」优先";
    cardStyleRow.accessory = A2SettingsRowAccessoryDisclosure;
    NSString *(^styleSummary)(void) = ^NSString *{
        A2HomeStore *s = A2HomeStore.shared;
        NSString *font = s.unifiedFontDesign.length ? s.unifiedFontDesign : @"系统";
        CGFloat scale = s.unifiedFontScale;
        NSString *size = (scale < 0.95) ? @"小" : (scale > 1.2 ? @"特大" : (scale > 1.05 ? @"大" : @"标准"));
        return [NSString stringWithFormat:@"%.0fpt · %.0f%% · %@ · %@",
                s.unifiedCardCornerRadius, s.unifiedCardOpacity * 100.0, font, size];
    };
    cardStyleRow.valueText = styleSummary();
    __weak A2SettingsRow *weakStyleRow = cardStyleRow;
    cardStyleRow.onTap = ^{
        A2HomeStore *store = A2HomeStore.shared;
        A2OptionSheet *sheet =
            [A2OptionSheet sheetWithTitle:@"卡片统一外观"
                                  message:@"圆角 / 透明度 / 字体 / 字号；对所有卡片生效"];

        for (NSNumber *value in @[@8, @12, @16, @20, @28]) {
            [sheet addOptionWithTitle:[NSString stringWithFormat:@"圆角 %@pt", value]
                             selected:(ABS(store.unifiedCardCornerRadius - value.doubleValue) < 0.5)
                          destructive:NO
                              handler:^{
                store.unifiedCardCornerRadius = value.doubleValue;
                weakStyleRow.valueText = styleSummary();
            }];
        }
        for (NSNumber *value in @[@1.0, @0.9, @0.8, @0.7, @0.6]) {
            [sheet addOptionWithTitle:[NSString stringWithFormat:@"透明度 %d%%",
                                       (int)(value.doubleValue * 100.0 + 0.5)]
                             selected:(ABS(store.unifiedCardOpacity - value.doubleValue) < 0.01)
                          destructive:NO
                              handler:^{
                store.unifiedCardOpacity = value.doubleValue;
                weakStyleRow.valueText = styleSummary();
            }];
        }
        for (NSArray<NSString *> *item in @[@[@"system", @"字体 系统"], @[@"rounded", @"字体 圆体"],
                                            @[@"serif", @"字体 衬线"], @[@"mono", @"字体 等宽"]]) {
            NSString *current = store.unifiedFontDesign.length ? store.unifiedFontDesign : @"system";
            [sheet addOptionWithTitle:item[1]
                             selected:[current isEqualToString:item[0]]
                          destructive:NO
                              handler:^{
                store.unifiedFontDesign = [item[0] isEqualToString:@"system"] ? @"" : item[0];
                weakStyleRow.valueText = styleSummary();
            }];
        }
        for (NSArray *item in @[@[@0.85, @"字号 小"], @[@1.0, @"字号 标准"],
                                @[@1.15, @"字号 大"], @[@1.3, @"字号 特大"]]) {
            NSNumber *scale = item[0];
            [sheet addOptionWithTitle:item[1]
                             selected:(ABS(store.unifiedFontScale - scale.doubleValue) < 0.01)
                          destructive:NO
                              handler:^{
                store.unifiedFontScale = scale.doubleValue;
                weakStyleRow.valueText = styleSummary();
            }];
        }
        [sheet presentFrom:host];
    };
    [section addRow:cardStyleRow];

    // ---- 自定义背景 ----
    A2SettingsRow *bgRow = [[A2SettingsRow alloc] init];
    bgRow.symbolName = @"photo.fill";
    bgRow.title = @"自定义背景";
    bgRow.subtitle = tm.backgroundImage ? @"已设置" : @"当前使用主题渐变";
    bgRow.accessory = A2SettingsRowAccessoryDisclosure;
    bgRow.showsSeparator = NO;
    bgRow.onTap = ^{
        A2BackgroundSettingsViewController *vc = [[A2BackgroundSettingsViewController alloc] init];
        [host.navigationController pushViewController:vc animated:YES];
    };
    [section addRow:bgRow];

    // 主题变化时同步色块
    [NSNotificationCenter.defaultCenter addObserverForName:A2ThemeDidChangeNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *note) {
        A2ThemeManager *m = A2ThemeManager.shared;
        weakRow.valueText = m.theme.displayName;
        weakSwatch.backgroundColor = m.scheme.cPrimary;
        // 应用插件主题会顺手关掉「自动获取种子色」：开关必须跟着变，
        // 否则界面上显示「已开启自动取色」，实际主题是插件给的 —— 界面在撒谎。
        weakAutoRow.on = m.autoSeedEnabled;
    }];

    return section;
}

#pragma mark - 资源来源（CurseForge Key）

+ (A2SettingsSection *)buildSourceSectionWithHost:(UIViewController *)host {
    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:@"资源下载"];
    // Key 已内置，不再让用户申请 —— 文案必须与实际一致
    section.footerText = @"Modrinth 与 CurseForge 均可直接使用，无需额外配置。"
                          "国内网络建议保持镜像加速开启。";

    BOOL hasKey = [A2CurseForgeAPI hasAPIKey];

        // Key 是内置的（参考 ZL2 的构建期注入），
    // 用户无需配置，因此这里不再有「填写 / 验证 / 清除 Key」的入口。

    // ---- 镜像加速 ----
    A2SettingsRow *mirrorRow = [[A2SettingsRow alloc] init];
    mirrorRow.symbolName = @"arrow.triangle.2.circlepath";
    mirrorRow.title = @"使用国内镜像加速";
    mirrorRow.subtitle = @"原版（版本清单 / 依赖库 / 资源）与 CurseForge、Modrinth "
                          "的文件改从国内镜像下载，仅在中国大陆网络下生效。"
                          "镜像为第三方公益服务（BMCLAPI / MCIM，非 Mojang 官方），"
                          "可用性不保证；下载异常时关掉本开关即改走官方源。";
    mirrorRow.accessory = A2SettingsRowAccessorySwitch;
    mirrorRow.on = [A2MirrorResolver shared].enabled;
    mirrorRow.onToggle = ^(BOOL isOn) {
        [A2MirrorResolver shared].enabled = isOn;
    };
    [section addRow:mirrorRow];

    A2SettingsRow *priorityRow = [[A2SettingsRow alloc] init];
    priorityRow.symbolName = @"arrow.up.arrow.down";
    priorityRow.title = @"镜像优先级";
    priorityRow.valueText = ([A2MirrorResolver shared].priority == A2MirrorPriorityMirrorFirst)
        ? @"镜像优先" : @"官方优先";
    priorityRow.accessory = A2SettingsRowAccessoryDisclosure;
    __weak A2SettingsRow *weakPriorityRow = priorityRow;
    priorityRow.onTap = ^{
        A2OptionSheet *sheet =
            [A2OptionSheet sheetWithTitle:@"镜像优先级"
                                  message:@"下载引擎会依次尝试候选地址，失败自动切换"];
        A2MirrorPriority cur = [A2MirrorResolver shared].priority;
        [sheet addOptionWithTitle:@"官方优先"
                         selected:(cur == A2MirrorPriorityOfficialFirst)
                      destructive:NO
                          handler:^{
            [A2MirrorResolver shared].priority = A2MirrorPriorityOfficialFirst;
            weakPriorityRow.valueText = @"官方优先";
        }];
        [sheet addOptionWithTitle:@"镜像优先"
                         selected:(cur == A2MirrorPriorityMirrorFirst)
                      destructive:NO
                          handler:^{
            [A2MirrorResolver shared].priority = A2MirrorPriorityMirrorFirst;
            weakPriorityRow.valueText = @"镜像优先";
        }];
        [sheet presentFrom:host];
    };
    [section addRow:priorityRow];

    // ---- 新旧下载引擎切换 ----
    A2SettingsRow *engineRow = [[A2SettingsRow alloc] init];
    engineRow.symbolName = @"bolt.horizontal.circle";
    engineRow.title = @"PCL 式批量下载引擎";
    engineRow.subtitle = @"开启后，一次安装 / 整合包的多个文件会合并成一个总进度、"
                          "总大小和总速度显示，按总字节推进；关闭则使用旧的逐文件引擎。";
    engineRow.accessory = A2SettingsRowAccessorySwitch;
    engineRow.on = [A2DownloadEngineV2 isEnabled];
    engineRow.onToggle = ^(BOOL isOn) {
        [A2DownloadEngineV2 setEnabled:isOn];
        [A2Log log:@"[A2-DL] 下载引擎切换 -> %@", isOn ? @"v2 batch" : @"legacy"];
    };
    [section addRow:engineRow];

    A2DownloadConcurrencyMigrateDefaults();

    A2SettingsRow *concurrencyRow = [[A2SettingsRow alloc] init];
    concurrencyRow.symbolName = @"arrow.triangle.branch";
    concurrencyRow.title = @"下载并发数";
    NSInteger concurrency = [NSUserDefaults.standardUserDefaults integerForKey:@"A2DownloadConcurrency"];
    if (concurrency <= 0) concurrency = 32;
    concurrency = MAX(1, MIN(64, concurrency));
    concurrencyRow.valueText = [NSString stringWithFormat:@"%ld 连接", (long)concurrency];
    concurrencyRow.subtitle = @"总连接数；默认 32，其中 256KB 以上的文件最多 8 条，其余留给几十 KB 的资源小文件。"
                                "超过 32 不会更快，镜像站还可能 429。";
    concurrencyRow.accessory = A2SettingsRowAccessoryDisclosure;
    __weak A2SettingsRow *weakConcurrencyRow = concurrencyRow;
    concurrencyRow.onTap = ^{
        A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"下载并发数"
                                                     message:@"不是越大越快；服务端限流时降低并发反而更稳。"];
        for (NSNumber *n in @[@8, @16, @24, @32, @48, @64]) {
            [sheet addOptionWithTitle:[NSString stringWithFormat:@"%@ 连接", n]
                             selected:(concurrency == n.integerValue)
                          destructive:NO
                              handler:^{
                [NSUserDefaults.standardUserDefaults setInteger:n.integerValue forKey:@"A2DownloadConcurrency"];
                [A2DownloadEngine reloadConcurrency];
                weakConcurrencyRow.valueText = [NSString stringWithFormat:@"%@ 连接", n];
                [A2Log log:@"[A2-DL] 下载并发切换 -> %@", n];
            }];
        }
        [sheet presentFrom:host];
    };
    [section addRow:concurrencyRow];

    A2SettingsRow *poolRow = [[A2SettingsRow alloc] init];
    poolRow.symbolName = @"point.3.connected.trianglepath.dotted";
    poolRow.title = @"连接池";
    NSInteger pool = [NSUserDefaults.standardUserDefaults integerForKey:@"A2DownloadSessionCount"];
    if (pool <= 0) pool = 6;
    pool = MAX(1, MIN(6, pool));
    poolRow.valueText = [NSString stringWithFormat:@"%ld 条", (long)pool];
    poolRow.subtitle = @"同一 host 的独立连接数；官方资源 CDN 单条约 0.4MB/s，6 条约 3MB/s。改动下次启动生效。";
    poolRow.accessory = A2SettingsRowAccessoryDisclosure;
    __weak A2SettingsRow *weakPoolRow = poolRow;
    poolRow.onTap = ^{
        A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"连接池"
                                                     message:@"不是越多越好：6 条左右最稳，太多会触发 CDN 单 IP 限速。"];
        for (NSNumber *n in @[@1, @2, @3, @4, @6]) {
            [sheet addOptionWithTitle:[NSString stringWithFormat:@"%@ 条", n]
                             selected:(pool == n.integerValue)
                          destructive:NO
                              handler:^{
                [NSUserDefaults.standardUserDefaults setInteger:n.integerValue
                                                        forKey:@"A2DownloadSessionCount"];
                weakPoolRow.valueText = [NSString stringWithFormat:@"%@ 条", n];
                [A2Log log:@"[A2-DL] 连接池切换 -> %@ 条（下次启动生效）", n];
            }];
        }
        [sheet presentFrom:host];
    };
    [section addRow:poolRow];

    A2SettingsRow *segmentRow = [[A2SettingsRow alloc] init];
    segmentRow.symbolName = @"square.split.2x1";
    segmentRow.title = @"单文件分段下载";
    NSInteger segments = [NSUserDefaults.standardUserDefaults integerForKey:@"A2DownloadSegments"];
    if (segments <= 0) segments = 4;
    segmentRow.valueText = [NSString stringWithFormat:@"%ld 段", (long)segments];
    segmentRow.subtitle = @"仅对 ≥8MB 的大文件生效：拆成多个 Range 段并行下载，完成后合并校验；"
                          @"设为 1 段即关闭。";
    segmentRow.accessory = A2SettingsRowAccessoryDisclosure;
    __weak A2SettingsRow *weakSegmentRow = segmentRow;
    segmentRow.onTap = ^{
        A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"单文件分段数"
                                                     message:@"分段越多不一定越快，取决于服务端和网络。"];
        for (NSNumber *n in @[@1, @2, @4, @8, @16, @32]) {
            [sheet addOptionWithTitle:[NSString stringWithFormat:@"%@ 段", n]
                             selected:(segments == n.integerValue)
                          destructive:NO
                              handler:^{
                [NSUserDefaults.standardUserDefaults setInteger:n.integerValue forKey:@"A2DownloadSegments"];
                weakSegmentRow.valueText = [NSString stringWithFormat:@"%@ 段", n];
            }];
        }
        [sheet presentFrom:host];
    };
    [section addRow:segmentRow];

    return section;
}

#pragma mark - 控件（移动模式 + 布局编辑器）

+ (A2SettingsSection *)buildControlsSectionWithHost:(UIViewController *)host {
    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:@"控件"];

    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSInteger mode = [d integerForKey:@"A2MoveMode"];

    A2SettingsRow *modeRow = [[A2SettingsRow alloc] init];
    modeRow.symbolName = @"gamecontroller";
    modeRow.title = @"移动方式";
    modeRow.subtitle = @"分键（十字）或圆形摇杆";
    modeRow.valueText = (mode == 1) ? @"摇杆" : @"分键";
    modeRow.accessory = A2SettingsRowAccessoryDisclosure;
    modeRow.onTap = ^{
        NSInteger next = ([d integerForKey:@"A2MoveMode"] == 1) ? 0 : 1;
        [d setInteger:next forKey:@"A2MoveMode"];
        [A2Log log:@"[A2-CONTROLS] 移动方式 → %@", (next == 1 ? @"摇杆" : @"分键")];
        [A2Toast show:(next == 1 ? @"已切换为摇杆" : @"已切换为分键") inView:host.view];
    };
    [section addRow:modeRow];

    A2SettingsRow *editRow = [[A2SettingsRow alloc] init];
    editRow.symbolName = @"slider.horizontal.3";
    editRow.title = @"编辑控件布局";
    editRow.subtitle = @"拖动位置、双指缩放、导入导出、多套方案";
    editRow.accessory = A2SettingsRowAccessoryDisclosure;
    editRow.onTap = ^{
        A2ControlsEditorViewController *vc = [A2ControlsEditorViewController editor];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
        nav.modalPresentationStyle = UIModalPresentationFullScreen;
        [host presentViewController:nav animated:YES completion:nil];
    };
    [section addRow:editRow];

    section.footerText = @"编辑在设置里完成；游戏内不再有编辑按钮，避免误触进入编辑态。";
    return section;
}


@end
