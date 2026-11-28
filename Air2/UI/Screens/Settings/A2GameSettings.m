//
//  A2GameSettings.m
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
//  设置 → 游戏：
//    ① 游戏文件夹（多游戏根：识别 / 新建 / 切换）
//    ② 版本隔离 · 全局默认（5 个档位 + 13 类逐项开关）
//
//  两件事都只改「路径解析」，不搬任何已存在的文件（搬文件是另一次带确认的操作）。
//  改完立刻调 applyIsolation：否则共享软链接还指着旧目录，要等下次扫描才对齐。
//

#import "A2SettingsSections.h"
#import "A2SettingsSection.h"
#import "A2SettingsRow.h"
#import "A2Settings.h"
#import "A2VersionIsolation.h"      // A2GamePath（游戏根目录唯一出口）
#import "A2IsolationMatrix.h"      // 13 类 × 5 档位
#import "A2GameDirCatalog.h"       // 多游戏文件夹的识别 / 新建 / 切换
#import "A2VersionManager.h"
#import "A2Toast.h"
#import "A2OptionSheet.h"
#import "A2InputDialog.h"
#import "A2Log.h"

@implementation A2GameSettings

#pragma mark - ① 游戏文件夹

+ (A2SettingsSection *)buildWithHost:(UIViewController *)host {
    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:@"游戏文件夹"];
    section.footerText = @"每个文件夹是一套独立的游戏数据（版本 / 模组 / 存档 / 光影）。"
                          "在 Documents/minecraft 下新建的子目录带 .a2gamedir 标记；"
                          "切换后版本列表、实例、存档、光影包全部跟着走。";

    A2SettingsRow *currentRow = [[A2SettingsRow alloc] init];
    currentRow.symbolName = @"folder.fill";
    currentRow.title = @"当前游戏文件夹";
    currentRow.accessory = A2SettingsRowAccessoryDisclosure;

    __weak A2SettingsRow *weakCurrentRow = currentRow;
    __weak UIView *hostView = host.view;
    void (^refresh)(void) = ^{
        weakCurrentRow.valueText = [A2GamePath gameHomeDisplayName];
        weakCurrentRow.subtitle = [NSString stringWithFormat:@"%@ · %lu 个版本",
                                   [A2GamePath defaultGameHome],
                                   (unsigned long)A2VersionManager.shared.versions.count];
    };
    refresh();
    [section addRow:currentRow];

    // 切换：列出识别出的所有游戏文件夹（主目录 + 带标记 / versions 的子目录）
    currentRow.onTap = ^{
        NSArray<A2GameDirInfo *> *dirs = [A2GameDirCatalog installedGameDirectories];
        if (dirs.count == 0) {
            [A2Toast show:@"还没识别到游戏文件夹" inView:hostView];
            return;
        }
        A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"切换游戏文件夹"
                                                     message:@"勾选的是当前正在用的那个"];
        for (A2GameDirInfo *info in dirs) {
            NSString *title = info.isPrimary
                ? [NSString stringWithFormat:@"%@（主目录）", info.name]
                : info.name;
            [sheet addOptionWithTitle:title
                             selected:info.isActive
                          destructive:NO
                              handler:^{
                NSError *error = nil;
                if (![A2GameDirCatalog switchToGameDirectory:info.path error:&error]) {
                    [A2Toast show:(error.localizedDescription ?: @"切换失败") inView:hostView];
                    return;
                }
                refresh();
                [A2Toast show:[NSString stringWithFormat:@"已切换到「%@」", info.name]
                       inView:hostView];
            }];
        }
        [sheet presentFrom:host];
    };

    // 新建：Documents/minecraft/<名字> + versions/ + .a2gamedir
    A2SettingsRow *createRow = [[A2SettingsRow alloc] init];
    createRow.symbolName = @"folder.badge.plus";
    createRow.title = @"新建游戏文件夹";
    createRow.subtitle = @"在 Documents/minecraft 下建一个独立游戏根";
    createRow.accessory = A2SettingsRowAccessoryDisclosure;
    createRow.onTap = ^{
        A2InputDialog *dialog = [A2InputDialog dialogWithTitle:@"新建游戏文件夹"
                                                       message:@"名字随意（存档 / 整合包各建一个也行）"
                                                         label:@"文件夹名"
                                                   initialText:nil];
        dialog.autocapitalizationType = UITextAutocapitalizationTypeNone;
        dialog.onCommit = ^(NSString *text, void (^done)(BOOL, NSString *)) {
            NSError *error = nil;
            NSString *path = [A2GameDirCatalog createGameDirectoryNamed:text error:&error];
            if (path.length == 0) {
                done(NO, error.localizedDescription ?: @"创建失败");
                return;
            }
            done(YES, nil);
            // 建完不自动切换：用户可能只是想先建好放整合包（切换是另一个明确动作）。
            [A2Toast show:[NSString stringWithFormat:@"已创建「%@」", path.lastPathComponent]
                   inView:hostView];
        };
        [dialog presentFrom:host];
    };
    [section addRow:createRow];

    return section;
}

