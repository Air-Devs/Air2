//
//  A2RuntimeSettings.m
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
//  设置 · 游戏 —— ★运行环境分组：渲染器 + Java 运行时两张列表★。
//
//  为什么现在才有：A2SettingsSections.h 的「宁缺毋滥」教训 —— 这两个设置项此前
//  只有壳（渲染层没实现、JRE 只有一档），点下去不会发生任何事。本分组是**接线之后的入口**：
//    · 渲染器 → `Natives/Renderer/a2_renderer.*`（启动链显式加载所选 dylib）
//    · Java 运行时 → 启动计划的 `javaHome`（Player 的启动会话 → Bridge 的启动执行器）
//
//  ★持久化★：Air2 自己的 `NSUserDefaults`，键是 `A2LaunchContract.h` 里的两个跨层契约常量
//  （`A2SelectedRendererPrefKey` / `A2SelectedJavaRuntimePrefKey`）—— ★不是老线 `$POJAV_HOME`
//  下的 plist★。值 = dylib 文件名 / `java_runtimes` 下的目录名；键缺失 = 未选择 ⇒ 用主推项。
//  ★写入点只有本文件★（读取点在 Player 层的启动会话里，见 docs/ARCHITECTURE.md [RENDER-SEL]）。
//
//  ★「未内置」的项照列不误★（老线是直接隐藏）：用户口径是「缺的也入表、标出来」，
//  选中未内置项 ⇒ 启动时**如实阻断并给出确切缺什么**，不静默回退到别的渲染器/JRE。
//
//  ★分层★：本文件只依赖 Core（候选表）+ Player（四语文案）—— ★不 import Bridge / Natives★
//  （Bridge 才会碰 Natives；UI 碰它就是越层，见 docs/ARCHITECTURE.md §依赖方向）。
//

#import "A2SettingsSections.h"
#import "A2SettingsSection.h"
#import "A2SettingsRow.h"
#import "A2Renderer.h"            // 候选值对象的类型（A2RendererCatalog 的属性/返回值用）
#import "A2RendererCatalog.h"
#import "A2RenderScaleCatalog.h"  // 渲染分辨率倍率候选表（[FRAME-PERF]）
#import "A2JavaRuntimeCatalog.h"
#import "A2RuntimeStrings.h"
#import "A2LaunchContract.h"      // 两个偏好键（跨层契约常量）
#import "A2Log.h"
#import "A2Toast.h"
#import "A2OptionSheet.h"
#import "A2RendererPluginViewController.h"   // 「导入渲染器…」的去处（导入 / 卸载管理页）
#import "A2VersionIsolation.h"    // A2GamePath：光影包搜索链（与隔离矩阵联动）
#import "A2VersionManager.h"      // 当前版本 → 生效隔离计划
#import "A2ShaderOptionsViewController.h"   // 光影包原生 option 面板
#import "A2ShaderpackPrefs.h"                // 光影包路径/开关契约键
#import "A2ShaderPackOptionsWriter.h"        // A2ShaderPackOptionsWriter
#import "A2LaunchSession.h"                  // A2LaunchSession

#import <math.h>   // fabs（倍率比较）

// 四语文案取词（本文件的唯一入口；缺 key 时 A2RuntimeStrings 会回吐 key，便于一眼看出漏配）。
static NSString *A2RS(NSString *key) {
    return [A2RuntimeStrings stringForKey:key];
}

