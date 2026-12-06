//
//  A2HomePluginCardsViewController.m
//  Air2
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  实现说明见 .h 顶部。三条纪律：
//   ① 列表来源只有一处：`home.card` 的 slot 条目（注册表）→ 快照 → `A2HomeStore` 的可添加判定；
//   ② 加 / 移都调 Core 的入口，本页不写盘、不拼 JSON；
//   ③ 每次改动之后就整页重建（不做局部 diff）—— 三列表格状态少，重建比维护增量可靠。
//

#import "A2HomePluginCardsViewController.h"

#import "A2HomeCardSource.h"          // 插件卡片内容快照 / 目录 / 三态解析
#import "A2HomeStore.h"               // 可添加列表 + 加 / 移（唯一写入口）
#import "A2PluginContributionHost.h"  // 共享注册表（已装且已启用）
#import "A2PluginInstaller.h"         // 已装 manifest（来源插件名）
#import "A2PluginRegistry.h"
#import "A2HomeLayout.h"          // A2HomeCard / A2HomeProfile / A2HomeDocument
#import "A2PluginContribution.h"  // A2PluginContributionRegistry / A2PluginSlotContribution
#import "A2PluginManifest.h"      // A2PluginManifest

#import "A2Icon.h"
#import "A2SettingsRow.h"
#import "A2SettingsSection.h"
#import "A2Toast.h"
#import "A2Log.h"

/// 插件「贡献一张可添加的卡片」用的 slot（`PLUGIN-COMPAT.md` 2.2，2026-11-21 新增）。
static NSString *const A2HomePluginCardSlotName = @"home.card";

@interface A2HomePluginCardsViewController ()
/// 本次渲染用的已装插件快照（装配一次，行渲染与判定共用同一份）。
@property (nonatomic, strong, nullable) A2HomePluginCardCatalog *catalog;
@end

@implementation A2HomePluginCardsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.pageTitle = @"可添加的插件卡片";
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 从插件页装 / 停用插件回来必须重画：贡献列表变了，这一页是它的读者。
    [self reloadSections];
}

#pragma mark - 装配

/// 已装插件快照：注册表里 `home.card` 的条目 → 内容条目 → 目录。
/// 只收注册表在册的插件（启用中的）—— 停用的插件不该出现在「可添加」里。
- (A2HomePluginCardCatalog *)buildCatalog {
    A2PluginContributionRegistry *registry = [A2PluginContributionHost contributionRegistry];
    NSArray<A2PluginSlotContribution *> *entries = [registry slotEntriesForSlot:A2HomePluginCardSlotName];

    NSMutableArray<A2HomePluginCardContent *> *contents = [NSMutableArray array];
    for (A2PluginSlotContribution *entry in entries) {
        // 没有 id 就定位不到这张卡（也没法判重）—— 装的时候已被拒，这里再兜一道。
        if (entry.identifier.length == 0) continue;
        NSString *title = entry.labelText.length > 0 ? entry.labelText : entry.identifier;
        [contents addObject:[A2HomePluginCardContent contentWithPluginId:entry.pluginId
                                                          pluginVersion:entry.pluginVersion
                                                         contributionId:entry.identifier
                                                                   slot:entry.slot
                                                                  title:title
                                                               subtitle:nil
                                                             symbolName:[A2Icon symbolForSemanticIconID:entry.icon]]];
    }
    return [A2HomePluginCardCatalog catalogWithInstalledPluginIds:registry.attachedPluginIds
                                                disabledPluginIds:@[]
                                                         contents:contents];
}

/// 来源插件的显示名。读不到就说 id —— 不编一个好听的名字。
- (NSString *)displayNameForPluginId:(NSString *)pluginId {
    A2PluginManifest *manifest =
        [A2PluginContributionHost.installer installedManifestForPluginId:pluginId error:NULL];
    return manifest.name.length > 0 ? manifest.name : pluginId;
}

#pragma mark - 渲染

- (void)reloadSections {
    for (UIView *view in self.contentStack.arrangedSubviews) {
        [self.contentStack removeArrangedSubview:view];
        [view removeFromSuperview];
    }

    self.catalog = [self buildCatalog];
    NSArray<A2HomePluginCardContent *> *available =
        [A2HomeStore.shared availablePluginCardsWithCatalog:self.catalog];

    [self addSection:[self availableSectionWithContents:available]];
    [self addSection:[self onHomeSection]];

    [A2Log criterion:@"[A2-HOME] 可添加插件卡片 目录=%lu 条 / 未上主页=%lu 条",
     (unsigned long)self.catalog.contents.count, (unsigned long)available.count];
}

