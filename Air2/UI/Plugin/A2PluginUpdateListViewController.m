//
//  A2PluginUpdateListViewController.m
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

#import "A2PluginUpdateListViewController.h"

#import "A2Dialog.h"
#import "A2Log.h"
#import "A2PluginInstaller.h"
#import "A2PluginLaunchChainConfirm.h"
#import "A2PluginManifest.h"
#import "A2PluginRegistry.h"
#import "A2SettingsRow.h"
#import "A2SettingsSection.h"
#import "A2Toast.h"

@interface A2PluginUpdateListViewController ()
@property (nonatomic, copy) NSArray<A2PluginUpdateItem *> *items;
@property (nonatomic, strong) A2PluginRegistry *registry;
@property (nonatomic, strong) A2PluginInstaller *installer;
@property (nonatomic, strong) A2PluginUpdateService *service;

- (void)reload;
- (void)confirmInstallItem:(A2PluginUpdateItem *)item displayName:(NSString *)displayName;
- (void)installItem:(A2PluginUpdateItem *)item;
@end

@implementation A2PluginUpdateListViewController

- (instancetype)initWithItems:(NSArray<A2PluginUpdateItem *> *)items
                     registry:(A2PluginRegistry *)registry
                    installer:(A2PluginInstaller *)installer
                      service:(A2PluginUpdateService *)service {
    self = [super init];
    if (self) {
        _items = [items copy] ?: @[];
        _registry = registry;
        _installer = installer;
        _service = service;
    }
    return self;
}

- (instancetype)init {
    return nil;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.pageTitle = @"插件更新";
    [self reload];
}

#pragma mark - 列表

- (void)reload {
    for (UIView *view in [self.contentStack.arrangedSubviews copy]) {
        [self.contentStack removeArrangedSubview:view];
        [view removeFromSuperview];
    }

    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:@"可用更新"];
    section.footerText = @"更新包只从你配置的 HTTPS 源下载，校验大小与 SHA-256 后交给现有安装器；"
                         "安装失败不会改动已装版本。更新后请回插件详情复查权限。";

    for (A2PluginUpdateItem *item in self.items) {
        A2PluginRegistryEntry *entry = [self.registry entryForPluginId:item.pluginId];
        A2PluginManifest *manifest = [self.installer installedManifestForPluginId:item.pluginId
                                                                           error:NULL];
        NSString *name = manifest.name.length ? manifest.name : item.pluginId;

        A2SettingsRow *row = [[A2SettingsRow alloc] init];
        row.symbolName = @"arrow.down.circle";
        row.title = name;
        row.subtitle = item.notes.length ? item.notes
            : [NSString stringWithFormat:@"%@ → %@", entry.version ?: @"?", item.version];
        row.accessory = A2SettingsRowAccessoryDisclosure;
        __weak typeof(self) weakSelf = self;
        row.onTap = ^{
            __strong typeof(weakSelf) self = weakSelf;
            [self confirmInstallItem:item displayName:name];
        };
        [section addRow:row];
    }
    [self addSection:section];
}

#pragma mark - 安装

- (void)confirmInstallItem:(A2PluginUpdateItem *)item displayName:(NSString *)displayName {
    NSString *message = [NSString stringWithFormat:
                         @"把「%@」更新到 %@？\n\n更新包会重新走完整 manifest / 完整性校验。"
                         @"如果新版本申请了新的高危权限，授权仍需要你逐项确认；这里不会自动授予。",
                         displayName.length ? displayName : item.pluginId, item.version];
    __weak typeof(self) weakSelf = self;
    [A2Dialog showInView:self.view
                   title:@"安装这个更新？"
                 message:message
                 actions:@[
        [A2DialogAction actionWithTitle:@"取消" style:A2DialogActionStyleText handler:nil],
        [A2DialogAction actionWithTitle:@"更新" style:A2DialogActionStyleFilled handler:^{
            __strong typeof(weakSelf) self = weakSelf;
            [self installItem:item];
        }],
    ]];
}

- (void)installItem:(A2PluginUpdateItem *)item {
    A2PluginUpdateService *service = self.service;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *installError = nil;
        A2PluginInstallResult *result =
            [service installUpdate:item
                  launchChainGate:^BOOL(A2PluginManifest *manifest,
                                        NSArray<NSString *> *permissions) {
                // 闸门可能从后台线程调用；同步版自己派发到主线程弹窗并等用户点完。
                return [A2PluginLaunchChainConfirm confirmSynchronouslyForManifest:manifest
                                                                       permissions:permissions
                                                                              from:weakSelf];
            }
                            error:&installError];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            if (result == nil) {
                NSString *code = installError.userInfo[A2PluginErrorCodeKey];
                if ([code isEqualToString:A2PluginErrorCodeString(A2PluginErrorUserCancelled)]) {
                    [A2Toast show:@"已取消更新（新版本会修改启动链）" inView:self.view];
                } else {
                    NSString *reason = installError.localizedDescription ?: @"更新失败";
                    [A2Toast show:[NSString stringWithFormat:@"%@（%@）", reason,
                                   code.length ? code : @"E_UPDATE"]
                            inView:self.view];
                }
                return;
            }
            [A2Log criterion:@"[A2-PLUGIN-UPDATE] 更新完成：%@ → %@",
             item.pluginId, item.version];
            [A2Toast show:@"已更新，请回插件详情复查权限" inView:self.view];
            [self.navigationController popViewControllerAnimated:YES];
        });
    });
}

@end