/// 包内目录（frameworksPath / javaRuntimesPath 各只算一次）。
static NSString *A2BundleFrameworksPath(void) {
    return [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks"];
}

static NSString *A2BundleJavaRuntimesPath(void) {
    return [NSBundle.mainBundle.bundlePath
            stringByAppendingPathComponent:[A2JavaRuntimeCatalog javaRuntimesDirectoryName]];
}

/// 当前选择的渲染器标识（未选择 / 选了个不在表里的旧值时 ⇒ 主推）。
static A2Renderer *A2CurrentRenderer(void) {
    NSString *sel = [NSUserDefaults.standardUserDefaults stringForKey:A2SelectedRendererPrefKey];
    A2Renderer *cand = [A2RendererCatalog candidateForIdentifier:sel ?: @""];
    return cand ?: A2RendererCatalog.defaultCandidate;
}

/// 当前选择的 Java 运行时目录名（未选择 / 旧值时 ⇒ 主推档）。
static NSString *A2CurrentJavaRuntimeDirectory(void) {
    NSString *sel = [NSUserDefaults.standardUserDefaults stringForKey:A2SelectedJavaRuntimePrefKey];
    if (sel.length > 0 && [[A2JavaRuntimeCatalog allDirectoryNames] containsObject:sel]) return sel;
    return [A2JavaRuntimeCatalog defaultDirectoryName];
}

/// 当前选择的渲染分辨率倍率（未设置 / 非受支持值 ⇒ 默认档；归一化唯一实现在 Core 的候选表）。
static double A2CurrentRenderScale(void) {
    NSString *sel = [NSUserDefaults.standardUserDefaults stringForKey:A2SelectedRenderScalePrefKey];
    return [A2RenderScaleCatalog normalizedScaleForStoredString:sel];
}

/// 倍率行的显示值：百分比 +（原生档额外标「原生」）。
static NSString *A2RenderScaleDisplayText(double scale) {
    NSString *percent = [A2RenderScaleCatalog displayPercentForScale:scale];
    if (![A2RenderScaleCatalog isSupportedScale:scale]) return percent;   // 不该发生（已归一化）
    if (scale >= [A2RenderScaleCatalog defaultScale] - 0.001) {
        return [NSString stringWithFormat:@"%@ · %@", percent, A2RS(@"runtime.scale.native")];
    }
    return percent;
}

@implementation A2RuntimeSettings

+ (A2SettingsSection *)buildWithHost:(UIViewController *)host {
    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:A2RS(@"runtime.section.title")];
    section.footerText = A2RS(@"runtime.section.footer");

    [section addRow:[self rendererRowWithHost:host]];
    [section addRow:[self shaderpackRowWithHost:host]];
    [section addRow:[self shaderpackPickerRowWithHost:host]];
    [section addRow:[self shaderpackOptionsRowWithHost:host]];
    [section addRow:[self rendererImportRowWithHost:host]];
    [section addRow:[self javaRuntimeRowWithHost:host]];
    [section addRow:[self renderScaleRowWithHost:host]];
    return section;
}

#pragma mark - MobileGlues 配置面板

/// 读一个整数偏好；缺省返回 fallback。键与 A2LaunchSession/main.m 共用。
static NSInteger A2MGInt(NSString *key, NSInteger fallback) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    return [d objectForKey:key] ? [d integerForKey:key] : fallback;
}

static NSString *A2MGGLVersionLabel(NSInteger v) {
    if (v == 32) return @"3.2（GLES 档）";
    if (v == 33) return @"3.3（桌面 GL）";
    if (v == 43) return @"4.3（桌面 GL）";
    if (v == 45) return @"4.5（桌面 GL）";
    return @"4.0（桌面 GL，默认）";
}

+ (A2SettingsSection *)buildMobileGluesSectionWithHost:(UIViewController *)host {
    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:@"MobileGlues（实验）"];
    section.footerText = @"这些键写入 Documents/MG/config.json，和安卓端同名；改完下次启动生效。"
                         @"1.16.5 黑屏时先试 GL 3.2 + DSA 关 + 后端跟随默认。";
    [section addRow:[self mgBackendRowWithHost:host]];
    [section addRow:[self mgDSARowWithHost:host]];
    [section addRow:[self mgGLVersionRowWithHost:host]];
    [section addRow:[self mgCacheRowWithHost:host]];
    [section addRow:[self mgIgnoreErrorRowWithHost:host]];
    return section;
}

+ (A2SettingsRow *)mgDSARowWithHost:(UIViewController *)host {
    (void)host;
    A2SettingsRow *row = [[A2SettingsRow alloc] init];
    row.symbolName = @"lock.shield";
    row.title = @"Direct State Access（实验）";
    row.subtitle = @"开 = 宣称 ARB_DSA；1.16.5 黑屏时优先关";
    row.accessory = A2SettingsRowAccessorySwitch;
    row.on = [NSUserDefaults.standardUserDefaults boolForKey:@"A2MGDSA"];
    __weak A2SettingsRow *weakRow = row;
    row.onToggle = ^(BOOL isOn) {
        [NSUserDefaults.standardUserDefaults setBool:isOn forKey:@"A2MGDSA"];
        [NSUserDefaults.standardUserDefaults synchronize];
        A2SettingsRow *r = weakRow;
        r.subtitle = isOn ? @"开：宣称 ARB_direct_state_access（可能黑屏）"
                          : @"关：走传统 bind 路径（默认）";
    };
    return row;
}

