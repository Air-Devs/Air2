//
//  A2VersionSettingsViewController.m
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
//  单版本设置 —— ★隔离矩阵的实例覆盖★。
//
//  全局默认在「设置 → 游戏」里配（5 档位 + 13 类逐项开关）；本页可以：
//    · 给这个版本单独换档位（或「跟随全局」）
//    · 逐项覆盖 13 类里的任意一项（开关优先于档位）
//    · 加/删额外隔离目录（模组自建目录）
//  统一走 A2Version.isolationPlan 解析，路径仍然是各处同一份真相。
//  改动和其他启动配置一起走「保存 / 放弃修改」，不会立刻写盘。
//
//  版本的启动配置仍存在 {版本目录}/.air_version/config.json。
//
//  ★关闭交互★（本页是「单个版本」的唯一入口，从主页齿轮与版本列表齿轮两处进）：
//    · 本页能改的六项（Java 运行时 / 渲染器 / SFPEW 兼容层 / JVM 参数 / 游戏参数 / 跳过完整性检查）
//      先改在内存里的 isolation 对象上，页面自己判断「和打开时比有没有变」；
//      一改动右上角的「保存」就亮起、标题卡下出现「有未保存的修改」提示。
//    · 点返回（左上箭头）关页时，若有未保存修改 → 弹仓内 A2OptionSheet：
//      「保存并关闭」/「放弃修改」，点遮罩或「取消」= 继续编辑。
//      ★不用系统 UIAlertController 的 ActionSheet★（半透明系统材质、不跟主题，
//      且 scripts/check_no_glass.py 会拦）。
//    · 任何别的离开路径（侧滑返回、被上层页面盖住、页面销毁）都会在
//      viewWillDisappear 里静默落盘 —— 只有用户明确点「放弃修改」才会丢改动。
//

#import "A2VersionSettingsViewController.h"
#import "A2VersionIsolation.h"
#import "A2SettingsSection.h"
#import "A2SettingsRow.h"
#import "A2GlassCard.h"
#import "A2Toast.h"
#import "A2ThemeManager.h"
#import "A2Metrics.h"
#import "A2Typography.h"
#import "A2VersionManager.h"
#import "A2InputDialog.h"
#import "A2ResourceKind.h"
#import "A2ResourceItem.h"
#import "A2ResourceStore.h"
#import "A2ResourceProvider.h"
#import "A2ModResourceProvider.h"
#import "A2ResourcePackResourceProvider.h"
#import "A2WorldResourceProvider.h"
#import "A2ScreenshotResourceProvider.h"
#import "A2ImagePreviewViewController.h"
#import "A2ResourceListViewController.h"
#import "A2OptionSheet.h"          // 实例级「Java 运行时 / 渲染器」单选（MD3 弹窗）
#import "A2JavaRuntimeCatalog.h"    // JRE 档位清单
#import "A2RendererCatalog.h"       // 渲染器清单
#import "A2Renderer.h"             // 渲染器取值的唯一来源（A2Renderer 类型）
#import "A2RuntimeStrings.h"        // 渲染器显示名（缺 key 回退技术名）
#import "A2Log.h"                  // 关闭/落盘事件落日志（[A2-VERCFG]）
#import "A2PluginContributionHost.h"   // ★插件 P2 插入点 ④★ version.detail.header
#import "A2PluginJSRuntimeHost.h"      // P4：实际保存版本配置前跑 onBeforeEdit
#import "A2IsolationMatrix.h"          // A2IsolationPlan
#import "A2PluginContribution.h"       // A2PluginSlotContribution
#import "A2LaunchSession.h"            // A2LaunchSession

@interface A2VersionSettingsViewController ()
/// 版本名（在 init 里赋值，后续只读）
@property (nonatomic, copy) NSString *versionName;
@property (nonatomic, strong) A2Version *version;
@property (nonatomic, strong) A2SettingsRow *modeRow;
@property (nonatomic, strong) A2SettingsRow *pathRow;
@property (nonatomic, strong) A2SettingsSection *folderSection;
@property (nonatomic, strong) NSMutableArray<A2SettingsRow *> *folderRows;

/// ★隔离矩阵（实例覆盖）★：13 类开关行 / 额外目录行 / 两张卡的 footer
@property (nonatomic, strong) A2SettingsSection *isolationSection;
@property (nonatomic, strong) A2SettingsSection *matrixSection;
@property (nonatomic, strong) NSMutableArray<A2SettingsRow *> *categoryRows;
@property (nonatomic, strong) A2SettingsRow *extraRow;

/// 打开页面时的配置快照（只含本页能改的项）。
/// 「有没有未保存的修改」= 当前值与该快照逐项比较，不额外维护一个易走样的布尔标记。
@property (nonatomic, copy) NSDictionary<NSString *, id> *savedConfigSnapshot;
/// 刻意丢弃改动（点「放弃修改」/ 删除版本）：抑制 viewWillDisappear 的静默落盘。
@property (nonatomic, assign) BOOL discardsChangesOnExit;
/// 顶栏「保存」按钮（脏了才亮）与标题卡里的「未保存」提示。
@property (nonatomic, strong) UIButton *saveButton;
@property (nonatomic, strong) UILabel *dirtyLabel;

/// 「启动配置」五行 + 两个开关：放弃修改后要把它们按 isolation 的值刷回去。
/// 只存引用，不缓存值 —— 值永远从 isolation 读，避免两处状态打架。
@property (nonatomic, strong) A2SettingsRow *javaRuntimeRow;
@property (nonatomic, strong) A2SettingsRow *rendererRow;
/// ★[A2-SFPEW] 兼容层开关行★（默认关；按实例保存）
@property (nonatomic, strong) A2SettingsRow *sfpewCompatRow;
@property (nonatomic, strong) A2SettingsRow *jvmRow;
@property (nonatomic, strong) A2SettingsRow *gameArgsRow;
@property (nonatomic, strong) A2SettingsRow *integrityRow;

/// 落盘（P4：真正执行编辑前先问 onBeforeEdit）。
- (BOOL)commitConfigWithReason:(NSString *)reason;
- (BOOL)commitConfigWithReason:(NSString *)reason skipGuard:(BOOL)skipGuard;

/// ★插件插入点 ④★ 标题卡里的插件徽标（`version.detail.header`）。没有条目时返回空数组。
- (NSArray<UIView *> *)pluginHeaderBadges;
@end


#pragma mark - 资源类型映射（装配层职责：把「可隔离目录」翻成「资源类型 + Provider」）

