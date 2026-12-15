//
//  A2VersionListViewController.m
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
//  版本管理 —— 左侧游戏目录 + 右侧版本列表。
//
//  布局（左侧目录 + 右侧列表）：
//    ┌──────────┬──────────────────────────────────────┐
//    │ 游戏目录  │  ○ [1] 1.21.5-fabric    📌 ⚙️ ⋯      │
//    │ (当前)   │     Fabric 0.16.10 · 隔离·仅 Mod       │
//    │          │  ○ [1] 1.20.1-forge     📌 ⚙️ ⋯      │
//    │          │     Forge 47.2.0 · 隔离·仅 Mod         │
//    └──────────┴──────────────────────────────────────┘
//
//  列表行间距 12，页面内边距 12。
//

#import "A2VersionListViewController.h"
#import "A2VersionSettingsViewController.h"
#import "A2VersionExportViewController.h"
#import "A2GameVersionListViewController.h"
#import "A2InputDialog.h"
#import "A2TextField.h"
#import "A2VersionManager.h"
#import "A2VersionRowView.h"
#import "A2VersionIsolation.h"   // A2GamePath：游戏目录的校验 / 切换 / 显示名
#import "A2GameDirCatalog.h"      // 多游戏文件夹：自动新建
#import "A2Settings.h"
#import "A2GlassCard.h"
#import "A2PrimaryButton.h"
#import "A2Toast.h"
#import "A2OptionSheet.h"
#import "A2ThemeManager.h"
#import "A2Metrics.h"
#import "A2Typography.h"
#import "A2Log.h"
#import "A2PluginContributionHost.h"   // ★插件 P2 插入点 ③★ versions.list.badge
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

/// 游戏目录项
@interface A2GamePathRow : UIControl
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *pathLabel;
@property (nonatomic, assign, getter=isCurrent) BOOL current;
/// 该行代表的目录全路径（切换时原样交给 A2GamePath 校验）。
@property (nonatomic, copy) NSString *path;
- (instancetype)initWithTitle:(NSString *)title path:(NSString *)path;
- (void)applyTheme;
@end

@implementation A2GamePathRow

- (instancetype)initWithTitle:(NSString *)title path:(NSString *)path {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.layer.cornerRadius = A2RadiusM;
    self.layer.cornerCurve = kCACornerCurveContinuous;

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    _titleLabel.text = title;
    _titleLabel.numberOfLines = 1;
    _titleLabel.adjustsFontSizeToFitWidth = YES;
    _titleLabel.minimumScaleFactor = 0.8;

    _pathLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _pathLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _pathLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular];
    _pathLabel.text = path;
    _pathLabel.numberOfLines = 2;
    _pathLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    _path = [path copy];

    [self addSubview:_titleLabel];
    [self addSubview:_pathLabel];

    [NSLayoutConstraint activateConstraints:@[
        [_titleLabel.topAnchor constraintEqualToAnchor:self.topAnchor constant:A2SpaceS],
        [_titleLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:A2SpaceM],
        [_titleLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-A2SpaceM],

        [_pathLabel.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:2],
        [_pathLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:A2SpaceM],
        [_pathLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-A2SpaceM],
        [_pathLabel.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-A2SpaceS],
    ]];

    [self applyTheme];
    [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(applyTheme)
                                              name:A2ThemeDidChangeNotification
                                            object:nil];
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)setCurrent:(BOOL)current {
    _current = current;
    [self applyTheme];
}

- (void)applyTheme {
    A2ColorScheme *t = A2ThemeManager.shared.scheme;
    self.backgroundColor = self.isCurrent ? t.cSecondaryContainer : t.cSurfaceContainerLow;
    _titleLabel.textColor = self.isCurrent ? t.cOnSecondaryContainer : t.cOnSurface;
    _pathLabel.textColor = self.isCurrent
        ? [t.cOnSecondaryContainer colorWithAlphaComponent:0.75]
        : t.cOnSurfaceVariant;
}

@end

#pragma mark - 版本管理页

@interface A2VersionListViewController () <UIDocumentPickerDelegate>
@property (nonatomic, strong) UIScrollView *pathScroll;
@property (nonatomic, strong) UIStackView *pathStack;
@property (nonatomic, strong) UIScrollView *listScroll;
@property (nonatomic, strong) UIStackView *listStack;
@property (nonatomic, strong) A2TextField *searchField;
@property (nonatomic, strong) NSArray<NSDictionary<NSString *, id> *> *versions;
@property (nonatomic, copy) NSString *filterText;
@property (nonatomic, strong) NSMutableArray<A2VersionRowView *> *rowViews;
@property (nonatomic, weak, nullable) UILabel *emptyTitleLabel;
@property (nonatomic, weak, nullable) UILabel *emptySubtitleLabel;

/// ★插件插入点 ③★ 给一行挂上版本列表徽标（视图由宿主建，行只负责摆位置）。
- (void)applyPluginBadges:(NSArray<A2PluginSlotContribution *> *)entries
                    toRow:(A2VersionRowView *)row;