+ (A2SettingsRow *)mgGLVersionRowWithHost:(UIViewController *)host {
    A2SettingsRow *row = [[A2SettingsRow alloc] init];
    row.symbolName = @"number";
    row.title = @"MG 报告 GL 版本";
    row.accessory = A2SettingsRowAccessoryDisclosure;
    void (^refresh)(void) = ^{
        row.valueText = A2MGGLVersionLabel(A2MGInt(@"A2MGGLVersion", 40));
        row.subtitle = @"写入 customGLVersion；1.16.5 可试 3.2";
    };
    refresh();

    __weak UIViewController *weakHost = host;
    __weak A2SettingsRow *weakRow = row;
    row.onTap = ^{
        UIViewController *hostVC = weakHost;
        if (hostVC == nil) return;
        A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"MG 报告 GL 版本"
                                                     message:@"改的是 MobileGlues 对游戏宣称的 GL 版本，下次启动生效。"];
        NSArray<NSNumber *> *values = @[@40, @33, @32, @43, @45];
        NSInteger cur = A2MGInt(@"A2MGGLVersion", 40);
        for (NSNumber *n in values) {
            NSInteger v = n.integerValue;
            [sheet addOptionWithTitle:A2MGGLVersionLabel(v)
                             selected:(v == cur)
                          destructive:NO
                              handler:^{
                [NSUserDefaults.standardUserDefaults setInteger:v forKey:@"A2MGGLVersion"];
                [NSUserDefaults.standardUserDefaults synchronize];
                A2SettingsRow *r = weakRow;
                r.valueText = A2MGGLVersionLabel(v);
                [A2Toast show:[NSString stringWithFormat:@"MG GL 版本：%@（下次启动生效）",
                                A2MGGLVersionLabel(v)] inView:hostVC.view];
            }];
        }
        [sheet presentFrom:hostVC];
    };
    return row;
}

+ (A2SettingsRow *)mgCacheRowWithHost:(UIViewController *)host {
    A2SettingsRow *row = [[A2SettingsRow alloc] init];
    row.symbolName = @"memorychip";
    row.title = @"GLSL 转换缓存";
    row.accessory = A2SettingsRowAccessoryDisclosure;
    void (^refresh)(void) = ^{
        row.valueText = [NSString stringWithFormat:@"%ld MB", (long)A2MGInt(@"A2MGCacheMB", 128)];
        row.subtitle = @"maxGlslCacheSize；默认 128 MB";
    };
    refresh();

    __weak UIViewController *weakHost = host;
    __weak A2SettingsRow *weakRow = row;
    row.onTap = ^{
        UIViewController *hostVC = weakHost;
        if (hostVC == nil) return;
        A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"GLSL 转换缓存"
                                                     message:@"MobileGlues 的磁盘 GLSL 缓存上限；下次启动生效。"];
        NSArray<NSNumber *> *values = @[@30, @64, @128, @256];
        NSInteger cur = A2MGInt(@"A2MGCacheMB", 128);
        for (NSNumber *n in values) {
            NSInteger v = n.integerValue;
            [sheet addOptionWithTitle:[NSString stringWithFormat:@"%ld MB", (long)v]
                             selected:(v == cur)
                          destructive:NO
                              handler:^{
                [NSUserDefaults.standardUserDefaults setInteger:v forKey:@"A2MGCacheMB"];
                [NSUserDefaults.standardUserDefaults synchronize];
                A2SettingsRow *r = weakRow;
                r.valueText = [NSString stringWithFormat:@"%ld MB", (long)v];
                [A2Toast show:@"GLSL 缓存已更新（下次启动生效）" inView:hostVC.view];
            }];
        }
        [sheet presentFrom:hostVC];
    };
    return row;
}

+ (A2SettingsRow *)mgIgnoreErrorRowWithHost:(UIViewController *)host {
    A2SettingsRow *row = [[A2SettingsRow alloc] init];
    row.symbolName = @"exclamationmark.triangle";
    row.title = @"GL 错误忽略";
    row.accessory = A2SettingsRowAccessoryDisclosure;
    void (^refresh)(void) = ^{
        NSInteger v = A2MGInt(@"A2MGIgnoreError", 1);
        row.valueText = v >= 2 ? @"完全" : (v == 1 ? @"部分" : @"关闭");
        row.subtitle = @"ignoreError；默认部分";
    };
    refresh();

    __weak UIViewController *weakHost = host;
    __weak A2SettingsRow *weakRow = row;
    row.onTap = ^{
        UIViewController *hostVC = weakHost;
        if (hostVC == nil) return;
        A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"GL 错误忽略"
                                                     message:@"ignoreError；只影响 MG 对 GL 错误的处理，下次启动生效。"];
        NSArray<NSNumber *> *values = @[@0, @1, @2];
        NSArray<NSString *> *names = @[@"关闭", @"部分（默认）", @"完全"];
        NSInteger cur = A2MGInt(@"A2MGIgnoreError", 1);
        for (NSUInteger i = 0; i < values.count; i++) {
            NSInteger v = values[i].integerValue;
            [sheet addOptionWithTitle:names[i]
                             selected:(v == cur)
                          destructive:NO
                              handler:^{
                [NSUserDefaults.standardUserDefaults setInteger:v forKey:@"A2MGIgnoreError"];
                [NSUserDefaults.standardUserDefaults synchronize];
                A2SettingsRow *r = weakRow;
                r.valueText = v >= 2 ? @"完全" : (v == 1 ? @"部分" : @"关闭");
                [A2Toast show:@"GL 错误忽略已更新（下次启动生效）" inView:hostVC.view];
            }];
        }
        [sheet presentFrom:hostVC];
    };
    return row;
}