/// 目录枚举 → 资源类型。两者当前一一对应，但显式写明，不依赖枚举顺序。
static A2ResourceKind A2KindForVersionFolder(A2VersionFolder folder) {
    switch (folder) {
        case A2VersionFolderMods:          return A2ResourceKindMod;
        case A2VersionFolderResourcePacks: return A2ResourceKindResourcePack;
        case A2VersionFolderShaderPacks:   return A2ResourceKindShaderPack;
        case A2VersionFolderSaves:         return A2ResourceKindWorld;
        case A2VersionFolderScreenshots:   return A2ResourceKindScreenshot;
        case A2VersionFolderCount:         return A2ResourceKindCount;
    }
    return A2ResourceKindCount;
}

/// 该类型是否已接入统一列表页（P2：模组 / 资源包；P4：存档）。
static BOOL A2KindIsManageable(A2ResourceKind kind) {
    return kind == A2ResourceKindMod
        || kind == A2ResourceKindResourcePack
        || kind == A2ResourceKindWorld
        || kind == A2ResourceKindScreenshot;
}

/// 按类型构造 Provider。装配层只做「给路径 + 给门控」，不碰文件系统。
///
/// 资源包要写 options.txt，因此除了自己的目录还要游戏目录；
/// 游戏在跑时那份文件会被周期性回写，此时一律只读（开关/排序不出现）。
static id<A2ResourceProvider> A2MakeProviderForKind(A2ResourceKind kind, A2Version *version) {
    if (version == nil) {
        return nil;
    }
    switch (kind) {
        case A2ResourceKindMod: {
            NSString *directory = [version directoryForFolder:A2VersionFolderMods];
            return directory.length ? [[A2ModResourceProvider alloc] initWithModsDirectory:directory] : nil;
        }
        case A2ResourceKindResourcePack: {
            NSString *directory = [version directoryForFolder:A2VersionFolderResourcePacks];
            if (directory.length == 0) {
                return nil;
            }
            return [[A2ResourcePackResourceProvider alloc]
                initWithResourcePacksDirectory:directory
                                 gameDirectory:[version gameDirectory]
                               optionsWritable:![A2LaunchSession jvmAlreadyCreated]];
        }
        case A2ResourceKindWorld: {
            NSString *directory = [version directoryForFolder:A2VersionFolderSaves];
            return directory.length ? [[A2WorldResourceProvider alloc] initWithSavesDirectory:directory] : nil;
        }
        case A2ResourceKindScreenshot: {
            NSString *directory = [version directoryForFolder:A2VersionFolderScreenshots];
            return directory.length
                ? [[A2ScreenshotResourceProvider alloc] initWithScreenshotsDirectory:directory]
                : nil;
        }
        default:
            return nil;
    }
}

@implementation A2VersionSettingsViewController

- (instancetype)initWithVersionName:(NSString *)versionName {
    self = [super init];
    if (!self) return nil;
    _versionName = [versionName copy];
    _folderRows = [NSMutableArray array];
    _categoryRows = [NSMutableArray array];

    // 从管理器里找到对应版本（拿到真实的隔离配置）
    for (A2Version *v in A2VersionManager.shared.versions) {
        if ([v.name isEqualToString:versionName]) {
            _version = v;
            break;
        }
    }
    if (!_version) {
        _version = [[A2Version alloc] initWithName:versionName
                                          gameHome:A2VersionManager.shared.gameHome];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.pageTitle = _version.name;

    // 左上返回不再直接出页：先过「有没有未保存的修改」这一关。
    __weak typeof(self) weakSelf = self;
    self.onBack = ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        [self requestClose];
    };

    [self setupHeaderCard];
    [self setupIsolationSection];
    [self setupFolderSection];
    [self setupLaunchSection];
    [self setupDangerSection];
    [self setupSaveButton];

    [self refreshIsolationUI];

    // 快照最后取：上面几个 setup 只读数据，不写配置。
    self.savedConfigSnapshot = [self configSnapshot];
    [self refreshDirtyUI];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    // 出页兜底：除「放弃修改」之外的任何离开路径（侧滑返回、上层盖住、销毁）
    // 都把改动落盘，避免用户改了设置却因为退出方式不同而静默丢失。
    if (!self.discardsChangesOnExit && [self hasUnsavedChanges]) {
        (void)[self commitConfigWithReason:@"view_disappear"];
    }
}

#pragma mark - 未保存修改与关闭

/// 本页能改的所有项 —— 只收这五项，隔离档位等全局项不在内。
- (NSDictionary<NSString *, id> *)configSnapshot {
    A2VersionIsolation *iso = _version.isolation;
    return @{
        @"javaRuntime": iso.javaRuntime ?: @"",
        @"renderer": iso.renderer ?: @"",
        @"sfpewCompatLayer": @(iso.sfpewCompatLayer),
        @"jvmArgs": iso.jvmArgs ?: @"",
        @"gameArgs": iso.gameArgs ?: @"",
        @"skipGameIntegrityCheck": @(iso.skipGameIntegrityCheck),
        // ★2026-11-01 修「改了开关但保存按钮是灰的」★ 脏检查快照必须包含这一项，
        //   否则 hasUnsavedChanges 恒为 NO ⇒ 点不了保存 ⇒ 重启回落到关。
        @"gl2FixedPipeline": @(iso.gl2FixedPipeline),
        @"gl2FixedPipelineSet": @(iso.gl2FixedPipelineSet),
        // ★隔离矩阵三项★：改了档位 / 逐项覆盖 / 额外目录也要点亮「保存」。
        @"isolationPreset": @(iso.isolationPreset),
        @"isolationOverrides": (iso.isolationOverrides ?: @{}),
        @"isolationExtraDirs": (iso.isolationExtraDirs ?: @[]),
    };
}

- (BOOL)hasUnsavedChanges {
    if (!self.savedConfigSnapshot) return NO;
    return ![[self configSnapshot] isEqualToDictionary:self.savedConfigSnapshot];
}

/// 编辑动作统一走这里：不立刻写盘，只刷新「保存」按钮与「未保存」提示。
/// 落盘时机 = 点保存 / 点返回时选「保存并关闭」/ 任何离开路径的兜底。
- (void)markConfigEdited {
    [self refreshDirtyUI];
}

/// 落盘并把快照对齐成当前值（之后 hasUnsavedChanges 自然为 NO）。
/// P4：这里才是“编辑真正执行”的位置；守卫拒绝时不写盘，页面保持 dirty。
- (BOOL)commitConfigWithReason:(NSString *)reason {
    return [self commitConfigWithReason:reason skipGuard:NO];
}