@end

@implementation A2VersionListViewController

- (void)viewDidLoad {
    // 必须写在 super 之前：基类在 [super viewDidLoad] 里就按它决定建 scroll 还是
    // plain 内容容器。晚设会让 plainContentView 一直是 nil。
    self.usesScrollContent = NO;   // 自己管布局
    [super viewDidLoad];
    self.pageTitle = @"版本管理";
    _rowViews = [NSMutableArray array];
    _filterText = @"";
    _searchField = [self makeSearchField];

    __weak typeof(self) weakSelf = self;
    [self addTrailingButtonWithSymbol:@"plus" action:^{
        __strong typeof(weakSelf) self = weakSelf;
        [self openGameVersionList];
    }];

    [self setupLayout];
    [self buildPathList];

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(refreshEmptyStateTheme)
                                               name:A2ThemeDidChangeNotification
                                             object:nil];
    // 插件启停 / 卸载 / 权限变化后立即重算 hide/pin/gray，不等重启或下次 viewWillAppear。
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(handlePluginContributionsDidChange:)
                                               name:A2PluginContributionsDidChangeNotification
                                             object:nil];
}

- (void)handlePluginContributionsDidChange:(NSNotification *)notification {
    (void)notification;
    // 即使通知来自主线程也延后一拍：避免在 installer 的 dispatch_once 装配中重入。
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        [self reloadVersionList];
    });
}

/// 主题通知常驻，退出时摘掉（与行组件的 dealloc 摘除同理）。
- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

/// 每次回到本页都重刷（设置页改名/删除、安装页装完回来时列表不能是旧的）。
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 目录列表也要重刷：别的页面/别的地方换过目录时左栏不能还停在旧项上。
    [self buildPathList];
    [self reloadVersionList];
}

/// 从 A2VersionManager 读真实数据拼行。
- (void)loadVersions {
    A2VersionManager *mgr = A2VersionManager.shared;
    NSMutableArray<NSDictionary<NSString *, id> *> *out = [NSMutableArray array];
    NSArray<A2PluginVersionFilter *> *filters = [A2PluginContributionHost versionFilters];
    if (filters.count > 0) {
        [A2Log log:@"[A2-PLUGIN-JS] version.filter active count=%lu",
         (unsigned long)filters.count];
    }

    for (A2Version *v in mgr.versions) {
        BOOL hidden = NO;
        BOOL pluginPinned = NO;
        BOOL grayed = NO;
        for (A2PluginVersionFilter *filter in filters) {
            if ([filter hidesVersionName:v.name]) hidden = YES;
            if ([filter pinsVersionName:v.name]) pluginPinned = YES;
            if ([filter graysVersionName:v.name]) grayed = YES;
        }
        if (hidden) {
            [A2Log log:@"[A2-PLUGIN-JS] version.filter hide=%@", v.name];
            continue;
        }
        if (pluginPinned) {
            [A2Log log:@"[A2-PLUGIN-JS] version.filter pin=%@", v.name];
        }
        // meta 文案：加载器 + 生效隔离档位（「仅 Mod」下原版/OptiFine 显示为关闭）。
        // 无效版本直接给原因（缺 json / 缺 jar / 解析失败），比档位更有用。
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        if (v.loaderInfo.length) [parts addObject:v.loaderInfo];
        if (v.isValid) {
            // 隔离矩阵：档位名（自定义档再带项数），一屏能看出这个版本隔离了多少。
            A2IsolationPlan *plan = v.isolationPlan;
            NSString *isolationText = plan.hasAnyIsolation
                ? A2IsolationPresetDisplayName(plan.preset)
                : @"完全共享";
            if (plan.preset == A2IsolationPresetCustom && plan.hasAnyIsolation) {
                isolationText = [NSString stringWithFormat:@"自定义·%lu 项",
                                 (unsigned long)plan.isolatedCategoryCount];
            }
            [parts addObject:[NSString stringWithFormat:@"隔离·%@", isolationText]];
        } else {
            [parts addObject:(v.invalidReason ?: @"文件不完整")];
        }

        [out addObject:@{
            @"name": v.name,
            @"meta": [parts componentsJoinedByString:@" · "],
            @"current": @(mgr.currentVersion == v),
            @"pinned": @(v.isolation.isPinned || pluginPinned),
            @"valid": @(v.isValid && !grayed),
            @"grayed": @(grayed),
            @"model": v,
        }];
    }

    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        BOOL pa = [a[@"pinned"] boolValue];
        BOOL pb = [b[@"pinned"] boolValue];
        if (pa == pb) return NSOrderedSame;
        return pa ? NSOrderedAscending : NSOrderedDescending;
    }];
    _versions = out;
}