- (A2SettingsSection *)availableSectionWithContents:(NSArray<A2HomePluginCardContent *> *)available {
    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:@"可添加"];

    if (available.count == 0) {
        A2SettingsRow *empty = [[A2SettingsRow alloc] init];
        empty.symbolName = @"checkmark.circle";
        empty.title = @"没有可添加的卡片";
        empty.subtitle = self.catalog.contents.count > 0
            ? @"插件贡献的卡片都已经在主页上了。"
            : @"已装的插件还没有贡献卡片（插件需要在 ui.slots 里声明 home.card）。";
        empty.accessory = A2SettingsRowAccessoryNone;
        empty.showsSeparator = NO;
        empty.enabled = NO;
        [section addRow:empty];
        section.footerText = @"插件只能贡献卡片，不会自动加到主页上。";
        return section;
    }

    section.footerText = @"插件只能贡献卡片，不会自动加到主页上。点一行就加进当前方案，"
                          "之后可以在主页里拖动或移除。";

    __weak typeof(self) weakSelf = self;
    for (A2HomePluginCardContent *content in available) {
        // ★第一个真实调用方★：标题 / 图标 / 可用性都来自卡片来源层，
        // 这一页不自己从注册表字段拼文案（两处拼法早晚不一致）。
        A2HomeCardSource *source =
            [A2HomeCardSourceResolver sourceForCard:nil
                                           pluginId:content.pluginId
                                     contributionId:content.contributionId
                                            catalog:self.catalog];
        A2SettingsRow *row = [[A2SettingsRow alloc] init];
        row.symbolName = source.symbolName;
        row.title = source.title;
        row.subtitle = [NSString stringWithFormat:@"来自插件「%@」",
                        [self displayNameForPluginId:content.pluginId]];
        row.valueText = @"添加";
        row.accessory = A2SettingsRowAccessoryNone;
        row.onTap = ^{
            __strong typeof(weakSelf) self = weakSelf;
            [self addPluginCard:content];
        };
        [section addRow:row];
    }
    return section;
}

- (A2SettingsSection *)onHomeSection {
    A2HomeDocument *document = [A2HomeStore.shared loadDocument];
    A2HomeProfile *profile = document.activeProfile;

    NSMutableArray<A2HomeCard *> *cards = [NSMutableArray array];
    for (A2HomeCard *card in profile.cards) {
        if (card.pluginId.length > 0 && card.contributionId.length > 0) [cards addObject:card];
    }

    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:
                                  [NSString stringWithFormat:@"已在主页上（%lu）",
                                   (unsigned long)cards.count]];
    if (cards.count == 0) {
        section.footerText = @"主页上还没有插件卡片。";
        return section;
    }

    if (A2HomeStore.shared.isReadOnly) {
        section.footerText = @"当前布局由更新版本的 Air2 创建，只读：这里只能查看。";
    }

    __weak typeof(self) weakSelf = self;
    for (A2HomeCard *card in cards) {
        A2SettingsRow *row = [[A2SettingsRow alloc] init];
        row.symbolName = @"rectangle.stack.badge.minus";
        row.title = card.options.customTitle.length > 0 ? card.options.customTitle
                                                         : card.pluginId;
        row.subtitle = [NSString stringWithFormat:@"%@ · 来自插件「%@」",
                        card.contributionId, [self displayNameForPluginId:card.pluginId]];
        row.valueText = @"移除";
        row.destructive = YES;
        row.accessory = A2SettingsRowAccessoryNone;
        row.enabled = !A2HomeStore.shared.isReadOnly;
        row.onTap = ^{
            __strong typeof(weakSelf) self = weakSelf;
            [self confirmRemoveCard:card];
        };
        [section addRow:row];
    }
    return section;
}

#pragma mark - 动作

- (void)addPluginCard:(A2HomePluginCardContent *)content {
    NSError *error = nil;
    if ([A2HomeStore.shared addPluginCard:content error:&error]) {
        [A2Toast show:[NSString stringWithFormat:@"已添加「%@」到主页",
                       content.title.length > 0 ? content.title : content.pluginId]
               inView:self.view];
        [self reloadSections];
        return;
    }
    [A2Toast show:(error.localizedDescription ?: @"添加失败") inView:self.view];
}

- (void)confirmRemoveCard:(A2HomeCard *)card {
    if (card == nil) return;
    NSString *title = card.options.customTitle.length > 0 ? card.options.customTitle : card.pluginId;
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"从主页移除"
                                            message:[NSString stringWithFormat:
                                                     @"「%@」会从当前方案里删掉；插件本身不受影响，"
                                                     @"之后还能在这里重新添加。", title]
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"移除"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        (void)action;
        __strong typeof(weakSelf) self = weakSelf;
        NSError *error = nil;
        if ([A2HomeStore.shared removePluginCard:card.cardID error:&error]) {
            [A2Toast show:[NSString stringWithFormat:@"已移除「%@」", title] inView:self.view];
            [self reloadSections];
            return;
        }
        [A2Toast show:(error.localizedDescription ?: @"移除失败") inView:self.view];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