/// `skipGuard=YES` 只给“同一次用户动作里已经问过 onBeforeEdit”的后续落盘用
/// （当前是重命名：先问守卫，改名后再把待保存配置落到新路径）。
- (BOOL)commitConfigWithReason:(NSString *)reason skipGuard:(BOOL)skipGuard {
    if (![self hasUnsavedChanges]) {
        [self refreshDirtyUI];
        return YES;
    }
    if (!skipGuard &&
        ![A2PluginJSRuntimeHost evaluateInstanceGuardEvent:@"onBeforeEdit"
                                                   version:_version
                                                   changes:@{}
                                                      from:self]) {
        [A2Log log:@"[A2-VERCFG] 实例守卫拒绝保存 %@ reason=%@", _version.name, reason ?: @"?"];
        return NO;
    }
    [_version saveConfig];
    self.savedConfigSnapshot = [self configSnapshot];
    [self refreshDirtyUI];
    [A2Log log:@"[A2-VERCFG] 保存版本配置 %@ reason=%@", _version.name, reason ?: @"?"];
    return YES;
}

/// 「保存」按钮只在有改动时可用；提示文字同理。
- (void)refreshDirtyUI {
    BOOL dirty = [self hasUnsavedChanges];
    self.saveButton.enabled = dirty;
    self.saveButton.alpha = dirty ? 1.0 : 0.35;
    self.dirtyLabel.hidden = !dirty;
}

- (void)setupSaveButton {
    __weak typeof(self) weakSelf = self;
    self.saveButton = [self addTrailingButtonWithSymbol:@"checkmark" action:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (![self commitConfigWithReason:@"save_button"]) return;
        [A2Toast show:@"已保存" inView:self.view];
        UINotificationFeedbackGenerator *feedback = [UINotificationFeedbackGenerator new];
        [feedback notificationOccurred:UINotificationFeedbackTypeSuccess];
    }];
    // 顶部另有「保存」这一明确出口；返回箭头则是「关页」，两件事不混。
    self.saveButton.accessibilityLabel = @"保存";
}

/// 关闭本页的唯一出口：没有改动直接出页；有改动先问。
- (void)requestClose {
    if (![self hasUnsavedChanges]) {
        [A2Log log:@"[A2-VERCFG] 关闭 %@（无未保存修改，直接返回）", _version.name];
        [self closeSelf];
        return;
    }

    [A2Log log:@"[A2-VERCFG] 关闭 %@ 时存在未保存修改 ⇒ 询问保存或放弃", _version.name];
    // 弹窗由本页 present（UIKit 强持有），handler 里必须弱引用 self，
    // 否则 self → 弹窗 → handler → self 成环，关页后整页都不释放。
    __weak typeof(self) weakSelf = self;
    A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"有未保存的修改"
                                                 message:@"关闭前要先保存这些设置吗？"];
    [sheet addOptionWithTitle:@"保存并关闭"
                     selected:YES
                  destructive:NO
                      handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (![self commitConfigWithReason:@"close_save"]) return;
        [self closeSelf];
    }];
    [sheet addOptionWithTitle:@"放弃修改"
                     selected:NO
                  destructive:YES
                      handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        // 丢弃：把内存里的改动还原成快照值，再抑制离开时的自动落盘。
        self.discardsChangesOnExit = YES;
        [self revertToSavedSnapshot];
        [A2Log log:@"[A2-VERCFG] 放弃未保存修改 %@", self.version.name];
        [self closeSelf];
    }];
    [sheet presentFrom:self];
}

/// 把 isolation 还原成快照值（「放弃修改」用）。
- (void)revertToSavedSnapshot {
    NSDictionary<NSString *, id> *snapshot = self.savedConfigSnapshot;
    if (!snapshot) return;

    A2VersionIsolation *iso = _version.isolation;
    NSString *javaRuntime = snapshot[@"javaRuntime"];
    NSString *renderer = snapshot[@"renderer"];
    NSNumber *sfpewCompat = snapshot[@"sfpewCompatLayer"];
    NSString *jvmArgs = snapshot[@"jvmArgs"];
    NSString *gameArgs = snapshot[@"gameArgs"];
    NSNumber *skipIntegrity = snapshot[@"skipGameIntegrityCheck"];

    iso.javaRuntime = javaRuntime.length ? javaRuntime : nil;
    iso.renderer = renderer.length ? renderer : nil;
    iso.sfpewCompatLayer = sfpewCompat.boolValue;
    iso.jvmArgs = jvmArgs.length ? jvmArgs : nil;
    iso.gameArgs = gameArgs.length ? gameArgs : nil;
    iso.skipGameIntegrityCheck = (A2SettingState)skipIntegrity.integerValue;

    // 隔离矩阵三项也属于「本页能改的东西」：放弃修改必须一起还原。
    iso.isolationPreset = [snapshot[@"isolationPreset"] integerValue];
    id overrides = snapshot[@"isolationOverrides"];
    iso.isolationOverrides = ([overrides isKindOfClass:NSDictionary.class] &&
                              [(NSDictionary *)overrides count]) ? overrides : nil;
    id extras = snapshot[@"isolationExtraDirs"];
    iso.isolationExtraDirs = ([extras isKindOfClass:NSArray.class] &&
                              [(NSArray *)extras count]) ? extras : nil;

    [self refreshIsolationUI];
    [self refreshLaunchConfigUI];
    [self refreshDirtyUI];
}

/// 按 isolation 的当前值刷「启动配置」那几行的显示（放弃修改后还原界面用）。
- (void)refreshLaunchConfigUI {
    A2VersionIsolation *iso = _version.isolation;
    _javaRuntimeRow.valueText = iso.javaRuntime.length ? iso.javaRuntime : @"跟随全局";
    _rendererRow.valueText = [self rendererDisplayNameForIdentifier:iso.renderer];
    _sfpewCompatRow.on = iso.sfpewCompatLayer;
    _jvmRow.valueText = iso.jvmArgs.length ? iso.jvmArgs : @"跟随全局";
    _gameArgsRow.valueText = iso.gameArgs.length ? iso.gameArgs : @"跟随全局";
    _integrityRow.on = (iso.skipGameIntegrityCheck == A2SettingStateEnable);
}