- (void)setupLayout {
    // ---- 左侧目录 ----
    _pathScroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _pathScroll.translatesAutoresizingMaskIntoConstraints = NO;
    _pathScroll.showsVerticalScrollIndicator = NO;

    _pathStack = [[UIStackView alloc] initWithFrame:CGRectZero];
    _pathStack.translatesAutoresizingMaskIntoConstraints = NO;
    _pathStack.axis = UILayoutConstraintAxisVertical;
    _pathStack.spacing = A2SpaceS;
    [_pathScroll addSubview:_pathStack];

    // ---- 右侧列表 ----
    _listScroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _listScroll.translatesAutoresizingMaskIntoConstraints = NO;
    _listScroll.showsVerticalScrollIndicator = NO;

    _listStack = [[UIStackView alloc] initWithFrame:CGRectZero];
    _listStack.translatesAutoresizingMaskIntoConstraints = NO;
    _listStack.axis = UILayoutConstraintAxisVertical;
    _listStack.spacing = A2SpaceM;   // 行间距 12
    [_listScroll addSubview:_listStack];

    [self.plainContentView addSubview:_pathScroll];
    [self.plainContentView addSubview:_searchField];
    [self.plainContentView addSubview:_listScroll];

    [NSLayoutConstraint activateConstraints:@[
        // 左侧固定 200
        [_pathScroll.topAnchor constraintEqualToAnchor:self.plainContentView.topAnchor],
        [_pathScroll.bottomAnchor constraintEqualToAnchor:self.plainContentView.bottomAnchor],
        [_pathScroll.leadingAnchor constraintEqualToAnchor:self.plainContentView.leadingAnchor
                                                  constant:A2SpaceM],
        [_pathScroll.widthAnchor constraintEqualToConstant:200],

        [_pathStack.topAnchor constraintEqualToAnchor:_pathScroll.topAnchor],
        [_pathStack.bottomAnchor constraintEqualToAnchor:_pathScroll.bottomAnchor],
        [_pathStack.leadingAnchor constraintEqualToAnchor:_pathScroll.leadingAnchor],
        [_pathStack.trailingAnchor constraintEqualToAnchor:_pathScroll.trailingAnchor],
        [_pathStack.widthAnchor constraintEqualToAnchor:_pathScroll.widthAnchor],

        // 搜索框（固定右上，不随列表滚动）
        [_searchField.topAnchor constraintEqualToAnchor:self.plainContentView.topAnchor],
        [_searchField.leadingAnchor constraintEqualToAnchor:_pathScroll.trailingAnchor
                                                   constant:A2SpaceM],
        [_searchField.trailingAnchor constraintEqualToAnchor:self.plainContentView.trailingAnchor
                                                    constant:-A2SpaceL],

        // 右侧列表（顶端留给搜索框）
        [_listScroll.topAnchor constraintEqualToAnchor:_searchField.bottomAnchor
                                             constant:A2SpaceM],
        [_listScroll.bottomAnchor constraintEqualToAnchor:self.plainContentView.bottomAnchor],
        [_listScroll.leadingAnchor constraintEqualToAnchor:_pathScroll.trailingAnchor
                                                  constant:A2SpaceM],
        [_listScroll.trailingAnchor constraintEqualToAnchor:self.plainContentView.trailingAnchor
                                                   constant:-A2SpaceL],

        [_listStack.topAnchor constraintEqualToAnchor:_listScroll.topAnchor],
        [_listStack.bottomAnchor constraintEqualToAnchor:_listScroll.bottomAnchor],
        [_listStack.leadingAnchor constraintEqualToAnchor:_listScroll.leadingAnchor],
        [_listStack.trailingAnchor constraintEqualToAnchor:_listScroll.trailingAnchor],
        [_listStack.widthAnchor constraintEqualToAnchor:_listScroll.widthAnchor],
    ]];
}

/// 搜索框只创建装配，加屏与约束在 setupLayout（它依赖左侧栏定宽）。
- (A2TextField *)makeSearchField {
    A2TextField *field = [[A2TextField alloc] initWithLabel:@"搜索版本"];
    field.translatesAutoresizingMaskIntoConstraints = NO;
    __weak typeof(self) weakSelf = self;
    field.onTextChange = ^(NSString *text) {
        __strong typeof(weakSelf) self = weakSelf;
        self.filterText = text ?: @"";
        [self reloadVersionList];
    };
    field.onReturn = ^{
        __strong typeof(weakSelf) self = weakSelf;
        [self.view endEditing:YES];
    };
    return field;
}