#pragma mark - MG 后端（Vulkan / DirectGLES）

/// MG 后端开关：开 = Vulkan（MG→MoltenVK 直出，Flux 在 iOS 上出画面走的就是这条）；
/// 关 = DirectGLES（MG 把 GL 转给宿主 GLES/ANGLE）。键：A2MGBackend（缺省 = Vulkan）。
+ (A2SettingsRow *)mgBackendRowWithHost:(UIViewController *)host {
    A2SettingsRow *row = [[A2SettingsRow alloc] init];
    row.title = @"MG 后端：Vulkan";
    row.subtitle = @"开 = Vulkan（MoltenVK 直出）；关 = DirectGLES（转给 ANGLE）";
    row.accessory = A2SettingsRowAccessorySwitch;
    NSString *cur = [NSUserDefaults.standardUserDefaults stringForKey:@"A2MGBackend"];
    if (cur.length == 0) cur = @"Vulkan";
    row.on = [cur.lowercaseString isEqualToString:@"vulkan"];
    __weak A2SettingsRow *weakRow = row;
    __weak UIViewController *weakHost = host;   // ★不捕获 host 强引用★：row 通常由 host 持有
    row.onToggle = ^(BOOL isOn) {
        [NSUserDefaults.standardUserDefaults setObject:(isOn ? @"Vulkan" : @"DirectGLES")
                                                forKey:@"A2MGBackend"];
        [NSUserDefaults.standardUserDefaults synchronize];
        A2SettingsRow *r = weakRow;
        r.subtitle = isOn ? @"当前：Vulkan（下次启动生效）" : @"当前：DirectGLES（下次启动生效）";
        UIViewController *hostVC = weakHost;
        [A2Toast show:(isOn ? @"MG 后端：Vulkan（下次启动生效）" : @"MG 后端：DirectGLES（下次启动生效）")
                inView:hostVC.view];
    };
    return row;
}

#pragma mark - 光影包（总开关）

/// 光影包开关的副标题（开/关各自说清影响；两处共用，避免文案漂移）。
static NSString *A2ShaderpackSubtitle(BOOL isOn) {
    return isOn ? @"开：允许游戏加载 shaderpacks 里的光影包，画面更好但更吃 GPU（下次启动生效）"
                : @"关：不使用光影包，帧率与显存占用更稳（下次启动生效）";
}