/// 渲染器标识 → 界面显示名（缺本地化 key 时回退技术名/标识）。
/// 选项列表与「放弃修改」后的回刷共用同一份映射，不各拼一次。
- (NSString *)rendererDisplayNameForIdentifier:(NSString *)identifier {
    if (identifier.length == 0) return @"跟随全局";
    for (A2Renderer *r in [A2RendererCatalog allCandidates]) {
        if (![r.identifier isEqualToString:identifier]) continue;
        NSString *key = [A2RendererCatalog nameLocalizationKeyForIdentifier:r.identifier];
        NSString *name = [A2RuntimeStrings stringForKey:key];
        if (name.length == 0 || [name isEqualToString:key]) name = r.displayName ?: r.identifier;
        return name;
    }
    return identifier;
}

- (void)closeSelf {
    UINavigationController *nav = self.navigationController;
    if (!nav) {
        [self dismissViewControllerAnimated:YES completion:nil];
        return;
    }
    [nav popViewControllerAnimated:YES];
}


#pragma mark - 顶部信息

- (void)setupHeaderCard {
    A2ColorScheme *t = A2ThemeManager.shared.scheme;

    A2GlassCard *card = [[A2GlassCard alloc] initWithFrame:CGRectZero];
    card.cornerRadius = A2RadiusXL;
    card.elevation = A2CardElevationLow;

    UILabel *name = [[UILabel alloc] initWithFrame:CGRectZero];
    name.font = [UIFont systemFontOfSize:19 weight:UIFontWeightBold];
    name.textColor = t.cOnSurface;
    name.text = _version.name;

    UILabel *status = [[UILabel alloc] initWithFrame:CGRectZero];
    status.font = [A2Typography caption];
    status.textColor = _version.isValid ? t.cSuccess : t.cError;
    status.text = _version.isValid ? @"版本文件完整" : @"版本文件不完整";

    // 「未保存」提示：只在真的有改动时出现（refreshDirtyUI 控制显隐），
    // 让「右上角保存亮了」这件事有文字对应，不用用户去猜按钮为什么变灰。
    _dirtyLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _dirtyLabel.font = [A2Typography caption];
    _dirtyLabel.textColor = t.cWarning;
    _dirtyLabel.numberOfLines = 1;
    _dirtyLabel.text = @"有未保存的修改 · 关闭前会提示保存";
    _dirtyLabel.hidden = YES;

    UILabel *path = [[UILabel alloc] initWithFrame:CGRectZero];
    path.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    path.textColor = t.cOnSurfaceVariant;
    path.numberOfLines = 3;
    path.lineBreakMode = NSLineBreakByTruncatingMiddle;
    path.text = _version.versionPath;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:
                          @[name, status, _dirtyLabel, path]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = A2SpaceS;
    [stack setCustomSpacing:A2SpaceM afterView:_dirtyLabel];

    // ★插件插入点 ④★ `version.detail.header`：徽标成一行，追加在标题卡的栈尾。
    // 未装插件时这行循环空转 —— 标题卡的排版与接线前逐字相同。
    NSArray<UIView *> *headerBadges = [self pluginHeaderBadges];
    if (headerBadges.count > 0) {
        UIStackView *badgeRow = [[UIStackView alloc] initWithArrangedSubviews:headerBadges];
        badgeRow.axis = UILayoutConstraintAxisHorizontal;
        badgeRow.spacing = A2SpaceXS;
        badgeRow.alignment = UIStackViewAlignmentCenter;
        [stack addArrangedSubview:badgeRow];
    }

    [card.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:card.contentView.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:card.contentView.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:card.contentView.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:card.contentView.trailingAnchor],
    ]];

    [self addSection:card];
}

/// ★插件插入点 ④★ `version.detail.header`（PLUGIN-COMPAT 2.2：放徽标、短文本、图标）。
///
/// 每次进页面新建一份视图：同一个 UIView 不能挂在两张卡上。
/// 条目已由宿主按「该位置画得出来的 component」过滤过，这里只管建视图。
- (NSArray<UIView *> *)pluginHeaderBadges {
    NSArray<A2PluginSlotContribution *> *entries =
        [A2PluginContributionHost entriesForSlot:@"version.detail.header"];
    NSMutableArray<UIView *> *views = [NSMutableArray arrayWithCapacity:entries.count];
    for (A2PluginSlotContribution *entry in entries) {
        UIView *badge = [A2PluginContributionHost badgeForEntry:entry onDarkSurface:NO];
        if (badge != nil) [views addObject:badge];
    }
    return views;
}

#pragma mark - 版本隔离（本实例覆盖）