/// 左栏：当前游戏目录 + 已添加过的其它目录 + 「添加游戏目录」。
/// 原先只显示一条长路径且 `userInteractionEnabled = NO`（批注：不支持添加/切换游戏目录）。
- (void)buildPathList {
    for (UIView *v in [_pathStack.arrangedSubviews copy]) {
        [_pathStack removeArrangedSubview:v];
        [v removeFromSuperview];
    }

    NSString *current = [A2VersionManager.shared.gameHome stringByResolvingSymlinksInPath];

    // 当前目录如果已经不存在（旧 App 容器 UUID / 用户删了），自动回到主目录。
    if (current.length > 0 && ![A2GameDirCatalog isUsableGameDirectory:current]) {
        NSString *root = [A2GameDirCatalog rootDirectory];
        if ([A2GameDirCatalog isUsableGameDirectory:root]) {
            [A2GameDirCatalog switchToGameDirectory:root error:nil];
            current = A2VersionManager.shared.gameHome;
        }
    }

    // 当前目录一定在列表里；其余来自设置里记的「已添加目录」（去重、当前在前）。
    // prunedGameHomes 会剔除旧容器 UUID / 已删除的目录，避免出现点进去就报不存在。
    NSMutableArray<NSString *> *homes = [NSMutableArray array];
    if (current.length) [homes addObject:current];
    for (NSString *path in [A2GameDirCatalog prunedGameHomes]) {
        if (![homes containsObject:path]) [homes addObject:path];
    }

    for (NSString *path in homes) {
        // 标题用目录名（如 minecraft），完整路径作副标题 —— 不再让长路径当标题。
        NSString *name = path.lastPathComponent.length ? path.lastPathComponent : path;
        A2GamePathRow *row = [[A2GamePathRow alloc] initWithTitle:name path:path];
        row.current = [path isEqualToString:current];
        [row addTarget:self
                action:@selector(gamePathRowTapped:)
      forControlEvents:UIControlEventTouchUpInside];
        UILongPressGestureRecognizer *longPress =
            [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                         action:@selector(pathRowLongPressed:)];
        [row addGestureRecognizer:longPress];

        BOOL isDir = NO;
        if (![NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir] || !isDir) {
            row.pathLabel.text = [path stringByAppendingString:@"（不存在，长按移除）"];
        }
        [_pathStack addArrangedSubview:row];
    }

    A2GamePathRow *addRow = [[A2GamePathRow alloc] initWithTitle:@"添加已有游戏目录"
                                                           path:@"从「文件」中选择一个文件夹"];
    addRow.current = NO;
    [addRow addTarget:self
               action:@selector(presentGameDirectoryPicker)
     forControlEvents:UIControlEventTouchUpInside];
    [_pathStack addArrangedSubview:addRow];

    // ★自动新建★：在 Documents/minecraft 下建一个新的游戏根，不需要文件选择器；
    // 之前的目录仍保留在列表里，切回去就能看到它的实例。
    A2GamePathRow *createRow = [[A2GamePathRow alloc] initWithTitle:@"新建游戏文件夹"
                                                              path:@"自动在 Documents/minecraft 下创建"];
    createRow.current = NO;
    [createRow addTarget:self
                  action:@selector(createAndSwitchGameDirectory)
        forControlEvents:UIControlEventTouchUpInside];
    [_pathStack addArrangedSubview:createRow];

    // 撑起剩余空间
    UIView *filler = [[UIView alloc] initWithFrame:CGRectZero];
    filler.translatesAutoresizingMaskIntoConstraints = NO;
    [filler setContentHuggingPriority:1 forAxis:UILayoutConstraintAxisVertical];
    [_pathStack addArrangedSubview:filler];
}

#pragma mark - 游戏目录切换 / 添加

- (void)gamePathRowTapped:(A2GamePathRow *)row {
    NSString *path = row.path;
    if (path.length == 0 || row.isCurrent) return;

    BOOL isDir = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir] || !isDir) {
        [A2Toast show:@"这个目录已经不存在；长按该行可移除" inView:self.view];
        return;
    }

    NSError *error = nil;
    // 外部目录切回来时用它自己的书签恢复访问权；沙盒内目录没有书签，传 nil。
    NSData *bookmark = [A2Settings.shared bookmarkForGameHome:path];
    if (![A2GamePath setGameHome:path bookmark:bookmark error:&error]) {
        [A2Toast show:(error.localizedDescription ?: @"无法切换到该目录") inView:self.view];
        return;
    }
    [A2VersionManager.shared setGameHome:A2GamePath.defaultGameHome];
    [self buildPathList];
    [self reloadVersionList];
    [A2Log log:@"version-list: 切换游戏目录 %@", path];
    [A2Toast show:[NSString stringWithFormat:@"已切换到 %@", A2GamePath.gameHomeDisplayName]
           inView:self.view];
}

- (void)createAndSwitchGameDirectory {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *root = [A2GameDirCatalog rootDirectory];
    NSString *base = @"新的游戏文件夹";
    NSString *name = base;
    NSInteger suffix = 2;
    while ([fm fileExistsAtPath:[root stringByAppendingPathComponent:name]]) {
        name = [base stringByAppendingFormat:@" %ld", (long)suffix++];
    }

    NSError *error = nil;
    NSString *path = [A2GameDirCatalog createGameDirectoryNamed:name error:&error];
    if (path.length == 0) {
        [A2Toast show:(error.localizedDescription ?: @"新建游戏文件夹失败") inView:self.view];
        return;
    }
    if (![A2GameDirCatalog switchToGameDirectory:path error:&error]) {
        [A2Toast show:(error.localizedDescription ?: @"切换到新文件夹失败") inView:self.view];
        return;
    }
    [self buildPathList];
    [self reloadVersionList];
    [A2Log log:@"version-list: 自动新建并切换游戏目录 %@", path];
    [A2Toast show:[NSString stringWithFormat:@"已新建并切换到 %@", name] inView:self.view];
}