/// 光影包总开关：键 `A2ShaderpackEnabled`（BOOL，★缺省 = 关★）。
///
/// ★为什么是一个开关而不是一排滑条★：光影的曝光 / 饱和度 / 对比度 / 锐化等参数由**光影包
/// 自己**的包内配置定义，启动器侧再叠一排滑条既覆盖不了包内配置、又会让用户以为「拖了就会
/// 变」。所以这里只留「用不用光影包」这一个闸门，参数交还给包。
///
/// ★默认关★：关 = 不启用 shaderpacks 里的光影包（原版/轻量管线，帧率与显存更稳）；
/// 开 = 允许加载光影包（画面更好，但吃 GPU，低端机可能掉帧）。
///
/// ★读点★ 启动侧的闸门属渲染链，本次任务边界是「只动设置页 UI」，故**不在本文件落地**；
/// 接线位置 = 启动会话里渲染器判据之后、组装实例参数之前（与 [A2-POSTFX] 那段相邻）。
/// 在那之前本行只做「记录用户口径 + 如实回显」：副标题写明「下次启动生效」，
/// 不标成已生效，也不假装已经影响画面。
/// 选择光影包：列出 Documents/shaderpacks/ 下的 zip，选中写 A2ShaderpackPath
/// （启动时会变成 -Dmetallum.iris.pack=<路径>，这是渲染层唯一认的装包入口）。
+ (A2SettingsRow *)shaderpackPickerRowWithHost:(UIViewController *)host {
    A2SettingsRow *row = [[A2SettingsRow alloc] init];
    row.symbolName = @"folder.badge.gearshape";
    row.title = @"选择光影包";
    row.accessory = A2SettingsRowAccessoryDisclosure;
    NSString *cur = [NSUserDefaults.standardUserDefaults stringForKey:A2ShaderpackPathPrefKey];
    row.valueText = cur.length > 0 ? cur.lastPathComponent : @"自动（第一个 zip）";

    __weak UIViewController *weakHost = host;
    row.onTap = ^{
        UIViewController *top = weakHost;
        if (top == nil) return;

        // ★列出「当前生效的那一层」★（SPEC §4）：版本隔离 → 游戏文件夹 → 全局 → 旧口径，
        //   取第一个有 zip 的目录；这一层没有 zip 才往下走，并在提示里写明是哪一层。
        A2Version *current = A2VersionManager.shared.currentVersion;
        A2GamePath *gamePath = [A2GamePath pathWithGameHome:A2VersionManager.shared.gameHome];
        NSArray<NSString *> *dirs = current
            ? [gamePath shaderpackSearchDirectoriesForVersion:current.name
                                                        plan:current.isolationPlan]
            : @[[gamePath shaderpacksHome]];
        NSString *dir = dirs.firstObject ?: [gamePath shaderpacksHome];
        NSMutableArray<NSString *> *zips = [NSMutableArray array];
        for (NSString *candidate in dirs) {
            NSArray<NSString *> *all =
                [[NSFileManager defaultManager] contentsOfDirectoryAtPath:candidate error:NULL];
            NSMutableArray<NSString *> *found = [NSMutableArray array];
            for (NSString *f in [all sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
                if ([f.pathExtension.lowercaseString isEqualToString:@"zip"]) [found addObject:f];
            }
            if (found.count) { dir = candidate; zips = found; break; }
        }

        // 用仓内的 MD3 选项弹窗（二级界面禁用系统 ActionSheet：材质不跟主题，
        // 且 scripts/check_no_glass.py 会拦）。选中项由 A2OptionSheet 打勾。
        A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"选择光影包"
                                                     message:(zips.count
                                                              ? dir
                                                              : @"四层目录里都没有 zip（版本隔离 / 游戏文件夹 / Documents/minecraft / Documents）")];
        NSString *selected = [NSUserDefaults.standardUserDefaults stringForKey:A2ShaderpackPathPrefKey];
        for (NSString *f in zips) {
            NSString *full = [dir stringByAppendingPathComponent:f];
            [sheet addOptionWithTitle:f
                             selected:[selected isEqualToString:full]
                          destructive:NO
                              handler:^{
                [NSUserDefaults.standardUserDefaults setObject:full forKey:A2ShaderpackPathPrefKey];
                [NSUserDefaults.standardUserDefaults synchronize];
                [A2Log log:@"[A2-SHADERPACK] 选中 %@", f];
                [A2Toast show:[NSString stringWithFormat:@"光影包：%@（下次启动生效）", f]
                       inView:top.view];
            }];
        }
        [sheet addOptionWithTitle:@"清除选择（自动取第一个）" selected:NO destructive:YES handler:^{
            [NSUserDefaults.standardUserDefaults removeObjectForKey:A2ShaderpackPathPrefKey];
            [NSUserDefaults.standardUserDefaults synchronize];
            [A2Log log:@"[A2-SHADERPACK] 已清除选择"];
        }];
        [sheet presentFrom:top];
    };
    return row;
}

+ (A2SettingsRow *)shaderpackRowWithHost:(UIViewController *)host {
    A2SettingsRow *row = [[A2SettingsRow alloc] init];
    row.symbolName = @"sun.max.fill";
    row.title = @"光影包";
    row.accessory = A2SettingsRowAccessorySwitch;
    row.on = [NSUserDefaults.standardUserDefaults boolForKey:A2ShaderpackEnabledPrefKey];   // 缺省 NO
    row.subtitle = A2ShaderpackSubtitle(row.isOn);

    __weak A2SettingsRow *weakRow = row;
    __weak UIViewController *weakHost = host;
    row.onToggle = ^(BOOL isOn) {
        // ★写入点唯一★（读点见上面的注释；键名与其它 A2 偏好一致，落在 NSUserDefaults）
        [NSUserDefaults.standardUserDefaults setBool:isOn forKey:A2ShaderpackEnabledPrefKey];
        [NSUserDefaults.standardUserDefaults synchronize];
        weakRow.subtitle = A2ShaderpackSubtitle(isOn);
        [A2Log log:@"settings: 光影包 → %@（键 A2ShaderpackEnabled；下次启动生效）",
              isOn ? @"启用" : @"关闭"];
        [A2Toast show:[NSString stringWithFormat:@"已%@光影包（下次启动生效）",
                        isOn ? @"启用" : @"关闭"]
               inView:weakHost.view];   // host 就是设置页本身，view 必在屏上；不用 keyWindow（iOS 13 起弃用）
    };
    return row;
}

#pragma mark - 光影包设置（原生 option 面板）