- (void)setupIsolationSection {
    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:@"版本隔离（本实例）"];
    _isolationSection = section;
    section.footerText = @"默认跟随「设置 → 游戏」里的全局档位；这里可以只给本实例换档位或逐项覆盖。";

    _modeRow = [[A2SettingsRow alloc] init];
    _modeRow.symbolName = @"square.split.2x1.fill";
    _modeRow.title = @"隔离档位";
    _modeRow.accessory = A2SettingsRowAccessoryDisclosure;
    _modeRow.onTap = ^{
        __weak typeof(self) weakSelf = self;
        A2VersionIsolation *iso = weakSelf.version.isolation;
        A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"本实例的隔离档位"
                                                     message:@"「跟随全局」= 用设置 → 游戏里的那一档"];
        [sheet addOptionWithTitle:@"跟随全局"
                         selected:(iso.isolationPreset == A2IsolationPresetFollowGlobal)
                      destructive:NO
                          handler:^{
            weakSelf.version.isolation.isolationPreset = A2IsolationPresetFollowGlobal;
            [weakSelf markConfigEdited];
            [weakSelf refreshIsolationUI];
        }];
        for (NSInteger p = A2IsolationPresetShared; p <= A2IsolationPresetCustom; p++) {
            A2IsolationPreset preset = (A2IsolationPreset)p;
            [sheet addOptionWithTitle:[NSString stringWithFormat:@"档位 %ld · %@",
                                       (long)p, A2IsolationPresetDisplayName(preset)]
                             selected:(iso.isolationPreset == p)
                          destructive:NO
                              handler:^{
                weakSelf.version.isolation.isolationPreset = p;
                [weakSelf markConfigEdited];
                [weakSelf refreshIsolationUI];
            }];
        }
        [sheet addOptionWithTitle:@"清除本实例的全部覆盖"
                        selected:NO
                     destructive:YES
                         handler:^{
            A2VersionIsolation *config = weakSelf.version.isolation;
            config.isolationPreset = A2IsolationPresetFollowGlobal;
            config.isolationOverrides = nil;
            [weakSelf markConfigEdited];
            [weakSelf refreshIsolationUI];
            [A2Log log:@"[A2-ISO] 实例 %@ 清除隔离覆盖（回到跟随全局）", weakSelf.version.name];
        }];
        [sheet presentFrom:weakSelf];
    };
    [section addRow:_modeRow];

    _pathRow = [[A2SettingsRow alloc] init];
    _pathRow.symbolName = @"folder.fill";
    _pathRow.title = @"当前游戏目录";
    _pathRow.accessory = A2SettingsRowAccessoryNone;
    [section addRow:_pathRow];

    [self addSection:section];

    // ---- 13 类逐项覆盖 ----
    A2SettingsSection *matrixSection = [[A2SettingsSection alloc] initWithTitle:@"隔离项（本实例）"];
    _matrixSection = matrixSection;
    for (NSNumber *n in A2IsolationAllCategories()) {
        A2IsolationCategory category = (A2IsolationCategory)n.integerValue;
        A2SettingsRow *row = [[A2SettingsRow alloc] init];
        row.symbolName = @"square.split.1x2";
        row.title = A2IsolationCategoryDisplayName(category);
        row.accessory = A2SettingsRowAccessorySwitch;
        row.onToggle = ^(BOOL isOn) {
            __weak typeof(self) weakSelf = self;
            A2VersionIsolation *config = weakSelf.version.isolation;
            NSMutableDictionary<NSString *, NSNumber *> *map =
                [config.isolationOverrides mutableCopy] ?: [NSMutableDictionary dictionary];
            map[A2IsolationCategoryKey(category)] = @(isOn);
            config.isolationOverrides = map;
            [weakSelf markConfigEdited];
            [weakSelf refreshIsolationUI];
            [A2Log log:@"[A2-ISO] 实例 %@：%@ 覆盖为 %@", weakSelf.version.name,
                    A2IsolationCategoryDisplayName(category), isOn ? @"隔离" : @"共享"];
        };
        [_categoryRows addObject:row];
        [matrixSection addRow:row];
    }

    // ---- 额外隔离目录（自由填）----
    A2SettingsRow *extraRow = [[A2SettingsRow alloc] init];
    _extraRow = extraRow;
    extraRow.symbolName = @"folder.badge.gearshape";
    extraRow.title = @"额外隔离目录";
    extraRow.subtitle = @"模组自建的目录（如 journeymap）可加在这里，按实例隔离";
    extraRow.accessory = A2SettingsRowAccessoryDisclosure;
    extraRow.onTap = ^{
        __weak typeof(self) weakSelf = self;
        NSArray<NSString *> *extras = weakSelf.version.isolation.isolationExtraDirs ?: @[];
        A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"额外隔离目录"
                                                     message:(extras.count
                                                              ? @"点一项即可移除"
                                                              : @"还没有添加过")];
        for (NSString *name in extras) {
            [sheet addOptionWithTitle:[NSString stringWithFormat:@"移除「%@」", name]
                             selected:NO
                          destructive:YES
                              handler:^{
                NSMutableArray<NSString *> *remain =
                    [weakSelf.version.isolation.isolationExtraDirs mutableCopy];
                [remain removeObject:name];
                weakSelf.version.isolation.isolationExtraDirs = remain.count ? remain : nil;
                [weakSelf markConfigEdited];
                [weakSelf refreshIsolationUI];
            }];
        }
        [sheet addOptionWithTitle:@"添加目录…" selected:NO destructive:NO handler:^{
            A2InputDialog *dialog = [A2InputDialog dialogWithTitle:@"额外隔离目录"
                                                           message:@"填游戏目录下的一级目录名（如 journeymap）"
                                                             label:@"目录名"
                                                       initialText:nil];
            dialog.autocapitalizationType = UITextAutocapitalizationTypeNone;
            dialog.onCommit = ^(NSString *text, void (^done)(BOOL, NSString *)) {
                NSString *trimmed = [text stringByTrimmingCharactersInSet:
                                     NSCharacterSet.whitespaceAndNewlineCharacterSet];
                if (!A2IsolationValidExtraDirectoryName(trimmed)) {
                    done(NO, @"只能是一级目录名（不含 /，不以 . 开头）");
                    return;
                }
                if ([weakSelf.version.isolation.isolationExtraDirs containsObject:trimmed]) {
                    done(NO, @"已经添加过了");
                    return;
                }
                NSMutableArray<NSString *> *list =
                    [weakSelf.version.isolation.isolationExtraDirs mutableCopy]
                    ?: [NSMutableArray array];
                [list addObject:trimmed];
                weakSelf.version.isolation.isolationExtraDirs = list;
                [weakSelf markConfigEdited];
                [weakSelf refreshIsolationUI];
                done(YES, nil);
            };
            [dialog presentFrom:weakSelf];
        }];
        [sheet presentFrom:weakSelf];
    };
    [matrixSection addRow:extraRow];

    [self addSection:matrixSection];
}

/// 实时刷新隔离相关文案与开关 —— 档位 / 逐项覆盖 / 版本变化都要重算路径。
- (void)refreshIsolationUI {
    A2IsolationPlan *plan = _version.isolationPlan;
    A2VersionIsolation *config = _version.isolation;

    _modeRow.valueText = plan.hasAnyIsolation
        ? A2IsolationPresetDisplayName(plan.preset) : @"完全共享";
    BOOL fromInstance = [plan.presetSource isEqualToString:@"实例"];
    _modeRow.subtitle = [NSString stringWithFormat:@"%@ · %@",
                         fromInstance ? @"本实例覆盖" : @"跟随全局",
                         [plan summaryText]];
    _pathRow.valueText = nil;
    _pathRow.subtitle = [_version gameDirectory];

    // 13 类：开关状态 = 生效值；副标题标明「本实例覆盖 / 跟随全局」
    for (NSUInteger i = 0; i < _categoryRows.count && i < A2IsolationCategoryCount; i++) {
        A2IsolationCategory category = (A2IsolationCategory)i;
        A2SettingsRow *row = _categoryRows[i];
        row.on = [plan isolatesCategory:category];
        BOOL overridden = config.isolationOverrides[
            A2IsolationCategoryKey(category)] != nil;
        row.subtitle = [NSString stringWithFormat:@"%@ · %@",
                        A2IsolationCategoryPathHint(category),
                        overridden ? @"本实例覆盖" : @"跟随全局"];
    }

    NSUInteger extraCount = plan.extraDirectories.count;
    _extraRow.valueText = extraCount ? [NSString stringWithFormat:@"%lu 个", (unsigned long)extraCount]
                                     : @"无";

    // 五个内容目录的实际路径（隔离后就在版本目录下）
    for (NSUInteger i = 0; i < _folderRows.count && i < A2VersionFolderCount; i++) {
        _folderRows[i].valueText = [self shortenPath:
            [_version directoryForFolder:(A2VersionFolder)i]];
    }

    _isolationSection.footerText = [NSString stringWithFormat:
        @"当前：%@（%@）。开隔离的类别在 versions/%@/ 下，其余共享游戏文件夹顶层。",
        [plan summaryText], fromInstance ? @"本实例" : @"跟随全局", _version.name];
    _matrixSection.footerText = @"逐项开关优先于档位：这里改过的项会盖掉全局默认，只对本实例生效。";
}