- (void)pathRowLongPressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    A2GamePathRow *row = (A2GamePathRow *)gesture.view;
    if (![row isKindOfClass:A2GamePathRow.class] || row.path.length == 0) return;

    A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:row.titleLabel.text ?: @"游戏目录"
                                                 message:row.path];
    [sheet addOptionWithTitle:@"从列表移除"
                     selected:NO
                  destructive:NO
                      handler:^{
        [self removeGameDirectory:row.path];
    }];
    [sheet addOptionWithTitle:@"删除文件夹及内容"
                     selected:NO
                  destructive:YES
                      handler:^{
        [self confirmDeleteGameDirectory:row.path];
    }];
    [sheet presentFrom:self];
}

- (void)removeGameDirectory:(NSString *)path {
    NSString *root = [A2GameDirCatalog rootDirectory];
    if ([path isEqualToString:root]) {
        [A2Toast show:@"主游戏文件夹不能移除" inView:self.view];
        return;
    }

    if ([A2VersionManager.shared.gameHome isEqualToString:path]) {
        NSError *switchError = nil;
        if (![A2GameDirCatalog switchToGameDirectory:root error:&switchError]) {
            [A2Toast show:(switchError.localizedDescription ?: @"切回主目录失败") inView:self.view];
            return;
        }
    }

    NSMutableArray<NSString *> *homes = [A2Settings.shared.gameHomes mutableCopy];
    [homes removeObject:path];
    A2Settings.shared.gameHomes = homes;
    [A2Settings.shared setBookmark:nil forGameHome:path];
    [self buildPathList];
    [self reloadVersionList];
    [A2Log log:@"version-list: 从列表移除游戏目录 %@", path];
    [A2Toast show:[NSString stringWithFormat:@"已移除 %@", path.lastPathComponent] inView:self.view];
}

- (void)confirmDeleteGameDirectory:(NSString *)path {
    NSString *root = [A2GameDirCatalog rootDirectory];
    if ([path isEqualToString:root]) {
        [A2Toast show:@"主游戏文件夹不能删除" inView:self.view];
        return;
    }

    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"删除文件夹？"
                                            message:[NSString stringWithFormat:
                                                     @"会连同里面的 versions / mods / saves 一起删除：\n%@", path]
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"删除"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *a) {
        [self deleteGameDirectory:path];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)deleteGameDirectory:(NSString *)path {
    NSString *root = [A2GameDirCatalog rootDirectory];
    if ([A2VersionManager.shared.gameHome isEqualToString:path]) {
        NSError *switchError = nil;
        if (![A2GameDirCatalog switchToGameDirectory:root error:&switchError]) {
            [A2Toast show:(switchError.localizedDescription ?: @"切回主目录失败") inView:self.view];
            return;
        }
    }

    NSError *error = nil;
    if (![NSFileManager.defaultManager removeItemAtPath:path error:&error]) {
        [A2Toast show:[NSString stringWithFormat:@"删除失败：%@",
                       error.localizedDescription ?: @"未知错误"] inView:self.view];
        return;
    }

    NSMutableArray<NSString *> *homes = [A2Settings.shared.gameHomes mutableCopy];
    [homes removeObject:path];
    A2Settings.shared.gameHomes = homes;
    [A2Settings.shared setBookmark:nil forGameHome:path];
    [self buildPathList];
    [self reloadVersionList];
    [A2Log log:@"version-list: 删除游戏目录及内容 %@", path];
    [A2Toast show:[NSString stringWithFormat:@"已删除 %@", path.lastPathComponent] inView:self.view];
}

- (void)presentGameDirectoryPicker {
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeFolder]
                                                                  asCopy:NO];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

#pragma mark - UIDocumentPickerDelegate

- (void)documentPicker:(UIDocumentPickerViewController *)controller
 didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;

    // 沙盒外的目录要安全作用域：先取访问权，再存书签供下次启动恢复。
    BOOL scoped = [url startAccessingSecurityScopedResource];
    BOOL insideSandbox = [url.path hasPrefix:NSHomeDirectory()];

    NSData *bookmark = nil;
    if (!insideSandbox) {
        NSError *bookmarkError = nil;
        // 选项 0：iOS 上不支持 NSURLBookmarkCreationWithSecurityScope（那是 macOS 专用），
        // 文档选择器给的 URL 本身带安全作用域，直接存书签即可。
        bookmark = [url bookmarkDataWithOptions:0
                 includingResourceValuesForKeys:nil
                                  relativeToURL:nil
                                          error:&bookmarkError];
        if (!bookmark) {
            if (scoped) [url stopAccessingSecurityScopedResource];
            [A2Toast show:[NSString stringWithFormat:@"无法记住该目录：%@",
                           bookmarkError.localizedDescription ?: @"书签创建失败"]
                   inView:self.view];
            return;
        }
    }

    NSError *error = nil;
    if (![A2GamePath setGameHome:url.path bookmark:bookmark error:&error]) {
        if (scoped) [url stopAccessingSecurityScopedResource];
        [A2Toast show:(error.localizedDescription ?: @"无法使用该目录") inView:self.view];
        return;
    }

    [A2VersionManager.shared setGameHome:A2GamePath.defaultGameHome];
    [self buildPathList];
    [self reloadVersionList];
    [A2Log log:@"version-list: 添加游戏目录 %@（沙盒内=%@ 书签=%@）",
           url.path, insideSandbox ? @"是" : @"否", bookmark ? @"有" : @"无"];
    [A2Toast show:[NSString stringWithFormat:@"已添加并切换到 %@", url.path.lastPathComponent]
           inView:self.view];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    [A2Log log:@"version-list: 取消选择游戏目录"];
}