/// 打开启动器原生的 BSL / Complementary / SEUS option 面板。
/// 保存时由 A2ShaderPackOptionsWriter 生成同目录 `-a2opts.zip`，并写回
/// A2ShaderpackPath；当前启动链已经把它传成 `-Dmetallum.iris.pack=...`，
/// 所以副本下次启动生效。原 zip 不变。
+ (A2SettingsRow *)shaderpackOptionsRowWithHost:(UIViewController *)host {
    A2SettingsRow *row = [[A2SettingsRow alloc] init];
    row.symbolName = @"slider.horizontal.3";
    row.title = @"光影包设置";
    row.accessory = A2SettingsRowAccessoryDisclosure;

    NSString *current = [NSUserDefaults.standardUserDefaults stringForKey:A2ShaderpackPathPrefKey];
    row.valueText = current.length > 0 ? current.lastPathComponent : @"未选择";
    row.subtitle = current.length > 0
        ? @"修改包内选项，保存为 -a2opts.zip；下次启动使用"
        : @"先选择光影包，再改包内选项";

    __weak UIViewController *weakHost = host;
    __weak A2SettingsRow *weakRow = row;
    row.onTap = ^{
        UIViewController *hostVC = weakHost;
        if (hostVC == nil) return;
        NSString *path = [NSUserDefaults.standardUserDefaults stringForKey:A2ShaderpackPathPrefKey];
        if (path.length == 0) {
            [A2Toast show:@"请先在上一行选择光影包" inView:hostVC.view];
            return;
        }

        A2ShaderOptionsViewController *vc =
            [[A2ShaderOptionsViewController alloc] initWithPackPath:path];
        vc.onPackSaved = ^(NSString *savedPath) {
            weakRow.valueText = savedPath.lastPathComponent;
            weakRow.subtitle = @"已保存副本；下次启动使用";
        };
        if (hostVC.navigationController) {
            [hostVC.navigationController pushViewController:vc animated:YES];
        } else {
            [hostVC presentViewController:vc animated:YES completion:nil];
        }
        [A2Log log:@"[A2-SHADER-OPT] 打开光影包设置：%@", path.lastPathComponent];
    };
    return row;
}

#pragma mark - 渲染器

+ (A2SettingsRow *)rendererRowWithHost:(UIViewController *)host {
    A2SettingsRow *row = [[A2SettingsRow alloc] init];
    row.symbolName = @"cube.transparent.fill";
    row.title = A2RS(@"runtime.row.renderer");
    row.accessory = A2SettingsRowAccessoryDisclosure;

    __weak A2SettingsRow *weakRow = row;
    void (^refresh)(void) = ^{
        A2Renderer *cur = A2CurrentRenderer();
        BOOL bundled = [A2RendererCatalog isBundled:cur frameworksPath:A2BundleFrameworksPath()];
        A2RendererTier tier = [A2RendererCatalog tierForIdentifier:cur.identifier];
        weakRow.valueText = cur.displayName;   // 技术名（语言中立），中文全名在选择器里给
        weakRow.subtitle = [NSString stringWithFormat:@"%@ · %@ · %@",
                            A2RS([A2RendererCatalog tierLocalizationKeyForTier:tier]),
                            A2RS(bundled ? @"runtime.bundled" : @"runtime.notBundled"),
                            cur.identifier];
    };
    refresh();

    __weak UIViewController *weakHost = host;
    row.onTap = ^{
        UIViewController *hostVC = weakHost;
        if (hostVC == nil) return;

        A2OptionSheet *sheet =
            [A2OptionSheet sheetWithTitle:A2RS(@"runtime.pick.renderer.title")
                                  message:A2RS(@"runtime.pick.renderer.message")];

        A2Renderer *cur = A2CurrentRenderer();
        NSString *frameworks = A2BundleFrameworksPath();
        for (A2Renderer *cand in [A2RendererCatalog allCandidates]) {
            BOOL bundled = [A2RendererCatalog isBundled:cand frameworksPath:frameworks];
            A2RendererTier tier = [A2RendererCatalog tierForIdentifier:cand.identifier];
            NSString *nameKey = [A2RendererCatalog nameLocalizationKeyForIdentifier:cand.identifier];
            NSString *name = A2RS(nameKey);
            if ([name isEqualToString:nameKey]) name = cand.displayName;   // 缺 key ⇒ 技术名兜底
            NSString *title = [NSString stringWithFormat:@"%@ · %@ · %@",
                               name, A2RS([A2RendererCatalog tierLocalizationKeyForTier:tier]),
                               A2RS(bundled ? @"runtime.bundled" : @"runtime.notBundled")];
            __weak A2SettingsRow *wRow = weakRow;
            // 当前项的标记由行上的 MD3 选中勾承担（不再往标题里塞「✓ 」前缀）
            [sheet addOptionWithTitle:title
                             selected:[cand.identifier isEqualToString:cur.identifier]
                          destructive:NO
                              handler:^{
                [NSUserDefaults.standardUserDefaults setObject:cand.identifier
                                                        forKey:A2SelectedRendererPrefKey];
                // 设置侧只记「用户改成了什么」；启动侧的判据行 chosen= 由 Player 的启动会话打
                // （那里才知道这一档到底有没有被真正采用）。两处不重复记同一件事。
                [A2Log log:@"settings: 渲染器 → %@（%@）", cand.identifier,
                 bundled ? @"包内已有" : @"★包内未内置：启动会如实阻断★"];
                A2SettingsRow *r = wRow;
                r.valueText = cand.displayName;
                r.subtitle = [NSString stringWithFormat:@"%@ · %@ · %@",
                              A2RS([A2RendererCatalog tierLocalizationKeyForTier:tier]),
                              A2RS(bundled ? @"runtime.bundled" : @"runtime.notBundled"),
                              cand.identifier];
                [A2Toast show:[NSString stringWithFormat:A2RS(@"runtime.toast.selected"), cand.displayName]
                       inView:hostVC.view];
            }];
        }
        [sheet presentFrom:hostVC];
    };
    return row;
}