/// 路径太长，只显示最后两段
- (NSString *)shortenPath:(NSString *)path {
    NSArray<NSString *> *parts = [path componentsSeparatedByString:@"/"];
    if (parts.count <= 2) return path;
    return [NSString stringWithFormat:@"…/%@/%@",
            parts[parts.count - 2], parts[parts.count - 1]];
}

#pragma mark - 可隔离目录

- (void)setupFolderSection {
    _folderSection = [[A2SettingsSection alloc] initWithTitle:@"版本内容"];
    _folderSection.footerText = @"右边是这一项当前的实际位置（隔离的那几项在版本目录下，其余在游戏文件夹顶层）。";

    // 与侧栏 / 资源徽标统一：资源包用 iOS 13 就存在的 rectangle.stack.fill
    //（photo.stack.fill 是 iOS 16 起才有的符号，在 iOS 15 真机上取不到图）。
    NSArray<NSString *> *symbols = @[@"puzzlepiece.extension.fill", @"rectangle.stack.fill",
                                     @"map.fill", @"sun.max.fill", @"photo.fill"];

    for (NSUInteger i = 0; i < A2VersionFolderCount; i++) {
        A2SettingsRow *row = [[A2SettingsRow alloc] init];
        row.symbolName = symbols[i];
        row.title = A2VersionFolderDisplayName((A2VersionFolder)i);
        row.accessory = A2SettingsRowAccessoryDisclosure;

        // 已接入统一列表页的类型 → 进管理页；其余类型暂留路径提示（P4 逐个接入）。
        A2VersionFolder folder = (A2VersionFolder)i;
        A2ResourceKind kind = A2KindForVersionFolder(folder);
        __weak typeof(self) weakSelf = self;
        if (A2KindIsManageable(kind)) {
            row.onTap = ^{
                __strong typeof(weakSelf) self = weakSelf;
                [self openResourceListForKind:kind folder:folder];
            };
        } else {
            row.onTap = ^{
                __strong typeof(weakSelf) self = weakSelf;
                if (!self) return;
                [A2Toast show:[NSString stringWithFormat:@"%@：%@",
                                A2VersionFolderDisplayName(folder),
                                [self.version directoryForFolder:folder]]
                       inView:self.view];
            };
        }

        [_folderRows addObject:row];
        [_folderSection addRow:row];
    }

    [self addSection:_folderSection];
}

/// 预览入口只认图片：将来接文本/网页预览时在这里加分支，页面不用改。
- (BOOL)isImagePath:(nullable NSString *)path {
    NSString *ext = [path.pathExtension lowercaseString];
    return [ext isEqualToString:@"png"] || [ext isEqualToString:@"jpg"] || [ext isEqualToString:@"jpeg"];
}

/// 打开统一资源列表页。
///
/// 目录在**点击时**按当前生效的隔离计划现算：本页刚改过的隔离档位可能还没落盘，
/// 沿用 build 时的路径字符串就会指到旧位置（这是旧 `initWithVersion:` 写法没有的问题，
/// 因为它把解析放在目标页 init 里；这里同样保证「谁用谁解析」）。
- (void)openResourceListForKind:(A2ResourceKind)kind folder:(A2VersionFolder)folder {
    id<A2ResourceProvider> provider = A2MakeProviderForKind(kind, self.version);
    if (provider == nil) {
        [A2Log log:@"[RES] %@ 无可用 Provider，目录=%@",
                 A2ResourceKindDisplayName(kind),
                 [self.version directoryForFolder:folder] ?: @"(空)"];
        [A2Toast show:@"该类型暂未接入管理页" inView:self.view];
        return;
    }

    A2ResourceStore *store = [[A2ResourceStore alloc] initWithProviders:@[provider]];
    A2ResourceListViewController *vc =
        [[A2ResourceListViewController alloc] initWithStore:store kind:kind];

    // 预览出口按内容类型决定，页面只负责「点开了」。目前只有图片类有查看器。
    vc.previewHandler = ^(UIViewController *host, A2ResourceItem *item) {
        if (![self isImagePath:item.iconPath]) {
            return;
        }
        A2ImagePreviewViewController *preview =
            [[A2ImagePreviewViewController alloc] initWithImagePath:item.iconPath];
        [host presentViewController:preview animated:YES completion:nil];
    };

    [self.navigationController pushViewController:vc animated:YES];
}

#pragma mark - 启动配置