- (void)buildVersionList {
    if (_versions.count == 0) {
        [self buildEmptyState];
        return;
    }
    NSArray<NSDictionary<NSString *, id> *> *visible = [self filteredVersions];
    if (visible.count == 0) {
        [self buildNoMatchState];
        return;
    }

    // ★插件插入点 ③★ 一次取齐（判据行只记一行），再逐行建视图 —— 同一个视图不能挂到两行上。
    NSArray<A2PluginSlotContribution *> *badgeEntries =
        [A2PluginContributionHost entriesForSlot:@"versions.list.badge"];

    for (NSDictionary<NSString *, id> *v in visible) {
        A2VersionRowView *row = [[A2VersionRowView alloc] initWithVersionName:v[@"name"]
                                                                        meta:v[@"meta"]];
        row.current = [v[@"current"] boolValue];
        row.pinned = [v[@"pinned"] boolValue];
        row.valid = [v[@"valid"] boolValue];
        [self applyPluginBadges:badgeEntries toRow:row];

        __weak typeof(self) weakSelf = self;
        __weak A2VersionRowView *weakRow = row;
        NSString *name = v[@"name"];
        NSString *meta = v[@"meta"];

        row.onSelect = ^{
            __strong typeof(weakSelf) self = weakSelf;
            [self selectVersion:weakRow];
        };
        A2Version *model = v[@"model"];
        row.onPin = ^{
            __strong typeof(weakSelf) self = weakSelf;
            BOOL newValue = !weakRow.isPinned;

            // 落盘失败时回滚，行状态不动（applyPinnedAndSave 内已恢复 model）。
            if (![model applyPinnedAndSave:newValue]) {
                [A2Toast show:@"置顶保存失败" inView:self.view];
                return;
            }
            weakRow.pinned = newValue;

            [A2Toast show:(newValue ? @"已置顶" : @"已取消置顶") inView:self.view];
        };
        row.onSettings = ^{
            __strong typeof(weakSelf) self = weakSelf;
            A2VersionSettingsViewController *vc =
                [[A2VersionSettingsViewController alloc] initWithVersionName:name];
            [self.navigationController pushViewController:vc animated:YES];
        };
        row.onMore = ^{
            __strong typeof(weakSelf) self = weakSelf;
            [self showMoreMenuForVersion:model meta:meta fromView:weakRow];
        };

        [_rowViews addObject:row];
        [_listStack addArrangedSubview:row];
        [NSLayoutConstraint activateConstraints:@[
            [row.leadingAnchor constraintEqualToAnchor:_listStack.leadingAnchor],
            [row.trailingAnchor constraintEqualToAnchor:_listStack.trailingAnchor],
        ]];
    }
}

/// 版本列表徽标（插入点 ③，`PLUGIN-COMPAT` 2.2 的 `versions.list.badge`）。
///
/// P2 的贡献是**静态声明、没有 binding**：生效的徽标对每一行相同。
/// 「只有某个版本才显示」要靠 v3 的绑定模型，P2 宿主不假装支持。
- (void)applyPluginBadges:(NSArray<A2PluginSlotContribution *> *)entries
                    toRow:(A2VersionRowView *)row {
    if (entries.count == 0 || row == nil) return;

    NSMutableArray<UIView *> *views = [NSMutableArray arrayWithCapacity:entries.count];
    for (A2PluginSlotContribution *entry in entries) {
        UIView *badge = [A2PluginContributionHost badgeForEntry:entry onDarkSurface:NO];
        if (badge != nil) [views addObject:badge];
    }
    [row applyBadgeViews:views];      // 空数组 = 行自己把徽标栈藏起来，视觉不变
}