#pragma mark - ② 版本隔离 · 全局默认

+ (A2SettingsSection *)buildIsolationSectionWithHost:(UIViewController *)host {
    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:@"版本隔离 · 全局默认"];
    section.footerText = @"开隔离 ⇒ 该类别落在 versions/<版本id>/ 下；不开 ⇒ 落在游戏文件夹顶层共用。"
                          "这里只是「默认」：单个版本可以在它自己的设置页里覆盖。"
                          "改动只影响路径解析，不搬已有文件。";

    A2SettingsRow *presetRow = [[A2SettingsRow alloc] init];
    presetRow.symbolName = @"square.split.2x1.fill";
    presetRow.title = @"隔离档位";
    presetRow.accessory = A2SettingsRowAccessoryDisclosure;

    NSMutableArray<A2SettingsRow *> *categoryRows = [NSMutableArray array];
    __weak A2SettingsRow *weakPresetRow = presetRow;
    // ★不要捕获 categoryRows 本身★：它只被本方法的局部变量持有，方法返回后就成了
    //   野指针（weak 变 nil ⇒ 点开关不再刷新任何行）。改成从 section.rows 现查：
    //   第 0 行是档位行，之后依次是 13 类，索引 = 类别编号 + 1。
    __weak A2SettingsSection *weakSection = section;
    __weak UIView *hostView = host.view;

    void (^refreshAll)(void) = ^{
        A2IsolationMatrix *matrix = A2IsolationMatrix.shared;
        weakPresetRow.valueText = A2IsolationPresetDisplayName(matrix.globalPreset);
        weakPresetRow.subtitle = [matrix.globalPlan summaryText];
        NSArray<A2SettingsRow *> *rows = weakSection.rows;
        for (NSUInteger i = 1; i < rows.count; i++) {
            A2IsolationCategory category = (A2IsolationCategory)(i - 1);
            rows[i].on = [matrix globalIsolatesCategory:category];
        }
    };
    refreshAll();

    presetRow.onTap = ^{
        A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"隔离档位"
                                                     message:@"选一个预设，或到下面逐项勾选（自定义）"];
        for (NSInteger p = A2IsolationPresetShared; p <= A2IsolationPresetCustom; p++) {
            A2IsolationPreset preset = (A2IsolationPreset)p;
            NSString *title = [NSString stringWithFormat:@"档位 %ld · %@",
                               (long)p, A2IsolationPresetDisplayName(preset)];
            [sheet addOptionWithTitle:title
                             selected:(A2IsolationMatrix.shared.globalPreset == preset)
                          destructive:NO
                              handler:^{
                A2IsolationMatrix.shared.globalPreset = preset;
                // 档位变了必须立刻重算目录与共享软链接，否则要等下次扫描。
                [A2VersionManager.shared applyIsolation];
                refreshAll();
                [A2Toast show:[NSString stringWithFormat:@"已套用「%@」",
                               A2IsolationPresetDisplayName(preset)]
                       inView:hostView];
            }];
        }
        [sheet presentFrom:host];
    };
    [section addRow:presetRow];

    // 13 类逐项开关（改任一项 ⇒ 全局档位自动切「自定义」，否则改了不生效）
    for (NSNumber *n in A2IsolationAllCategories()) {
        A2IsolationCategory category = (A2IsolationCategory)n.integerValue;
        A2SettingsRow *row = [[A2SettingsRow alloc] init];
        row.symbolName = @"square.split.1x2";   // iOS 13 就有，避免新系统符号在旧机取不到
        row.title = A2IsolationCategoryDisplayName(category);
        row.subtitle = A2IsolationCategoryPathHint(category);
        row.accessory = A2SettingsRowAccessorySwitch;
        row.onToggle = ^(BOOL isOn) {
            [A2IsolationMatrix.shared setGlobalIsolates:isOn forCategory:category];
            [A2VersionManager.shared applyIsolation];
            refreshAll();
            [A2Log log:@"[A2-ISO] 设置页：全局 %@ 隔离 → %@",
                    A2IsolationCategoryDisplayName(category), isOn ? @"开" : @"关"];
        };
        [categoryRows addObject:row];
        [section addRow:row];
    }

    // ★必须在这里再刷一次★：上面的 refreshAll() 跑的时候 categoryRows 还是空的，
    //   不补这一下开关会全是「关」——用户看到的是关、生效的却是开（死行）。
    refreshAll();

    return section;
}

@end