- (void)setupLaunchSection {
    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:@"启动配置"];
    section.footerText = @"留空则使用全局设置。这些配置存在版本的 .air_version/config.json 里。";

    A2VersionIsolation *iso = _version.isolation;

    // ---- ★实例级 Java 运行时★（空 = 跟随全局）----
    A2SettingsRow *javaRow = [[A2SettingsRow alloc] init];
    self.javaRuntimeRow = javaRow;
    javaRow.symbolName = @"cup.and.saucer";
    javaRow.title = @"Java 运行时";
    javaRow.valueText = iso.javaRuntime.length ? iso.javaRuntime : @"跟随全局";
    javaRow.accessory = A2SettingsRowAccessoryDisclosure;
    __weak A2SettingsRow *weakJavaRow = javaRow;
    javaRow.onTap = ^{
        __weak typeof(self) weakSelf = self;
        A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"Java 运行时"
                                                     message:@"实例级覆盖；「跟随全局」用设置 → 游戏 → 运行环境 里的那档"];
        [sheet addOptionWithTitle:@"跟随全局"
                         selected:(weakSelf.version.isolation.javaRuntime.length == 0)
                      destructive:NO
                          handler:^{
            weakSelf.version.isolation.javaRuntime = nil;
            [weakSelf markConfigEdited];
            weakJavaRow.valueText = @"跟随全局";
        }];
        for (NSString *dir in [A2JavaRuntimeCatalog allDirectoryNames]) {
            [sheet addOptionWithTitle:dir
                             selected:[dir isEqualToString:weakSelf.version.isolation.javaRuntime ?: @""]
                          destructive:NO
                              handler:^{
                weakSelf.version.isolation.javaRuntime = dir;
                [weakSelf markConfigEdited];
                weakJavaRow.valueText = dir;
            }];
        }
        [sheet presentFrom:weakSelf];
    };
    [section addRow:javaRow];

    // ---- ★实例级渲染器★（空 = 跟随全局）----
    A2SettingsRow *rendererRow = [[A2SettingsRow alloc] init];
    self.rendererRow = rendererRow;
    rendererRow.symbolName = @"paintbrush";
    rendererRow.title = @"渲染器";
    rendererRow.valueText = iso.renderer.length ? iso.renderer : @"跟随全局";
    rendererRow.accessory = A2SettingsRowAccessoryDisclosure;
    __weak A2SettingsRow *weakRendererRow = rendererRow;
    rendererRow.onTap = ^{
        __weak typeof(self) weakSelf = self;
        A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"渲染器"
                                                     message:@"实例级覆盖；「跟随全局」用设置 → 游戏 → 运行环境 里的那项"];
        [sheet addOptionWithTitle:@"跟随全局"
                         selected:(weakSelf.version.isolation.renderer.length == 0)
                      destructive:NO
                          handler:^{
            weakSelf.version.isolation.renderer = nil;
            [weakSelf markConfigEdited];
            weakRendererRow.valueText = @"跟随全局";
        }];
        for (A2Renderer *r in [A2RendererCatalog allCandidates]) {
            NSString *name = [weakSelf rendererDisplayNameForIdentifier:r.identifier] ?: r.identifier;
            [sheet addOptionWithTitle:name
                             selected:[r.identifier isEqualToString:weakSelf.version.isolation.renderer ?: @""]
                          destructive:NO
                              handler:^{
                weakSelf.version.isolation.renderer = r.identifier;
                [weakSelf markConfigEdited];
                weakRendererRow.valueText = name;
            }];
        }
        [sheet presentFrom:weakSelf];
    };
    [section addRow:rendererRow];

    // ---- ★[A2-SFPEW] 兼容层开关（默认关；按实例保存）----
    //   ★不是渲染器档位★：它叠在**上面选中的渲染器**之上，让 GL 解析先问 SFPEW（老版本固定管线）。
    //   三重闸门的判定在启动侧（A2LaunchSession）：渲染器自带固定管线 / 已启用 FPE 模组 / 已选独立档位
    //   ⇒ 本行只负责存用户的选择，不在这里判断「会不会生效」（也不替用户改回去）。
    A2SettingsRow *sfpewCompatRow = [[A2SettingsRow alloc] init];
    self.sfpewCompatRow = sfpewCompatRow;
    sfpewCompatRow.symbolName = @"square.stack.3d.up";
    sfpewCompatRow.title = @"SFPEW 兼容层（老版本固定管线，实验）";
    sfpewCompatRow.subtitle = @"叠在所选渲染器之上；gl4es/KW/GL2 与已装 angelica/actinium 时自动不生效";
    sfpewCompatRow.accessory = A2SettingsRowAccessorySwitch;
    sfpewCompatRow.on = iso.sfpewCompatLayer;
    sfpewCompatRow.onToggle = ^(BOOL isOn) {
        __weak typeof(self) weakSelf = self;
        weakSelf.version.isolation.sfpewCompatLayer = isOn;
        [weakSelf markConfigEdited];
        [A2Log log:@"[A2-SFPEW] 实例 %@ 的兼容层开关改为 %@（保存后生效）",
         weakSelf.version.name, isOn ? @"开" : @"关"];
    };
    [section addRow:sfpewCompatRow];

    // ---- ★[A2-GL2] 自研固定管线层开关（按实例保存；未动过 ⇒ 自动档）----
    //   与 SFPEW 那条不是一回事：SFPEW 是第三方包装层（叠加在渲染器之上），
    //   GL2 是我们自己的实现（JNI 抢占 org.lwjgl.opengl.GL11），不需要动 libname。
    {
        // 自动档：1.12 及以下默认开（版本名形如 1.12.2 / 1.16.5 / 26.1）
        //   1.16.5 不再走固定管线层：改用 Framebuffer.blitToScreen 的专用 FBO 上屏。
        NSArray<NSString *> *nameParts = [self.version.name componentsSeparatedByString:@"."];
        NSInteger vMajor = nameParts.count > 0 ? nameParts[0].integerValue : 0;
        NSInteger vMinor = nameParts.count > 1 ? nameParts[1].integerValue : 0;
        BOOL autoOn = (vMajor == 1 && vMinor > 0 && vMinor <= 12);

        A2SettingsRow *gl2Row = [[A2SettingsRow alloc] init];
        gl2Row.symbolName = @"square.3.layers.3d";
        gl2Row.title = @"自研 GL2 固定管线层（实验）";
        gl2Row.subtitle = @"接管 glBegin/矩阵栈/立即模式；不依赖 SFPEW，也不改 libname";
        gl2Row.accessory = A2SettingsRowAccessorySwitch;
        gl2Row.on = iso.gl2FixedPipelineSet ? iso.gl2FixedPipeline : autoOn;
        gl2Row.onToggle = ^(BOOL isOn) {
            __weak typeof(self) weakSelf = self;
            weakSelf.version.isolation.gl2FixedPipeline = isOn;
            weakSelf.version.isolation.gl2FixedPipelineSet = YES;
            [weakSelf markConfigEdited];
            [A2Log log:@"[A2-GL2] 实例 %@ 的固定管线层开关改为 %@（保存后生效）",
             weakSelf.version.name, isOn ? @"开" : @"关"];
        };
        [section addRow:gl2Row];
    }

    A2SettingsRow *jvmRow = [[A2SettingsRow alloc] init];
    self.jvmRow = jvmRow;
    jvmRow.symbolName = @"terminal";
    jvmRow.title = @"JVM 参数";
    jvmRow.valueText = iso.jvmArgs.length ? iso.jvmArgs : @"跟随全局";
    jvmRow.accessory = A2SettingsRowAccessoryDisclosure;
    // 注意：row 持有 onTap，onTap 里若再强引用 row 就会形成循环。
    // 这里对 row 也用 weak 捕获。
    __weak A2SettingsRow *weakJvmRow = jvmRow;
    jvmRow.onTap = ^{
        __weak typeof(self) weakSelf = self;
        A2InputDialog *dlg = [A2InputDialog dialogWithTitle:@"JVM 参数"
                                                    message:@"留空则使用全局设置"
                                                      label:@"JVM 参数"
                                                initialText:weakSelf.version.isolation.jvmArgs];
        dlg.keyboardType = UIKeyboardTypeASCIICapable;
        dlg.autocapitalizationType = UITextAutocapitalizationTypeNone;
        dlg.onFinish = ^(BOOL committed, NSString *text) {
            if (!committed) return;
            weakSelf.version.isolation.jvmArgs = text;
            [weakSelf markConfigEdited];
            weakJvmRow.valueText = weakSelf.version.isolation.jvmArgs.length
                ? weakSelf.version.isolation.jvmArgs : @"跟随全局";
        };
        [dlg presentFrom:weakSelf];
    };
    [section addRow:jvmRow];

    A2SettingsRow *gameArgsRow = [[A2SettingsRow alloc] init];
    self.gameArgsRow = gameArgsRow;
    gameArgsRow.symbolName = @"text.alignleft";
    gameArgsRow.title = @"游戏参数";
    gameArgsRow.valueText = iso.gameArgs.length ? iso.gameArgs : @"跟随全局";
    gameArgsRow.accessory = A2SettingsRowAccessoryDisclosure;
    __weak A2SettingsRow *weakGameArgsRow = gameArgsRow;
    gameArgsRow.onTap = ^{
        __weak typeof(self) weakSelf = self;
        A2InputDialog *dlg = [A2InputDialog dialogWithTitle:@"游戏参数"
                                                    message:@"留空则使用全局设置"
                                                      label:@"游戏参数"
                                                initialText:weakSelf.version.isolation.gameArgs];
        dlg.keyboardType = UIKeyboardTypeASCIICapable;
        dlg.autocapitalizationType = UITextAutocapitalizationTypeNone;
        dlg.onFinish = ^(BOOL committed, NSString *text) {
            if (!committed) return;
            weakSelf.version.isolation.gameArgs = text;
            [weakSelf markConfigEdited];
            weakGameArgsRow.valueText = weakSelf.version.isolation.gameArgs.length
                ? weakSelf.version.isolation.gameArgs : @"跟随全局";
        };
        [dlg presentFrom:weakSelf];
    };
    [section addRow:gameArgsRow];

    A2SettingsRow *integrityRow = [[A2SettingsRow alloc] init];
    self.integrityRow = integrityRow;
    integrityRow.symbolName = @"checkmark.shield";
    integrityRow.title = @"跳过完整性检查";
    integrityRow.subtitle = @"启动更快，但可能掩盖文件损坏";
    integrityRow.accessory = A2SettingsRowAccessorySwitch;
    integrityRow.on = (iso.skipGameIntegrityCheck == A2SettingStateEnable);
    integrityRow.onToggle = ^(BOOL isOn) {
        __weak typeof(self) weakSelf = self;
        weakSelf.version.isolation.skipGameIntegrityCheck =
            isOn ? A2SettingStateEnable : A2SettingStateDisable;
        [weakSelf markConfigEdited];
    };
    [section addRow:integrityRow];

    [self addSection:section];
}