/// 空列表：给一句话 + 一个真入口，不留白屏。
- (void)buildEmptyState {
    A2GlassCard *card = [[A2GlassCard alloc] initWithFrame:CGRectZero];
    card.cornerRadius = A2RadiusM;
    card.elevation = A2CardElevationLow;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectZero];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.font = [A2Typography titleCard];
    title.textAlignment = NSTextAlignmentCenter;
    title.text = @"还没有安装任何版本";

    UILabel *subtitle = [[UILabel alloc] initWithFrame:CGRectZero];
    subtitle.translatesAutoresizingMaskIntoConstraints = NO;
    subtitle.font = [A2Typography subtitleCard];
    subtitle.textAlignment = NSTextAlignmentCenter;
    subtitle.numberOfLines = 0;
    subtitle.text = @"点下方按钮安装第一个版本";

    A2PrimaryButton *installBtn = [[A2PrimaryButton alloc] initWithTitle:@"安装新版本"
                                                                   style:A2ButtonStylePrimary];
    installBtn.minHeight = 44;
    [installBtn addTarget:self action:@selector(openGameVersionList) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[title, subtitle, installBtn]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = A2SpaceM;
    stack.alignment = UIStackViewAlignmentFill;

    [card.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:card.contentView.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:card.contentView.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:card.contentView.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:card.contentView.trailingAnchor],
    ]];

    [_listStack addArrangedSubview:card];
    [NSLayoutConstraint activateConstraints:@[
        [card.leadingAnchor constraintEqualToAnchor:_listStack.leadingAnchor],
        [card.trailingAnchor constraintEqualToAnchor:_listStack.trailingAnchor],
    ]];

    _emptyTitleLabel = title;
    _emptySubtitleLabel = subtitle;
    [self refreshEmptyStateTheme];
}

/// 空态文案跟主题走（注册一次，常驻观察；标签重建后刷新一次即可）。
- (void)refreshEmptyStateTheme {
    A2ColorScheme *t = A2ThemeManager.shared.scheme;
    _emptyTitleLabel.textColor = t.cOnSurface;
    _emptySubtitleLabel.textColor = t.cOnSurfaceVariant;
}
/// 关键字过滤（大小写不敏感，空关键字即全部）。行与选中共用同一份可见集。
- (NSArray<NSDictionary<NSString *, id> *> *)filteredVersions {
    if (_filterText.length == 0) return _versions;
    NSMutableArray<NSDictionary<NSString *, id> *> *out = [NSMutableArray array];
    for (NSDictionary<NSString *, id> *v in _versions) {
        NSString *name = v[@"name"];
        if ([name rangeOfString:_filterText options:NSCaseInsensitiveSearch].location != NSNotFound) {
            [out addObject:v];
        }
    }
    return out;
}

/// 有版本但关键字无命中：纯提示行，不复用空态卡（那张卡带安装按钮，语义不对）。
- (void)buildNoMatchState {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.font = [A2Typography subtitleCard];
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 0;
    label.text = [NSString stringWithFormat:@"没有匹配“%@”的版本", _filterText];
    [_listStack addArrangedSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:_listStack.leadingAnchor],
        [label.trailingAnchor constraintEqualToAnchor:_listStack.trailingAnchor],
    ]];
    [self refreshNoMatchTheme:label];
}

/// 无命中提示跟主题走（只在构建时取一次，随列表重建刷新）。
- (void)refreshNoMatchTheme:(UILabel *)label {
    label.textColor = A2ThemeManager.shared.scheme.cOnSurfaceVariant;
}
/// 切换当前版本。
/// 无效版本不允许选中（缺 jar 或 json 的版本启动必然失败）。
/// 点选只“切当前”，不是打开实例：`onBeforeOpen` 由主页真正启动入口调用。
- (void)selectVersion:(A2VersionRowView *)selected {
    NSArray<NSDictionary<NSString *, id> *> *visible = [self filteredVersions];
    NSInteger index = [_rowViews indexOfObject:selected];
    if (index == NSNotFound || index >= (NSInteger)visible.count) return;
    if ([visible[index][@"grayed"] boolValue]) {
        [A2Toast show:@"该版本已被插件过滤为不可启动" inView:self.view];
        return;
    }

    A2Version *model = visible[index][@"model"];
    if (!model.isValid) {
        [A2Toast show:[NSString stringWithFormat:@"无法选择：%@",
                       model.invalidReason ?: @"版本文件不完整"] inView:self.view];
        return;
    }
    if (![A2VersionManager.shared selectCurrentVersion:model]) return;

    for (A2VersionRowView *r in _rowViews) {
        r.current = (r == selected);
    }
    [A2Toast show:[NSString stringWithFormat:@"已切换到 %@", model.name] inView:self.view];
}

/// 改名/复制/删除后重建列表（管理器内部已 reload，这里只重刷 UI）。
- (void)reloadVersionList {
    for (UIView *v in _listStack.arrangedSubviews) {
        [v removeFromSuperview];
    }
    [_rowViews removeAllObjects];
    _emptyTitleLabel = nil;
    _emptySubtitleLabel = nil;
    [self loadVersions];
    [self buildVersionList];
}