#pragma mark - 渲染器插件（导入 / 卸载）

/// 「导入渲染器…」入口 —— 打开 `A2RendererPluginViewController`。
///
/// ★为什么不把导入项塞进上面的渲染器候选表★：启动链只从 `<App>/Frameworks/`
/// 加载（`Natives/Renderer/a2_renderer.h`），而导入的库装在 Documents 下，
/// 在签名环境里根本加载不了 —— 列进选择器就是「选了必定失败」的假选项。
/// 所以这里是**管理入口**，不是第二个「选哪个渲染器」的入口。
+ (A2SettingsRow *)rendererImportRowWithHost:(UIViewController *)host {
    A2SettingsRow *importRow = [[A2SettingsRow alloc] init];
    importRow.symbolName = @"square.and.arrow.down";
    importRow.title = @"导入渲染器…";
    importRow.subtitle = @"导入 .air2plugin（zip）并管理已装的渲染器插件";
    importRow.accessory = A2SettingsRowAccessoryDisclosure;

    __weak UIViewController *weakHost = host;
    importRow.onTap = ^{
        UIViewController *hostVC = weakHost;
        if (hostVC == nil) return;
        A2RendererPluginViewController *vc = [[A2RendererPluginViewController alloc] init];
        [hostVC.navigationController pushViewController:vc animated:YES];
        [A2Log log:@"settings: 打开渲染器插件管理页（导入 / 卸载）"];
    };
    return importRow;
}

#pragma mark - Java 运行时

+ (A2SettingsRow *)javaRuntimeRowWithHost:(UIViewController *)host {
    A2SettingsRow *row = [[A2SettingsRow alloc] init];
    row.symbolName = @"cup.and.saucer.fill";
    row.title = A2RS(@"runtime.row.jre");
    row.accessory = A2SettingsRowAccessoryDisclosure;

    __weak A2SettingsRow *weakRow = row;
    void (^refresh)(void) = ^{
        NSString *dir = A2CurrentJavaRuntimeDirectory();
        NSInteger major = [A2JavaRuntimeCatalog majorVersionForDirectoryName:dir];
        NSString *javaHome = [A2BundleJavaRuntimesPath() stringByAppendingPathComponent:dir];
        BOOL usable = [A2JavaRuntimeCatalog isUsableJavaHome:javaHome];
        weakRow.valueText = [NSString stringWithFormat:@"Java %ld", (long)major];
        weakRow.subtitle = [NSString stringWithFormat:@"%@ · %@ · %@",
                            A2RS([A2JavaRuntimeCatalog mcRangeLocalizationKeyForMajorVersion:major]),
                            A2RS(usable ? @"runtime.bundled" : @"runtime.notBundled"),
                            dir];
    };
    refresh();

    __weak UIViewController *weakHost = host;
    row.onTap = ^{
        UIViewController *hostVC = weakHost;
        if (hostVC == nil) return;

        A2OptionSheet *sheet =
            [A2OptionSheet sheetWithTitle:A2RS(@"runtime.pick.jre.title")
                                  message:A2RS(@"runtime.pick.jre.message")];

        NSString *cur = A2CurrentJavaRuntimeDirectory();
        NSString *runtimesDir = A2BundleJavaRuntimesPath();
        for (NSString *dir in [A2JavaRuntimeCatalog allDirectoryNames]) {
            NSInteger major = [A2JavaRuntimeCatalog majorVersionForDirectoryName:dir];
            NSString *javaHome = [runtimesDir stringByAppendingPathComponent:dir];
            BOOL usable = [A2JavaRuntimeCatalog isUsableJavaHome:javaHome];
            NSString *nameKey = [A2JavaRuntimeCatalog nameLocalizationKeyForDirectoryName:dir];
            NSString *name = A2RS(nameKey);
            if ([name isEqualToString:nameKey]) name = dir;                 // 缺 key ⇒ 目录名兜底
            NSString *title = [NSString stringWithFormat:@"%@ · %@ · %@",
                               name, A2RS([A2JavaRuntimeCatalog mcRangeLocalizationKeyForMajorVersion:major]),
                               A2RS(usable ? @"runtime.bundled" : @"runtime.notBundled")];
            __weak A2SettingsRow *wRow = weakRow;
            [sheet addOptionWithTitle:title
                             selected:[dir isEqualToString:cur]
                          destructive:NO
                              handler:^{
                [NSUserDefaults.standardUserDefaults setObject:dir
                                                        forKey:A2SelectedJavaRuntimePrefKey];
                [A2Log log:@"settings: Java 运行时 → %@（%@）", dir,
                 usable ? @"包内已有" : @"★包内未内置/不完整：启动会如实阻断★"];
                A2SettingsRow *r = wRow;
                r.valueText = [NSString stringWithFormat:@"Java %ld", (long)major];
                r.subtitle = [NSString stringWithFormat:@"%@ · %@ · %@",
                              A2RS([A2JavaRuntimeCatalog mcRangeLocalizationKeyForMajorVersion:major]),
                              A2RS(usable ? @"runtime.bundled" : @"runtime.notBundled"),
                              dir];
                [A2Toast show:[NSString stringWithFormat:A2RS(@"runtime.toast.selected"),
                               [NSString stringWithFormat:@"Java %ld", (long)major]]
                       inView:hostVC.view];
            }];
        }
        [sheet presentFrom:hostVC];
    };
    return row;
}