#pragma mark - 危险操作

- (void)setupDangerSection {
    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:@"管理"];

    A2SettingsRow *renameRow = [[A2SettingsRow alloc] init];
    renameRow.symbolName = @"square.and.pencil";
    renameRow.title = @"重命名版本";
    renameRow.accessory = A2SettingsRowAccessoryDisclosure;
    renameRow.onTap = ^{
        __weak typeof(self) weakSelf = self;
        A2InputDialog *dlg = [A2InputDialog dialogWithTitle:@"重命名版本"
                                                    message:nil
                                                      label:@"版本名"
                                                initialText:weakSelf.version.name];
        dlg.autocapitalizationType = UITextAutocapitalizationTypeNone;
        // 重名 / 非法名由 A2VersionManager 判定，失败时弹窗内报错并保留
        dlg.onCommit = ^(NSString *text, void (^done)(BOOL, NSString *)) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) { done(NO, @"操作已取消"); return; }
            NSString *newName = [text stringByTrimmingCharactersInSet:
                                 NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (newName.length == 0) { done(NO, @"名称不能为空"); return; }
            if (![A2PluginJSRuntimeHost evaluateInstanceGuardEvent:@"onBeforeEdit"
                                                           version:self.version
                                                           changes:@{ @"name": newName }
                                                              from:self]) {
                done(NO, @"实例守卫拒绝");
                return;
            }
            NSError *err = nil;
            if ([A2VersionManager.shared renameVersion:self.version to:newName error:&err]) {
                self.pageTitle = newName;
                // 改名后配置目录也跟着换了：把待保存的改动落到新路径上。
                // 守卫已在改名之前问过，这一次落盘不再重复问。
                (void)[self commitConfigWithReason:@"rename" skipGuard:YES];
                done(YES, nil);
            } else {
                done(NO, err.localizedDescription ?: @"重命名失败");
            }
        };
        dlg.onFinish = ^(BOOL committed, NSString *text) {
            if (committed) [A2Toast show:@"已重命名" inView:weakSelf.view];
        };
        [dlg presentFrom:weakSelf];
    };
    [section addRow:renameRow];

    A2SettingsRow *deleteRow = [[A2SettingsRow alloc] init];
    deleteRow.symbolName = @"trash";
    deleteRow.title = @"删除此版本";
    deleteRow.subtitle = @"该操作不可撤销";
    deleteRow.destructive = YES;
    deleteRow.onTap = ^{
        __weak typeof(self) weakSelf = self;
        UIAlertController *alert =
            [UIAlertController alertControllerWithTitle:@"删除版本"
                                                message:[NSString stringWithFormat:
                    @"将删除 %@ 及其所有文件，不可撤销。", weakSelf.version.name]
                                         preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive
                                               handler:^(UIAlertAction *a) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            // 版本目录都要删了：先掐掉「离开时自动落盘」，
            // 否则 saveConfig 会在删除后再把 .air_version/ 建出来（留下空壳）。
            self.discardsChangesOnExit = YES;
            NSError *err = nil;
            if ([A2VersionManager.shared deleteVersion:self.version error:&err]) {
                [A2Toast show:@"已删除" inView:self.view];
                [self closeSelf];
            } else {
                // 删除失败：恢复自动落盘，待保存的改动不能因为一次失败就丢掉。
                self.discardsChangesOnExit = NO;
                [A2Toast show:(err.localizedDescription ?: @"删除失败") inView:self.view];
            }
        }]];
        [weakSelf presentViewController:alert animated:YES completion:nil];
    };
    [section addRow:deleteRow];

    [self addSection:section];
}

@end