- (void)showMoreMenuForVersion:(A2Version *)version meta:(NSString *)meta fromView:(UIView *)source {
    (void)source;   // MD3 选项弹窗居中自绘，不再需要 popover 锚点
    A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:version.name message:meta];
    __weak typeof(self) weakSelf = self;
    [sheet addOptionWithTitle:@"重命名" selected:NO destructive:NO handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        [self showRenameDialogForVersion:version];
    }];
    [sheet addOptionWithTitle:@"复制" selected:NO destructive:NO handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        [self showCopyDialogForVersion:version fromView:nil];
    }];
    // 导出整合包 —— 把整个版本打包分享给别人（对齐上游新增功能；
    // 弹窗仍走 A2OptionSheet，二级界面不使用系统 UIAlertController）
    [sheet addOptionWithTitle:@"导出为整合包" selected:NO destructive:NO handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;

        A2VersionExportViewController *vc =
            [[A2VersionExportViewController alloc] initWithVersionName:version.name
                                                            versionPath:version.versionPath];
        [self.navigationController pushViewController:vc animated:YES];
    }];
    [sheet addOptionWithTitle:@"删除" selected:NO destructive:YES handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        [self showDeleteConfirmForVersion:version];
    }];
    [sheet presentFrom:self];
}

/// 重命名弹窗：非法名由管理器校验，这里只透出错误文案。
- (void)showRenameDialogForVersion:(A2Version *)version {
    __weak typeof(self) weakSelf = self;
    [A2InputDialog presentFrom:self
                        title:@"重命名版本"
                        label:@"新版本名"
                  initialText:version.name
                     onFinish:^(BOOL committed, NSString *text) {
        if (!committed) return;
        __strong typeof(weakSelf) self = weakSelf;
        NSError *err = nil;
        if ([A2VersionManager.shared renameVersion:version to:text error:&err]) {
            [self reloadVersionList];
            [A2Toast show:@"已重命名" inView:self.view];
        } else {
            [A2Toast show:(err.localizedDescription ?: @"重命名失败") inView:self.view];
        }
    }];
}

/// 复制：先选粒度（无输入框的 sheet，锚在行上防 iPad 崩），再输新名，两步都合规。
- (void)showCopyDialogForVersion:(A2Version *)version fromView:(UIView *)source {
    (void)source;   // MD3 选项弹窗居中自绘，不再需要 popover 锚点
    __weak typeof(self) weakSelf = self;
    A2OptionSheet *sheet =
        [A2OptionSheet sheetWithTitle:@"复制版本"
                              message:@"仅版本文件只拷 json 与 jar；全部文件连存档模组一起拷"];
    [sheet addOptionWithTitle:@"仅版本文件" selected:NO destructive:NO handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        [self requestCopyNameForVersion:version mode:A2VersionCopyModeMinimal];
    }];
    [sheet addOptionWithTitle:@"全部文件" selected:NO destructive:NO handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        [self requestCopyNameForVersion:version mode:A2VersionCopyModeFull];
    }];
    [sheet presentFrom:self];
}

/// 复制第二步：输新名并执行（粒度由上一步定，不用开关传）。
- (void)requestCopyNameForVersion:(A2Version *)version mode:(A2VersionCopyMode)mode {
    __weak typeof(self) weakSelf = self;
    [A2InputDialog presentFrom:self
                        title:@"复制版本"
                        label:@"新版本名"
                  initialText:[version.name stringByAppendingString:@" 副本"]
                     onFinish:^(BOOL committed, NSString *text) {
        if (!committed) return;
        __strong typeof(weakSelf) self = weakSelf;
        NSError *err = nil;
        if (mode == A2VersionCopyModeFull) {
            [A2VersionManager.shared copyVersionFully:version to:text error:&err];
        } else {
            [A2VersionManager.shared copyVersionMinimal:version to:text error:&err];
        }
        [self completeCopyWithError:err];
    }];
}

/// 复制收尾：成功重刷列表，失败透出原因（Cocoa 的 error 惯例，nil 即成功）。
- (void)completeCopyWithError:(nullable NSError *)error {
    if (!error) {
        [self reloadVersionList];
        [A2Toast show:@"已复制" inView:self.view];
    } else {
        [A2Toast show:(error.localizedDescription ?: @"复制失败") inView:self.view];
    }
}

/// 删除二次确认：版本目录含用户存档模组，不可撤销。
- (void)showDeleteConfirmForVersion:(A2Version *)version {
    __weak typeof(self) weakSelf = self;
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"删除版本"
                                            message:[NSString stringWithFormat:
                @"将删除 %@ 及其所有文件，不可撤销。", version.name]
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive
                                           handler:^(UIAlertAction *a) {
        __strong typeof(weakSelf) self = weakSelf;
        NSError *err = nil;
        if ([A2VersionManager.shared deleteVersion:version error:&err]) {
            [self reloadVersionList];
            [A2Toast show:@"已删除" inView:self.view];
        } else {
            [A2Toast show:(err.localizedDescription ?: @"删除失败") inView:self.view];
        }
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - 安装入口

/// 进游戏版本选版页挑版安装（清单里选，不手输版本号）。
- (void)openGameVersionList {
    A2GameVersionListViewController *vc = [[A2GameVersionListViewController alloc] init];
    [self.navigationController pushViewController:vc animated:YES];
}

@end