#pragma mark - 渲染分辨率（[FRAME-PERF]）

+ (A2SettingsRow *)renderScaleRowWithHost:(UIViewController *)host {
    // ★局部名用 scaleRow（而非 row）★：本行文案 key 形如 `runtime.row.scale.*`，
    // 若局部名叫 row，scripts/lint_objc.py 的「block 循环引用」启发式会把字面量里的
    // `row.` 误判成对 row 自身的强引用（假阳性）。换个名字即可，语义不变。
    A2SettingsRow *scaleRow = [[A2SettingsRow alloc] init];
    scaleRow.symbolName = @"rectangle.compress.vertical";
    scaleRow.title = A2RS(@"runtime.row.scale");
    scaleRow.accessory = A2SettingsRowAccessoryDisclosure;

    __weak A2SettingsRow *weakRow = scaleRow;
    void (^refresh)(void) = ^{
        double cur = A2CurrentRenderScale();
        weakRow.valueText = A2RenderScaleDisplayText(cur);
        weakRow.subtitle = A2RS(@"runtime.row.scale.detail");
    };
    refresh();

    __weak UIViewController *weakHost = host;
    scaleRow.onTap = ^{
        UIViewController *hostVC = weakHost;
        if (hostVC == nil) return;

        A2OptionSheet *sheet =
            [A2OptionSheet sheetWithTitle:A2RS(@"runtime.pick.scale.title")
                                  message:A2RS(@"runtime.pick.scale.message")];

        double cur = A2CurrentRenderScale();
        for (NSNumber *cand in [A2RenderScaleCatalog allScales]) {
            double scale = cand.doubleValue;
            __weak A2SettingsRow *wRow = weakRow;
            [sheet addOptionWithTitle:A2RenderScaleDisplayText(scale)
                             selected:(fabs(scale - cur) < 0.001)
                          destructive:NO
                              handler:^{
                // ★写入点唯一★（读取点 = Player 的启动会话；键见 A2LaunchContract.h）。
                NSString *stored = [NSString stringWithFormat:@"%.2f", scale];
                [NSUserDefaults.standardUserDefaults setObject:stored
                                                        forKey:A2SelectedRenderScalePrefKey];
                [A2Log log:@"settings: 渲染分辨率 → %@（%@；下一帧起按缩放后的 drawable 尺寸清屏/呈现）",
                      stored, [A2RenderScaleCatalog displayPercentForScale:scale]];
                A2SettingsRow *r = wRow;
                r.valueText = A2RenderScaleDisplayText(scale);
                r.subtitle = A2RS(@"runtime.row.scale.detail");
                [A2Toast show:[NSString stringWithFormat:A2RS(@"runtime.toast.selected"),
                               [A2RenderScaleCatalog displayPercentForScale:scale]]
                       inView:hostVC.view];
            }];
        }
        [sheet presentFrom:hostVC];
    };
    return scaleRow;
}

@end
