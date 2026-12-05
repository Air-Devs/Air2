//
//  A2LauncherViewController.m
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
//  主界面装配。布局细节委托给各卡片，本文件只负责：
//    1. 三区骨架与约束
//    2. 顶栏
//    3. 入场动画编排
//    4. 转发导航动作
//

#import "A2LauncherViewController.h"
#import "A2SlidePresentationAnimator.h"
#import "A2LaunchSession.h"
#import "A2LaunchTapGate.h"      // P4：守卫/启动 tap 串行化，避免 RunLoop 重入
#import "A2LauncherRelaunch.h"   // 进程内 JVM 只能建一次：再启动前自动重启
#import "A2ThemeManager.h"
#import "A2Metrics.h"
#import "A2Typography.h"
#import "A2Icon.h"
#import "A2GlassCard.h"
#import "A2BackgroundView.h"
#import "A2VersionCard.h"
#import "A2Toast.h"
#import "A2NavigationController.h"
#import "A2VersionManager.h"
#import "A2VersionIsolation.h"   // A2GamePath：主界面展示当前游戏目录名
#import "A2AccountManager.h"
#import "A2Account.h"
#import "A2VersionSettingsViewController.h"
#import "A2PrimaryButton.h"
#import "A2Log.h"                 // [A2-LAUNCH] tap / 看门狗 判据行（与 [A2-CHAIN] 同一出口）
#import "A2SkinHeadView.h"

#import "A2AccountViewController.h"
#import "A2MultiplayerViewController.h"
#import "A2Multiplayer.h"
#import "A2SettingsViewController.h"
#import "A2VersionListViewController.h"
#import "A2DownloadViewController.h"

#import "A2PluginContributionHost.h"   // ★插件 P2 接线★ 主页三处插入点（① ② ⑥）
#import "A2PluginJSRuntimeHost.h"      // P4：真正启动前跑 instance.guard onBeforeOpen
#import "A2PluginNativePageViewController.h"   // ★v3.1★ home.page 入口 + 多页返回栈
#import "A2SettingsSection.h"          // ⑥ home.section 与设置页同一种「整块分区」

// ★主页网格★ 开关 = home.ui.gridEnabled（默认 YES，见 A2HomeStore）。
// 关闭时下面这几个模块只会被读一次设置，不建任何视图 ⇒ 经典三区行为不变。
#import "A2HomeGridView.h"                   // 卡片区（滚动 + 排布 + 拖拽）
#import "A2HomeStore.h"                      // 布局读写 + 网格开关（A2Settings 托管）
#import "A2HomeRuntime.h"                    // 卡片引用 → 真实版本（软失败，不删卡）
#import "A2HomeWidgetPickerViewController.h" // didRequestAddCard 的下钻面板
#import "A2Settings.h"                       // 监听 A2SettingsDidChangeNotification 热应用
#import "A2OptionSheet.h"                    // 卡片菜单 / 主页菜单（M3 选项面板）
#import "A2InputDialog.h"                    // 新建 / 重命名方案、问候文案
#import "A2HomeLayout.h"   // 显式依赖：用到该头文件里的类型（原来靠传递引入）
#import "A2PluginContribution.h"   // 显式依赖：用到该头文件里的类型（原来靠传递引入）
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>   // 导入布局只收 JSON


@interface A2LauncherViewController () <A2HomeGridViewDelegate, UIDocumentPickerDelegate>
/// ★最近一次被点的卡片（Zoom 转场的起始视图）★
@property (nonatomic, weak) UIView *lastTapSourceView;
/// ★实际按下位置（窗口坐标）★ Zoom 转场用它当圆心
@property (nonatomic, assign) CGPoint lastTapWindowPoint;
@property (nonatomic, assign) BOOL lastTapPointValid;

@property (nonatomic, strong) A2BackgroundView *backgroundView;
@property (nonatomic, strong) UIView *topBar;
@property (nonatomic, strong) UILabel *appNameLabel;
@property (nonatomic, strong) UIStackView *topTrailingStack;
/// 顶栏只剩「插件 toolbar action」时才有 52pt；没有标题/主页动作时折成 8pt 呼吸。
@property (nonatomic, strong, nullable) NSLayoutConstraint *topBarHeightConstraint;

/// 右侧操作栏
@property (nonatomic, strong) UIView *panelContainer;
@property (nonatomic, strong) UIStackView *panelStack;

/// 账户条
@property (nonatomic, strong) A2GlassCard *accountCard;
@property (nonatomic, strong) A2SkinHeadView *avatarView;
@property (nonatomic, strong) UILabel *accountNameLabel;
@property (nonatomic, strong) UILabel *accountTypeLabel;

/// 版本卡（右栏主体）
@property (nonatomic, strong) A2GlassCard *versionCard;
@property (nonatomic, strong) UILabel *versionNameLabel;
@property (nonatomic, strong) UILabel *versionMetaLabel;
@property (nonatomic, strong) A2PrimaryButton *launchButton;
/// P4：启动 tap 的串行状态（guard 评估期间 / 启动链进行中忽略重复点击）。
@property (nonatomic, strong) A2LaunchTapGate *launchTapGate;

/// 最近游玩

/// 主卡（单卡三段式：账户 / 版本 / 启动）
@property (nonatomic, strong) A2GlassCard *mainCard;
@property (nonatomic, strong) UIStackView *mainStack;
@property (nonatomic, strong) UIView *accountSection;
@property (nonatomic, strong) UIControl *versionSection;

@property (nonatomic, strong) UILabel *plusLabel;
@property (nonatomic, strong) UIImageView *versionIcon;
@property (nonatomic, strong) UIButton *versionGear;
@property (nonatomic, assign) BOOL didSetupConstraints;
@property (nonatomic, assign) BOOL didPlayEntrance;

#pragma mark 插件插入点（P2）
/// 已插入的插件视图（① ② ⑥ 共用一份清单）：重画前先按它撤掉，避免反复进出主页叠出两份。
@property (nonatomic, strong) NSMutableArray<UIView *> *pluginInsertedViews;
/// 撤掉旧插入点并按当前注册表重画（幂等）。调用点：viewDidLoad / viewWillAppear。
- (void)reloadPluginInsertions;
/// ① home.toolbar.action：往 `_topTrailingStack` 尾部追加按钮（未装插件时一条不加）。
- (void)installPluginToolbarActions;
/// v3.1 home.page：主页顶栏一个聚合入口（只有一个页面时直接打开）。
- (void)installPluginHomePagesEntry;
- (void)openPluginHomePage:(A2PluginPageDescriptor *)page fromView:(UIView *)sourceView;
/// ② home.card.badge：主卡右上角徽标（叠加在 contentView 上，不进主栈）。
- (void)installCardBadges;
/// ⑥ home.section：卡片区下方追加插件分区（一个插件一张卡）。
- (void)installHomeSections;
/// 插件动作的点击处理：P2 没有动作运行时，只能如实说明（不假装执行）。
- (void)handlePluginAction:(A2PluginSlotContribution *)entry;

#pragma mark 主页网格（home.ui.gridEnabled 默认 YES）
/// 网格模式的内容区（左侧 70%）。★开关 OFF 时恒为 nil★ —— 经典三区的层级与约束一条都没动过。
@property (nonatomic, strong, nullable) UIView *homeContentContainer;
/// 内容区的垂直栈：网格 → 插件分区（home.section 在网格模式下的落点）。
@property (nonatomic, strong, nullable) UIStackView *homeContentStack;
@property (nonatomic, strong, nullable) A2HomeGridView *homeGridView;
@property (nonatomic, strong, nullable) UIButton *homeEditButton;
@property (nonatomic, strong, nullable) UIButton *homeAddButton;
/// 主页「更多」：布局模式 / 方案 / 导入导出 / 恢复默认。与编辑 / 加卡一起放账户卡左侧动作网格。
@property (nonatomic, strong, nullable) UIButton *homeMoreButton;
/// 当前生效的布局文档（`A2HomeStore` 读出来那一篇；写回也走它，不自建存储）。
@property (nonatomic, strong, nullable) A2HomeDocument *homeDocument;
/// 内容区自身的约束（拆网格时先停用，避免约束指向已移除的视图）。
@property (nonatomic, strong, nullable) NSMutableArray<NSLayoutConstraint *> *homeContentConstraints;

/// 按开关建 / 拆网格内容区（幂等）。调用点：viewDidLoad / viewWillAppear / handleHomeSettingsChanged:。
- (void)refreshHomeGridMode;
/// 网格关闭时隐藏账户卡左侧的编辑 / 加卡 / 更多；网格开启时恢复。
- (void)updateAccountActionButtons;
/// 编辑按钮在「编辑 ↔ 完成」之间换图标。
- (void)updateHomeEditButtonAppearance;
/// 顶栏只有插件 toolbar.action 时显示，否则折成 8pt 呼吸。
- (void)updateTopBarVisibility;
/// 只建（已建则直接返回）：内容区 + A2HomeGridView + 从 A2HomeStore 读方案；编辑/加卡/更多在账户卡。
- (void)buildHomeGridContent;
/// 只拆（未建则直接返回）：先 flush 未落盘的改动，再撤视图与约束。
- (void)teardownHomeGridContent;
/// 编辑 / 完成（网格的拖拽与卡片 ⋯ 菜单只在编辑态可达）。
- (void)toggleHomeGridEditing;
/// 用当前 `_homeDocument.activeProfile` 重画网格 + 横幅 + 判据行。
- (void)refreshHomeGrid;
/// ＋ 卡片：下钻 A2HomeWidgetPickerViewController（加完即 reload + 走合并窗口落盘）。
- (void)presentHomeCardPicker;
/// 加卡 / 换目标共用一个 picker；`cardID` 非空时替换该卡的内容，保留 id/尺寸/坐标。
- (void)presentHomePickerWithReplacingCardID:(nullable NSString *)cardID;
- (void)acceptPickedCard:(A2HomeCard *)card replacing:(nullable NSString *)replacingCardID;
/// 编辑态点卡片 ⋯：尺寸 / 更换目标 / 最近条数 / 编辑自定义卡 / 问候文案 / 移除。
- (void)presentCardMenuForCardID:(NSString *)cardID;
- (void)presentCardAppearanceMenuForCardID:(NSString *)cardID;
- (void)changeSizeOfCardID:(NSString *)cardID to:(A2HomeCardSize)size;
- (void)changeCornerRadiusOfCardID:(NSString *)cardID to:(CGFloat)radius;
- (void)changeOpacityOfCardID:(NSString *)cardID to:(CGFloat)opacity;
- (void)changeFontDesignOfCardID:(NSString *)cardID to:(NSString *)design;
- (void)changeFontScaleOfCardID:(NSString *)cardID to:(CGFloat)scale;
- (void)changeRecentLimitOfCardID:(NSString *)cardID to:(NSInteger)limit;
- (void)editGreetingTextForCardID:(NSString *)cardID;
- (void)confirmRemoveCardID:(NSString *)cardID;
- (void)removeCardID:(NSString *)cardID;
/// 主页「更多」：布局网格/自由、布局方案、导出/导入、恢复默认。
- (void)presentHomeMoreMenu;
- (void)setHomeLayoutMode:(A2HomeLayoutMode)mode;
- (void)presentHomeProfileMenu;
- (void)selectHomeProfileID:(NSString *)profileID;
- (void)createHomeProfile;
- (void)renameCurrentHomeProfile;
- (void)deleteCurrentHomeProfile;
- (void)confirmRestoreDefaultHome;
- (void)restoreDefaultHome;
- (void)exportHomeLayout;
- (void)importHomeLayout;
/// 卡片本体被点：内置卡按现有快捷入口分发，插件卡只如实说明「暂不支持」。
- (void)activateHomeCard:(A2HomeCard *)card;
/// 自定义卡的跳转（内置页 / 网址），全部复用本 VC 已有的导航入口。
- (void)jumpToHomePage:(A2HomeJumpPage)page urlString:(nullable NSString *)urlString;
/// 启动某个版本：切当前版本后走本 VC 的 launchGame（不新造启动链）。
- (void)activateHomeVersion:(A2Version *)version;
/// 真正启动入口。`guardApproved=YES` 只给“重启启动器后自动继续”用：
/// 那一次点击在重启前已经问过 onBeforeOpen，不能重启完再问一遍。
- (void)launchGameWithInstanceGuardApproved:(BOOL)guardApproved;
/// 只读布局上禁止进入编辑 / 改结构；统一提示，避免每个入口各写一份文案。
- (BOOL)ensureHomeWritable;
/// 把 `homeDocument` 交给 A2HomeStore 的 250ms 合并窗口（只读模式不写）。
- (void)commitHomeDocumentChange;
/// A2SettingsDidChangeNotification：网格开关 / 统一卡片外观变了就地重画。
- (void)handleHomeSettingsChanged:(NSNotification *)note;
/// A2HomeStoreDidChangeDocumentNotification：设置页改了布局（加 / 移插件卡）⇒ 重读文档重画。
- (void)handleHomeDocumentChanged:(NSNotification *)note;
@end

@implementation A2LauncherViewController

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    _pluginInsertedViews = [NSMutableArray array];
    _launchTapGate = [A2LaunchTapGate new];

    // ★2026-11-07 iOS 放大转场★ 记录"被点的是哪块卡片"：
    //   转场要以它的位置/大小作为起始态（从图标长出来），而不是从屏幕中心放大。
    //   cancelsTouchesInView=NO ⇒ 不影响原有按钮/手势。
    UITapGestureRecognizer *tapSrc =
        [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(a2_recordTapSource:)];
    tapSrc.cancelsTouchesInView = NO;
    [self.view addGestureRecognizer:tapSrc];

    [self setupBackground];
    [self setupTopBar];
    [self setupSidePanel];

    // ★主页网格★ 开关 ON 才建内容区；OFF 时这里只读一次设置，什么都不建。
    // 必须排在 reloadPluginInsertions 之前：home.section 的落点跟着模式走（内容区 / 右栏）。
    [self refreshHomeGridMode];

    // ★插件 P2 插入点 ① ② ⑥★ 页面骨架建好之后一次画齐（未装插件时一个视图都不加）。
    [self reloadPluginInsertions];

    [self applyTheme];

    [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(handleThemeChanged:)
                                              name:A2ThemeDidChangeNotification
                                            object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(handleThemeChanged:)
                                              name:A2BackgroundDidChangeNotification
                                            object:nil];
    // 版本与账号变化时刷新右侧
    [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(handleDataChanged)
                                              name:A2VersionsDidChangeNotification
                                            object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(handleDataChanged)
                                              name:A2AccountsDidChangeNotification
                                            object:nil];
    // ★主页网格★ 设置页切换开关 ⇒ 主页就地重画（A2Settings 写穿透后发的那条通知）。
    [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(handleHomeSettingsChanged:)
                                              name:A2SettingsDidChangeNotification
                                            object:nil];
    // ★插件卡片★ 设置页把一张插件卡加进 / 移出布局 ⇒ 主页重读文档（不用杀进程）。
    [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(handleHomeDocumentChanged:)
                                              name:A2HomeStoreDidChangeDocumentNotification
                                            object:nil];
    [self handleDataChanged];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (!_didPlayEntrance) {
        _didPlayEntrance = YES;
        [self playEntranceAnimation];
    }

    // ★[A2-RELAUNCH]★ 上一次点「启动游戏」时发现 JVM 已存在 ⇒ 自动重启了启动器。
    //   标记只消费一次；等首屏稳定后再点启动，避免和入场动画抢主线程。
    if ([NSUserDefaults.standardUserDefaults boolForKey:A2LauncherRelaunchAutoLaunchKey]) {
        [NSUserDefaults.standardUserDefaults setBool:NO forKey:A2LauncherRelaunchAutoLaunchKey];
        [NSUserDefaults.standardUserDefaults synchronize];
        [A2Log log:@"[A2-LAUNCH] 重启后自动启动游戏（标记已消费）"];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf launchGameWithInstanceGuardApproved:YES];
        });
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // ★主页网格★ 从「设置 → 外观」改完开关回来，先按当前值建 / 拆内容区（不建则什么都不做）。
    [self refreshHomeGridMode];
    // ★插件 P2★ 从设置 / 插件页回来时按当前注册表重画三处插入点（先撤后建，幂等）。
    // 没有这一条，刚启用的插件要杀进程重开才出现在主页上。
    [self reloadPluginInsertions];
}

#pragma mark - 背景

- (void)setupBackground {
    _backgroundView = [[A2BackgroundView alloc] initWithFrame:CGRectZero];
    _backgroundView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_backgroundView];
}

#pragma mark - 顶栏

- (void)setupTopBar {
    _topBar = [[UIView alloc] initWithFrame:CGRectZero];
    _topBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_topBar];
    _topBarHeightConstraint = [_topBar.heightAnchor constraintEqualToConstant:A2TopBarHeight];

    _appNameLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _appNameLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _appNameLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    _appNameLabel.text = @"Air2";
    _appNameLabel.hidden = YES;   // 2026-11-28：标题删除；顶栏只服务插件 toolbar.action
    [_topBar addSubview:_appNameLabel];

    _topTrailingStack = [[UIStackView alloc] initWithArrangedSubviews:@[]];
    _topTrailingStack.translatesAutoresizingMaskIntoConstraints = NO;
    _topTrailingStack.axis = UILayoutConstraintAxisHorizontal;
    _topTrailingStack.spacing = A2SpaceM;   // 只剩插件 toolbar.action 时使用
    [_topBar addSubview:_topTrailingStack];

    // 内置的账户 / 下载 / 设置，以及主页的编辑 / 加卡 / 更多，
    // 全部搬进账户卡左侧的动作网格（buildAccountSection）。
    // 顶栏只留给插件 toolbar.action；没有插件时 updateTopBarVisibility 会折成 8pt 呼吸。
}

- (void)addTopBarButtonWithSymbol:(NSString *)symbol selectorName:(NSString *)name {
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:19 weight:UIImageSymbolWeightMedium];
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b setImage:[UIImage systemImageNamed:symbol withConfiguration:cfg] forState:UIControlStateNormal];
    [NSLayoutConstraint activateConstraints:@[
        [b.widthAnchor constraintEqualToConstant:A2MinTouchTarget],
        [b.heightAnchor constraintEqualToConstant:A2MinTouchTarget],
    ]];
    SEL sel = NSSelectorFromString(name);
    __weak typeof(self) weakSelf = self;
    __weak UIButton *weakB = b;
    [b addAction:[UIAction actionWithHandler:^(UIAction *action) {
        // ★2026-11-07★ 顶部三个按钮的放大转场以**按钮自身**为起始（不是整条按钮容器）
        weakSelf.lastTapSourceView = weakB;
        if (weakB.window != nil) {
            CGPoint bc = CGPointMake(CGRectGetMidX(weakB.bounds), CGRectGetMidY(weakB.bounds));
            weakSelf.lastTapWindowPoint = [weakB convertPoint:bc toView:weakB.window];
            weakSelf.lastTapPointValid = YES;
        }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        if ([weakSelf respondsToSelector:sel]) [weakSelf performSelector:sel];
#pragma clang diagnostic pop
    }] forControlEvents:UIControlEventTouchUpInside];
    b.tag = 700;   // 标记以便主题刷新时着色
    [_topTrailingStack addArrangedSubview:b];
}

#pragma mark - 插件插入点 ① ② ⑥（统一重画入口）

/// 撤掉旧插入点并按当前注册表重画（幂等）。
///
/// 为什么需要「重画」而不是只在 viewDidLoad 画一次：插件页装/启用一个插件后回到主页，
/// 期望立刻看见它的按钮；只在初始化画的话要杀进程才生效 —— 那种「设置了没反应」最难查。
/// 每次重画前按 `_pluginInsertedViews` 精确撤掉旧视图，不会叠出第二份。
- (void)reloadPluginInsertions {
    for (UIView *view in [_pluginInsertedViews copy]) {
        if (view.superview == _topTrailingStack) {
            [_topTrailingStack removeArrangedSubview:view];
        } else if (view.superview == _panelStack) {
            [_panelStack removeArrangedSubview:view];
        } else if (view.superview == _homeContentStack) {
            // 网格模式下 home.section 落在内容区栈里：撤的时候要认这一处，
            // 否则「先撤后建」会在内容区里叠出第二份分区。
            [_homeContentStack removeArrangedSubview:view];
        }
        [view removeFromSuperview];
    }
    [_pluginInsertedViews removeAllObjects];

    [self installPluginToolbarActions];
    [self installCardBadges];
    [self installHomeSections];
    [self updateTopBarVisibility];
}

/// 顶栏不再承载标题/主页六动作，只给插件 toolbar.action 用。
/// 没有插件按钮时折成 0，让网格和右栏从安全区顶部开始。
- (void)updateTopBarVisibility {
    if (_topBarHeightConstraint == nil) return;
    BOOL hasPluginActions = (_topTrailingStack.arrangedSubviews.count > 0);
    _topBar.hidden = !hasPluginActions;
    // 没有插件动作时不留 52pt 空条，但保留 8pt 顶部呼吸，避免卡片顶到屏幕圆角。
    _topBarHeightConstraint.constant = hasPluginActions ? A2TopBarHeight : A2SpaceS;
    [self.view setNeedsLayout];
}

/// `home.toolbar.action`（PLUGIN-COMPAT 2.2：放按钮/开关，上限 4，多者按排序键取前 4）。
///
/// 只**追加**：三个内置入口的位置与尺寸不变，未装插件时这个循环一条也不执行，
/// 顶栏视觉与接线前逐字相同。
- (void)installPluginToolbarActions {
    // v3.1 home.page 是独立入口：没有 home.toolbar.action 时也要画。
    [self installPluginHomePagesEntry];

    NSArray<A2PluginSlotContribution *> *entries =
        [A2PluginContributionHost entriesForSlot:@"home.toolbar.action"];
    if (entries.count == 0) return;

    __weak typeof(self) weakSelf = self;
    for (A2PluginSlotContribution *entry in entries) {
        UIButton *button = [A2PluginContributionHost actionButtonForEntry:entry
                                                                  handler:^(A2PluginSlotContribution *tapped) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            [self handlePluginAction:tapped];
        }];
        if (button == nil) continue;   // 画不出的已被宿主记进判据行的「跳过 M 条」
        // 707 是「插件按钮」的标记：applyTheme 不按内置按钮的色板覆盖它（见 applyTheme）。
        button.tag = 707;
        [_topTrailingStack addArrangedSubview:button];
        [_pluginInsertedViews addObject:button];
    }
}

/// v3.1 `home.page`：主页顶栏只加**一个**入口（不按页面数膨胀）。
/// 只有一个页面时直接打开；多个页面先弹选择表。入口本身不画假按钮：
/// 注册表里没有已启用插件的 home.page 时一条都不加。
- (void)installPluginHomePagesEntry {
    NSArray<A2PluginPageDescriptor *> *pages =
        [[A2PluginContributionHost contributionRegistry] pagesForSlot:@"home.page"];
    if (pages.count == 0) return;
    [A2Log criterion:@"[A2-PLUGIN-UI] home.page 入口：%lu 个页面（插件 %lu 个）",
     (unsigned long)pages.count,
     (unsigned long)[[NSSet setWithArray:[pages valueForKey:@"pluginId"]] count]];

    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:19 weight:UIImageSymbolWeightMedium];
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setImage:[UIImage systemImageNamed:@"square.grid.2x2" withConfiguration:cfg]
            forState:UIControlStateNormal];
    [NSLayoutConstraint activateConstraints:@[
        [button.widthAnchor constraintEqualToConstant:A2MinTouchTarget],
        [button.heightAnchor constraintEqualToConstant:A2MinTouchTarget],
    ]];
    button.tag = 707;
    __weak typeof(self) weakSelf = self;
    __weak UIButton *weakButton = button;
    [button addAction:[UIAction actionWithHandler:^(UIAction *action) {
        (void)action;
        __strong typeof(weakSelf) self = weakSelf;
        if (self == nil) return;
        if (pages.count == 1) {
            [self openPluginHomePage:pages.firstObject fromView:weakButton];
            return;
        }
        UIAlertController *sheet =
            [UIAlertController alertControllerWithTitle:@"插件页面"
                                                message:nil
                                         preferredStyle:UIAlertControllerStyleActionSheet];
        for (A2PluginPageDescriptor *page in pages) {
            NSString *title = page.titleText.length ? page.titleText
                                                    : (page.titleI18n.length ? page.titleI18n : page.pageId);
            NSString *label = [NSString stringWithFormat:@"%@ · %@", title, page.pluginId];
            [sheet addAction:[UIAlertAction actionWithTitle:label
                                                      style:UIAlertActionStyleDefault
                                                    handler:^(UIAlertAction *chosen) {
                (void)chosen;
                [self openPluginHomePage:page fromView:weakButton];
            }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
                                                 style:UIAlertActionStyleCancel
                                               handler:nil]];
        sheet.popoverPresentationController.sourceView = weakButton;
        sheet.popoverPresentationController.sourceRect = weakButton.bounds;
        [self presentViewController:sheet animated:YES completion:nil];
    }] forControlEvents:UIControlEventTouchUpInside];
    [_topTrailingStack addArrangedSubview:button];
    [_pluginInsertedViews addObject:button];
}

- (void)openPluginHomePage:(A2PluginPageDescriptor *)page fromView:(UIView *)sourceView {
    (void)sourceView;
    if (page == nil) return;
    NSArray<A2PluginPageDescriptor *> *allPages =
        [[A2PluginContributionHost contributionRegistry] pagesForPlugin:page.pluginId];
    A2PluginNativePageViewController *controller =
        [[A2PluginNativePageViewController alloc] initWithPages:(allPages.count ? allPages : @[ page ])
                                                    currentPage:page
                                                     pluginName:nil];
    if (self.navigationController != nil) {
        [self.navigationController pushViewController:controller animated:YES];
    } else {
        UINavigationController *navigation =
            [[UINavigationController alloc] initWithRootViewController:controller];
        [self presentViewController:navigation animated:YES completion:nil];
    }
}

/// P2 没有动作运行时（`type: js` 在 P2 宿主上连装都装不上）。
/// 点了只能如实说清楚 —— 不弹「已完成」，也不留一个毫无反应的可点区域。
- (void)handlePluginAction:(A2PluginSlotContribution *)entry {
    NSString *actionId = entry.actionId.length > 0 ? entry.actionId : @"（插件未声明动作）";
    [A2Log criterion:@"[A2-PLUGIN-UI] home.toolbar.action 点击 %@（插件 %@）：P2 无动作运行时，不执行",
     actionId, entry.pluginId];
    [A2Toast show:[NSString stringWithFormat:@"插件动作 %@ 需要 P3 运行时", actionId]
           inView:self.view];
}

#pragma mark - 右侧操作栏

- (void)setupSidePanel {
    // ZL2 的侧栏是固定不滚动的（ConstraintLayout + fillMaxSize）。
    // 之前用 UIScrollView，内容略高就会产生滚动 —— 侧栏本身只有两三张卡，
    // 不该让人滚动它。
    _panelContainer = [[UIView alloc] initWithFrame:CGRectZero];
    _panelContainer.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_panelContainer];

    _panelStack = [[UIStackView alloc] initWithFrame:CGRectZero];
    _panelStack.translatesAutoresizingMaskIntoConstraints = NO;
    _panelStack.axis = UILayoutConstraintAxisVertical;
    _panelStack.spacing = A2CardSpacing;   // 12pt，与卡片内边距一致
    [_panelContainer addSubview:_panelStack];

    // 操作区只放两张卡：账户 + 版本。
    // 之前我额外加了「版本/下载/联机/文件」快捷网格，但它和顶栏入口
    // 功能重叠，还把右栏撑得很满。
    [self buildMainCard];
}

#pragma mark - 操作区垂直布局

/// 操作区的垂直布局。
///
/// **两张卡撑满操作区高度**，而不是内容自适应后居中留白。
/// 卡高 = 可用最大高度 - 上下外边距 × 2。
///
/// 为什么撑满反而不显得「满」：
///   卡内是分层的 —— 账户区在上、版本区在下，
///   中间靠 top/bottom 锚点撑开。
///   空间大时中间自然形成呼吸感，而不是把元素堆在顶部。
/// 右栏只有一张主卡：大屏用 750 的填充约束让它贴住上下，
/// 卡内 spacer 吸收多余高度；启动按钮固定 52pt，不会被拉长。
/// 小屏（iPhone 横屏）内容放不下时，750 约束自动让位，卡片按内容收缩。
- (void)setupPanelPlacement {
    // 侧栏是固定容器，不滚动。
    // 内容从顶部按 12pt 外边距开始，卡片按内容高度排列。
    [NSLayoutConstraint activateConstraints:@[
        [_panelStack.topAnchor constraintEqualToAnchor:_panelContainer.topAnchor
                                               constant:A2PanelOuterPadding],
        [_panelStack.leadingAnchor constraintEqualToAnchor:_panelContainer.leadingAnchor
                                                  constant:A2PanelOuterPadding],
        [_panelStack.trailingAnchor constraintEqualToAnchor:_panelContainer.trailingAnchor
                                                   constant:-A2PanelOuterPadding],
        // 底部用 ≤ 而非 = ：内容短时不被拉伸
        [_panelStack.bottomAnchor constraintLessThanOrEqualToAnchor:_panelContainer.bottomAnchor
                                                           constant:-A2PanelOuterPadding],

        // 主卡片高度不超过侧栏可用空间 —— 屏幕矮时（如 iPhone 横屏 390pt 高）
        // 卡片内容会溢出屏幕。ZL2 的做法是卡片高度 = 容器高 - 24
        // （cardHeight = maxHeight - ActionMenuOuterPadding * 2）。
        [_mainCard.heightAnchor constraintLessThanOrEqualToAnchor:_panelContainer.heightAnchor
                                                        constant:-A2PanelOuterPadding * 2],
    ]];

    // 大屏：主卡尽量填满右栏（750 可被小屏内容高度压破）；
    // 富余高度由卡内 spacer 吸收，启动按钮自己固定 52pt。
    NSLayoutConstraint *fillPanel =
        [_mainCard.heightAnchor constraintEqualToAnchor:_panelContainer.heightAnchor
                                               constant:-A2PanelOuterPadding * 2];
    fillPanel.priority = 750;
    fillPanel.active = YES;

    // 主卡不再强制“只按内容撑高”：允许 750 的填充约束把它拉高；
    // 内容压缩阻力保持 required，小屏放不下时优先压 spacer 而不是裁内容。
    for (UIView *card in @[_mainCard]) {
        [card setContentHuggingPriority:250
                                forAxis:UILayoutConstraintAxisVertical];
        [card setContentCompressionResistancePriority:UILayoutPriorityRequired
                                              forAxis:UILayoutConstraintAxisVertical];
    }
}
#pragma mark - 约束

- (void)updateViewConstraints {
    if (_didSetupConstraints) {
        [super updateViewConstraints];
        return;
    }
    _didSetupConstraints = YES;

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;

    // 操作区宽度用「比例约束」，交给 Auto Layout 处理。
    // 操作区 : 内容区 = 3 : 7。
    // 用 multiplier 而不是算好的固定值 —— 后者在 updateViewConstraints
    // 首次调用时 bounds 还是 0，兜底值会被固化且旋转后不更新。
    NSLayoutConstraint *panelWidth =
        [_panelContainer.widthAnchor constraintEqualToAnchor:self.view.widthAnchor
                                               multiplier:A2PanelWidthRatio];

    [NSLayoutConstraint activateConstraints:@[
        panelWidth,

        // 背景铺满，但右侧被操作栏盖住的部分会被渐隐遮罩压暗
        [_backgroundView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_backgroundView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_backgroundView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_backgroundView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],

        // 顶栏横跨全宽
        [_topBar.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [_topBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_topBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        _topBarHeightConstraint,

        [_appNameLabel.leadingAnchor constraintEqualToAnchor:_topBar.leadingAnchor constant:A2PanelOuterPadding],
        [_appNameLabel.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],

        [_topTrailingStack.trailingAnchor constraintEqualToAnchor:_topBar.trailingAnchor constant:-A2SpaceM],
        [_topTrailingStack.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],

        // 右侧操作栏
        [_panelContainer.topAnchor constraintEqualToAnchor:_topBar.bottomAnchor],
        [_panelContainer.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_panelContainer.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],

    ]];

    // 侧栏内部的边距与排列在 setupPanelPlacement 里统一处理
    [self setupPanelPlacement];

    [super updateViewConstraints];
}

#pragma mark - 入场动画

/// 卡片依次淡入上浮。这是用户打开 App 看到的第一件事，
/// 做得克制一点：位移只有 16pt，间隔 35ms，整体不到 0.5 秒。
- (void)playEntranceAnimation {
    NSMutableArray<UIView *> *cards = [NSMutableArray array];
    if (_mainCard) [cards addObject:_mainCard];


    A2AnimateCardEntrance(cards, A2CardStaggerDelay, nil);

    // 顶栏同时淡入，但更快
    _topBar.alpha = 0;
    UIViewPropertyAnimator *a = A2SpringAnimator(A2AnimDurationFast);
    [a addAnimations:^{ self.topBar.alpha = 1; }];
    [a startAnimation];
}

#pragma mark - 主题

- (void)handleThemeChanged:(NSNotification *)note {
    [self applyTheme];
}

- (void)applyTheme {
    A2ThemeManager *tm = A2ThemeManager.shared;
    A2ColorScheme *s = tm.scheme;

    _appNameLabel.textColor = s.cOnSurface;
    for (UIButton *b in _topTrailingStack.arrangedSubviews) {
        // 707 = 插件按钮：色板由宿主映射（button.primary 用强调色），不被内置入口的统一色覆盖
        if ([b isKindOfClass:UIButton.class] && b.tag != 707) b.tintColor = s.cOnSurfaceVariant;
    }

    // ---- 账户条 ----
    _accountNameLabel.textColor = s.cOnSurface;
    _accountTypeLabel.textColor = s.cOnSurfaceVariant;

    // ---- 版本卡 ----
    _versionNameLabel.textColor = s.cOnSurface;
    _versionMetaLabel.textColor = s.cOnSurfaceVariant;

    // ---- 按 tag 统一着色 ----
    // 注意：不能只遍历直接子视图 —— 控件都在 UIStackView 里，
    // 必须递归查找。
    [self tintTaggedViewsIn:_topBar color:s.cOnSurfaceVariant];
    [self tintTaggedViewsIn:_mainCard color:s.cOnSurfaceVariant];

    // ---- 主页网格 ----
    // 网格未启用时这几行都是 nil 判断，经典路径一点没多。
    if (_homeGridView != nil) [_homeGridView applyTheme];
    if (_homeEditButton != nil) _homeEditButton.tintColor = s.cOnSurfaceVariant;
    if (_homeAddButton != nil) _homeAddButton.tintColor = s.cPrimary;
    if (_homeMoreButton != nil) _homeMoreButton.tintColor = s.cOnSurfaceVariant;
}

#pragma mark - 数据刷新

/// 版本或账号变化时刷新界面
- (void)handleDataChanged {
    [self refreshCurrentVersionUI];
    [self refreshAccountUI];
}

/// 递归给打了标记的视图着色。
///  703 = 账号切换图标   704 = 分隔点
///  705 = 文字链接       706 = 版本设置齿轮
- (void)tintTaggedViewsIn:(UIView *)root color:(UIColor *)color {
    if (root.tag == 703 || root.tag == 705 || root.tag == 706) {
        if ([root isKindOfClass:UIButton.class]) {
            ((UIButton *)root).tintColor = color;
        } else if ([root isKindOfClass:UIImageView.class]) {
            ((UIImageView *)root).tintColor = color;
        }
    }
    if (root.tag == 704 && [root isKindOfClass:UILabel.class]) {
        ((UILabel *)root).textColor = [color colorWithAlphaComponent:0.5];
    }
    for (UIView *child in root.subviews) {
        [self tintTaggedViewsIn:child color:color];
    }
}
#pragma mark - 右侧操作区
//
//  布局：
//    ┌───────────────────────────┐
//    │      ┌─────┐              │  账户卡
//    │      │ 头像 │  64pt       │    头像居中
//    │      └─────┘              │
//    │       Steve               │
//    │       Microsoft 正版账号    │
//    └───────────────────────────┘
//    ┌───────────────────────────┐
//    │  1.21.5-fabric        ⚙   │  版本卡
//    │  Fabric 0.16.10 · Java 21 │
//    │  ┌─────────────────────┐  │
//    │  │      启动游戏        │  │
//    │  └─────────────────────┘  │
//    │  版本设置 · 游戏目录        │
//    └───────────────────────────┘
//    ┌───────────────────────────┐
//    │  最近游玩                  │  最近游玩（新增）
//    │  [1.21.5]  [1.20.1]  ...  │    横向滚动的小卡
//    └───────────────────────────┘
//
//  三张卡从顶部依次排列，不强行撑满高度 ——
//  内容少时下方留白，比把两张卡拉变形好看。

#pragma mark - 侧栏主卡片（单卡三段式）
//
//  对照 ZL2 主页截图：
//    整张卡是一个大圆角白卡，内部上中下三段
//    ┌──────────────────────────┐
//    │           ＋              │  ① 账号段：头像 + 名字（居中）
//    │       添加账号 / Steve     │     无账号时显示「＋ 添加账号」
//    │                          │
//    │  ┌────┐ 1.20.1      ⚙    │  ② 版本段：图标 + 名字 + meta + 齿轮
//    │  │草块│ 1.20.1, Fabric   │
//    │  └────┘                  │
//    │                          │
//    │  ┌────────────────────┐  │  ③ 操作段：启动按钮（整宽）
//    │  │     启动游戏        │  │
//    │  └────────────────────┘  │
//    └──────────────────────────┘

- (void)buildMainCard {
    _mainCard = [[A2GlassCard alloc] initWithFrame:CGRectZero];
    _mainCard.cornerRadius = A2RadiusXL;
    _mainCard.elevation = A2CardElevationLow;
    // 用户批注：版本卡（主卡）不要带边框和阴影。
    _mainCard.drawsBorder = NO;
    _mainCard.drawsShadow = NO;
    _mainCard.contentInsets = UIEdgeInsetsMake(A2SpaceXL, A2SpaceL, A2SpaceL, A2SpaceL);
    // ★一级页面是玻璃的唯一用武之地★：跟随壁纸做半透明 + 可模糊。
    // 默认（不写这行）是 MD3 实心表面 —— 二级界面一律走默认，见 docs/DECISIONS.md。
    _mainCard.glassEnabled = YES;

    [self buildAccountSection];
    [self buildVersionSection];
    [self buildLaunchSection];

    // 主卡大屏时填满右栏，但多余高度不能给启动按钮：
    // 中间放一个低 hugging 的 spacer，把富余高度变成“版本段与按钮之间”的留白。
    UIView *spacer = [[UIView alloc] initWithFrame:CGRectZero];
    spacer.translatesAutoresizingMaskIntoConstraints = NO;
    spacer.userInteractionEnabled = NO;
    [spacer setContentHuggingPriority:1 forAxis:UILayoutConstraintAxisVertical];
    [spacer setContentCompressionResistancePriority:1 forAxis:UILayoutConstraintAxisVertical];

    _mainStack = [[UIStackView alloc] initWithArrangedSubviews:
                  @[_accountSection, _versionSection, spacer, _launchButton]];
    _mainStack.translatesAutoresizingMaskIntoConstraints = NO;
    _mainStack.axis = UILayoutConstraintAxisVertical;
    _mainStack.spacing = A2SpaceL;
    // 账号段与版本段之间留更大气口（截图里这两段分得较开）
    [_mainStack setCustomSpacing:A2SpaceXL afterView:_accountSection];

    [_mainCard.contentView addSubview:_mainStack];
    [NSLayoutConstraint activateConstraints:@[
        [_mainStack.topAnchor constraintEqualToAnchor:_mainCard.contentView.topAnchor],
        [_mainStack.bottomAnchor constraintEqualToAnchor:_mainCard.contentView.bottomAnchor],
        [_mainStack.leadingAnchor constraintEqualToAnchor:_mainCard.contentView.leadingAnchor],
        [_mainStack.trailingAnchor constraintEqualToAnchor:_mainCard.contentView.trailingAnchor],
    ]];

    [_panelStack addArrangedSubview:_mainCard];

    // ② / ⑥ 不在这里加：由 reloadPluginInsertions 统一画（viewDidLoad 里紧跟 setupSidePanel 之后，
    // viewWillAppear 再按需重画），避免「建卡时加一遍、回主页再加一遍」。

    [self.view setNeedsUpdateConstraints];
}

#pragma mark - 插件插入点 ②：主页卡片徽标

/// `home.card.badge`（PLUGIN-COMPAT 2.2：上限 1，多者取 priority 最高 ——
/// 容量规则在注册表 `effectiveEntriesForSlot:` 里，这里不再算一遍）。
///
/// 徽标**叠加**在 contentView 右上角，不进 `_mainStack`：进栈会挤动卡内三段式排版。
- (void)installCardBadges {
    NSArray<A2PluginSlotContribution *> *entries =
        [A2PluginContributionHost entriesForSlot:@"home.card.badge"];
    if (entries.count == 0) return;

    UIStackView *stack = [[UIStackView alloc] initWithFrame:CGRectZero];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.spacing = A2SpaceXS;
    // 徽标是被动信息：不吞用户点击（下面压着账户段/版本段的可点区域）
    stack.userInteractionEnabled = NO;
    for (A2PluginSlotContribution *entry in entries) {
        UIView *badge = [A2PluginContributionHost badgeForEntry:entry onDarkSurface:NO];
        if (badge != nil) [stack addArrangedSubview:badge];
    }
    if (stack.arrangedSubviews.count == 0) return;   // 全部画不出 ⇒ 不占位

    [_mainCard.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:_mainCard.contentView.topAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:_mainCard.contentView.trailingAnchor],
    ]];
    [_pluginInsertedViews addObject:stack];
}

#pragma mark - 插件插入点 ⑥：主页分区

/// `home.section`（PLUGIN-COMPAT 2.2：放整块自定义分区）。
///
/// 落点说明：主页左 70% 只有背景、**没有内容列**，所以「卡片区下方」在这里就是
/// 右侧操作栏里主卡之后 —— 只在已有垂直栈尾部追加，不动页面骨架。
/// 分区本身与设置页用同一种行（`A2SettingsSection`），不另造一套卡片样式。
- (void)installHomeSections {
    NSArray<A2PluginSlotContribution *> *entries =
        [A2PluginContributionHost entriesForSlot:@"home.section"];
    if (entries.count == 0) return;

    // 落点跟着主页模式走，但插槽**与网格解耦**：开关 ON/OFF 两种状态下都会画，
    //   经典模式 = 右栏主卡之后（既有行为，一字未改）；
    //   网格模式 = 内容区里网格之后（同一份 entries，只是容器不同）。
    UIStackView *target = _homeContentStack ?: _panelStack;
    for (A2SettingsSection *section in [A2PluginContributionHost sectionsForEntries:entries]) {
        if (target == _homeContentStack) {
            // 内容区是「网格占满剩余高度」的填充栈：分区必须保持自身高度，不能被拉长。
            [section setContentHuggingPriority:UILayoutPriorityRequired
                                       forAxis:UILayoutConstraintAxisVertical];
        }
        [target addArrangedSubview:section];
        [_pluginInsertedViews addObject:section];
    }
}

#pragma mark - 主页网格

//  开关 = home.ui.gridEnabled（A2HomeStore.gridEnabled），★默认 YES★。
//  ON  ：左 70% 的内容区换成 A2HomeGridView（网格 + 插件分区），编辑/加卡/更多在账户卡；
//  OFF ：不建任何视图、不加任何约束 —— 上面的经典三区（顶栏 / 右栏主卡）一字未改。
//
//  为什么内容区是「新增一层」而不是改现有骨架：经典路径里左 70% 只有背景，没有内容列；
//  把网格塞进 _panelStack 会挤动右栏三段式。新增一个只属于网格模式的容器，
//  开关 OFF 时它整层不存在 ⇒ 「行为不变」是结构上成立的，不靠运行时判断。

- (void)refreshHomeGridMode {
    if (!self.isViewLoaded) return;
    if (A2HomeStore.shared.gridEnabled) {
        [self buildHomeGridContent];
    } else {
        [self teardownHomeGridContent];
    }
    [self updateAccountActionButtons];
}

/// 三个主页动作在账户卡左侧；网格关闭时它们没有意义，直接隐藏，
/// 账户卡左侧只剩账号 / 下载 / 设置三个全局入口。
- (void)updateAccountActionButtons {
    if (_homeEditButton == nil) return;
    BOOL grid = A2HomeStore.shared.gridEnabled;
    _homeEditButton.hidden = !grid;
    _homeAddButton.hidden = !grid;
    _homeMoreButton.hidden = !grid;
    [self updateHomeEditButtonAppearance];
}

- (void)updateHomeEditButtonAppearance {
    if (_homeEditButton == nil) return;
    BOOL editing = (_homeGridView != nil && _homeGridView.isEditing);
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightMedium];
    [_homeEditButton setImage:[UIImage systemImageNamed:(editing ? @"checkmark" : @"square.and.pencil")
                                             withConfiguration:cfg]
                      forState:UIControlStateNormal];
    _homeEditButton.accessibilityLabel = editing ? @"完成编辑" : @"编辑主页";
}

- (void)buildHomeGridContent {
    if (_homeContentContainer != nil) return;   // 幂等：已经在网格模式

    _homeContentContainer = [[UIView alloc] initWithFrame:CGRectZero];
    _homeContentContainer.translatesAutoresizingMaskIntoConstraints = NO;

    _homeContentStack = [[UIStackView alloc] initWithFrame:CGRectZero];
    _homeContentStack.translatesAutoresizingMaskIntoConstraints = NO;
    _homeContentStack.axis = UILayoutConstraintAxisVertical;
    _homeContentStack.spacing = 4.0;
    _homeContentStack.layoutMarginsRelativeArrangement = YES;
    // 上下 0：内容区直接贴住右栏主卡的 top/bottom，四条边完全对齐。
    _homeContentStack.layoutMargins = UIEdgeInsetsMake(0, 4, 0, 4);
    [_homeContentContainer addSubview:_homeContentStack];

    // 编辑 / ＋ / ⋯ 已在 buildAccountSection 的账户卡左侧创建；
    // 这里只建网格本体，卡片从顶栏下沿开始、横向吃满内容区。
    // ---- 网格本体 ----
    _homeGridView = [[A2HomeGridView alloc] initWithFrame:CGRectZero];
    _homeGridView.translatesAutoresizingMaskIntoConstraints = NO;
    _homeGridView.delegate = self;
    [_homeContentStack addArrangedSubview:_homeGridView];

    // ★视图层级★：叠在背景之上；不盖顶栏、不盖右栏（右边界贴右栏左沿）。
    [self.view insertSubview:_homeContentContainer aboveSubview:_backgroundView];

    NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray array];
    [constraints addObjectsFromArray:@[
        [_homeContentContainer.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        // 高度直接绑右栏主卡：上边 = 主卡上边，下边 = 主卡下边。
        // 这样卡片区不会比右栏高，也不会因为 safeArea/容器 padding 多出一截。
        [_homeContentContainer.topAnchor constraintEqualToAnchor:_mainCard.topAnchor],
        [_homeContentContainer.trailingAnchor constraintEqualToAnchor:_panelContainer.leadingAnchor],
        [_homeContentContainer.bottomAnchor constraintEqualToAnchor:_mainCard.bottomAnchor],

        [_homeContentStack.topAnchor constraintEqualToAnchor:_homeContentContainer.topAnchor],
        [_homeContentStack.leadingAnchor constraintEqualToAnchor:_homeContentContainer.leadingAnchor],
        [_homeContentStack.trailingAnchor constraintEqualToAnchor:_homeContentContainer.trailingAnchor],
        [_homeContentStack.bottomAnchor constraintEqualToAnchor:_homeContentContainer.bottomAnchor],
    ]];
    [NSLayoutConstraint activateConstraints:constraints];
    self.homeContentConstraints = constraints;

    // ---- 数据：方案来自 A2HomeStore（唯一落盘入口），这里不解析 JSON ----
    _homeDocument = [A2HomeStore.shared loadDocument];
    A2HomeProfile *profile = _homeDocument.activeProfile;
    _homeGridView.profile = profile;   // setter 内部 reloadCards

    if (A2HomeStore.shared.isReadOnly) {
        // 只读：照常渲染，但不许写（commitHomeDocumentChange 也会拦一道）。
        _homeGridView.bannerText = @"当前布局由更新版本创建，只读：改动不会保存";
    } else if (A2HomeStore.shared.isLoadedFromBackup) {
        _homeGridView.bannerText = @"已从备份恢复主页布局";
    }

    [self applyTheme];
    [A2Log criterion:@"[A2-HOME] 主页网格启用：方案『%@』%lu 张卡，只读=%@",
     profile.name ?: @"(未命名)", (unsigned long)profile.cards.count,
     A2HomeStore.shared.isReadOnly ? @"是" : @"否"];
}

- (void)teardownHomeGridContent {
    if (_homeContentContainer == nil) return;   // 幂等：本来就是经典模式

    // 先落盘：切回经典不该丢掉刚拖出来的顺序（250ms 合并窗口里可能还没写）。
    [A2HomeStore.shared flush];

    if (_homeContentConstraints.count > 0) {
        // 约束由 self.view 持有，不显式停用的话，下次重建会拿旧锚点再激活一次。
        [NSLayoutConstraint deactivateConstraints:_homeContentConstraints];
        [_homeContentConstraints removeAllObjects];
    }
    _homeGridView.delegate = nil;
    [_homeContentContainer removeFromSuperview];

    // 三个主页动作按钮归账户卡所有，拆网格不销毁它们；
    // 只按 gridEnabled 隐藏/显示（updateAccountActionButtons）。
    _homeContentContainer = nil;
    _homeContentStack = nil;
    _homeGridView = nil;
    _homeDocument = nil;

    [A2Log log:@"[A2-HOME] 主页网格关闭：回到经典三区"];
}

- (void)toggleHomeGridEditing {
    if (_homeGridView == nil) return;
    if (![self ensureHomeWritable]) return;
    BOOL editing = !_homeGridView.isEditing;
    _homeGridView.editing = editing;
    [self updateHomeEditButtonAppearance];
    [A2Log log:@"[A2-HOME] 网格编辑态=%@", editing ? @"开" : @"关"];
}

- (void)refreshHomeGrid {
    if (_homeDocument == nil || _homeGridView == nil) return;
    A2HomeProfile *profile = _homeDocument.activeProfile;
    if (profile == nil) return;

    _homeGridView.profile = profile;
    _homeGridView.editing = _homeGridView.isEditing;

    A2HomeStore *store = A2HomeStore.shared;
    if (store.isReadOnly) {
        _homeGridView.bannerText = @"当前布局由更新版本创建，只读：改动不会保存";
    } else if (store.isLoadedFromBackup) {
        _homeGridView.bannerText = @"已从备份恢复主页布局";
    } else if (store.loadedFromCorrupt) {
        _homeGridView.bannerText = @"布局文件损坏，已载入默认方案（原文件保留为 home-layout.corrupt.json）";
    } else {
        _homeGridView.bannerText = nil;
    }

    [A2Log log:@"[A2-HOME] 渲染命中 %lu 张卡（方案『%@』/ 布局=%@）",
                (unsigned long)profile.cards.count, profile.name ?: @"(未命名)",
                (profile.layout == A2HomeLayoutModeFree) ? @"自由" : @"网格"];
}

- (void)presentHomeCardPicker {
    [self presentHomePickerWithReplacingCardID:nil];
}

- (void)presentHomePickerWithReplacingCardID:(nullable NSString *)cardID {
    if (_homeDocument == nil) return;
    if (A2HomeStore.shared.isReadOnly) {
        [A2Toast show:@"此布局由更新版本的 Air2 创建，当前版本无法修改" inView:self.view];
        return;
    }
    A2HomeProfile *profile = _homeDocument.activeProfile;
    if (profile == nil) return;

    A2HomeWidgetPickerViewController *picker =
        [[A2HomeWidgetPickerViewController alloc] initWithProfile:profile replacingCardID:cardID];
    __weak typeof(self) weakSelf = self;
    picker.onPickCard = ^(A2HomeCard *card) {
        __strong typeof(weakSelf) self = weakSelf;
        if (self == nil) return;
        [self acceptPickedCard:card replacing:cardID];
    };
    [self pushScreen:picker style:A2TransitionStyleZoom];
}

- (void)acceptPickedCard:(A2HomeCard *)card replacing:(nullable NSString *)replacingCardID {
    if (card == nil || _homeDocument == nil) return;
    A2HomeProfile *profile = _homeDocument.activeProfile;
    if (profile == nil) return;

    if (replacingCardID.length > 0) {
        A2HomeCard *existing = [profile cardWithID:replacingCardID];
        if (existing != nil) {
            // 换目标保住 id / 尺寸 / 坐标；新类型的白名单里没有原尺寸就回默认档。
            if (![A2HomeSizesForKind(card.kind) containsObject:@(existing.size)]) {
                existing.size = A2HomeDefaultSizeForKind(card.kind);
            }
            existing.kind = card.kind;
            existing.target = card.target;
            existing.options = card.options;
            [self refreshHomeGrid];
            [self commitHomeDocumentChange];
            [A2Log log:@"[A2-HOME] 换目标：%@（保留尺寸/坐标）", A2HomeKindDisplayName(card.kind)];
            return;
        }
    }

    if (A2HomeKindIsSingleton(card.kind) && [profile containsKind:card.kind]) {
        [A2Toast show:@"这种卡片只能有一张" inView:self.view];
        return;
    }
    if (profile.layout == A2HomeLayoutModeFree && !card.hasPosition) {
        NSInteger bottom = 0;
        for (A2HomeCard *existing in profile.cards) {
            bottom = MAX(bottom, existing.row + A2HomeSpanForSize(existing.size).rows);
        }
        card.hasPosition = YES;
        card.column = 0;
        card.row = bottom;
    }
    [profile.cards addObject:card];
    [self refreshHomeGrid];
    [self commitHomeDocumentChange];
    [A2Log log:@"[A2-HOME] 加卡：%@ %@（方案共 %lu 张）",
                A2HomeKindDisplayName(card.kind), A2HomeCardSizeToken(card.size),
                (unsigned long)profile.cards.count];
}

#pragma mark 卡片菜单（按 id 定位，不按 kind 找第一张）

- (void)presentCardMenuForCardID:(NSString *)cardID {
    A2HomeProfile *profile = [_homeDocument activeProfile];
    A2HomeCard *card = [profile cardWithID:cardID];
    if (card == nil) return;

    BOOL isPluginCard = (card.pluginId.length > 0 && card.contributionId.length > 0);
    NSString *menuTitle = (card.kind == A2HomeCardKindShortcutCustom && card.options.customTitle.length > 0)
        ? card.options.customTitle
        : A2HomeKindDisplayName(card.kind);
    A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:menuTitle
                                                 message:(isPluginCard ? @"插件卡片（内容由插件提供）" : @"卡片设置")];
    __weak typeof(self) weakSelf = self;
    for (NSNumber *sizeNumber in A2HomeResizableSizes()) {
        A2HomeCardSize size = (A2HomeCardSize)sizeNumber.integerValue;
        NSString *title = [NSString stringWithFormat:@"尺寸 %@", A2HomeCardSizeToken(size)];
        [sheet addOptionWithTitle:title
                         selected:(card.size == size)
                      destructive:NO
                          handler:^{
            __strong typeof(weakSelf) self = weakSelf;
            if (self == nil) return;
            [self changeSizeOfCardID:cardID to:size];
        }];
    }
    [sheet addOptionWithTitle:@"外观 / 字体…" selected:NO destructive:NO handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (self == nil) return;
        [self presentCardAppearanceMenuForCardID:cardID];
    }];
    if (!isPluginCard && A2HomeKindRequiresTarget(card.kind)) {
        [sheet addOptionWithTitle:@"更换目标…"
                         selected:NO
                      destructive:NO
                          handler:^{
            __strong typeof(weakSelf) self = weakSelf;
            if (self == nil) return;
            [self presentHomePickerWithReplacingCardID:cardID];
        }];
    }
    if (card.kind == A2HomeCardKindRecent) {
        for (NSNumber *limit in @[@2, @4, @6, @8]) {
            NSString *title = [NSString stringWithFormat:@"最近游玩显示 %@ 条", limit];
            [sheet addOptionWithTitle:title
                             selected:(card.options.recentLimit == limit.integerValue)
                          destructive:NO
                              handler:^{
                __strong typeof(weakSelf) self = weakSelf;
                if (self == nil) return;
                [self changeRecentLimitOfCardID:cardID to:limit.integerValue];
            }];
        }
    }
    if (!isPluginCard && card.kind == A2HomeCardKindShortcutCustom) {
        [sheet addOptionWithTitle:@"编辑卡片（标题 / 图标 / 跳转）…"
                         selected:NO
                      destructive:NO
                          handler:^{
            __strong typeof(weakSelf) self = weakSelf;
            if (self == nil) return;
            [self presentHomePickerWithReplacingCardID:cardID];
        }];
    }
    if (card.kind == A2HomeCardKindGreeting) {
        [sheet addOptionWithTitle:@"编辑问候文案…"
                         selected:(card.options.greetingMode == A2HomeGreetingModeText)
                      destructive:NO
                          handler:^{
            __strong typeof(weakSelf) self = weakSelf;
            if (self == nil) return;
            [self editGreetingTextForCardID:cardID];
        }];
    }
    [sheet addOptionWithTitle:@"移除卡片"
                     selected:NO
                  destructive:YES
                      handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (self == nil) return;
        [self confirmRemoveCardID:cardID];
    }];
    [sheet presentFrom:self];
}

- (void)changeSizeOfCardID:(NSString *)cardID to:(A2HomeCardSize)size {
    A2HomeProfile *profile = [_homeDocument activeProfile];
    A2HomeCard *card = [profile cardWithID:cardID];
    if (card == nil || card.size == size) return;
    card.size = size;

    if (profile.layout == A2HomeLayoutModeFree) {
        // 自由布局：改大后可能压到邻居 ⇒ 用新跨度重算自己的坐标（只动自己）。
        NSInteger columns = MAX((NSInteger)1, _homeGridView.currentColumnCount);
        A2HomeSpan span = A2HomeSpanCompressedToColumns(card.span, columns);
        NSInteger column = card.column;
        NSInteger row = card.row;
        NSArray<A2HomePlacement *> *placements =
            [A2HomePacker freeDisplayPlacementsForCards:profile.cards columns:columns];
        NSSet<NSNumber *> *occupied =
            [A2HomePacker occupiedIndexesForPlacements:placements
                                          excludingID:card.cardID
                                              columns:columns];
        [A2HomePacker nearestFreeColumn:&column row:&row
                                forSpan:span columns:columns occupied:occupied];
        card.hasPosition = YES;
        card.column = column;
        card.row = row;
    }
    [self refreshHomeGrid];
    [self commitHomeDocumentChange];
    [A2Log log:@"[A2-HOME] 改尺寸：『%@』→ %@", A2HomeKindDisplayName(card.kind),
                A2HomeCardSizeToken(size)];
}

- (void)presentCardAppearanceMenuForCardID:(NSString *)cardID {
    if (A2HomeStore.shared.unifiedCardStyle) {
        [A2Toast show:@"当前由「统一卡片外观」控制；去 设置 → 外观 关闭后可单卡设置" inView:self.view];
        return;
    }
    A2HomeCard *card = [[_homeDocument activeProfile] cardWithID:cardID];
    if (card == nil) return;
    A2HomeCardOptions *options = card.options;
    __weak typeof(self) weakSelf = self;

    A2OptionSheet *sheet =
        [A2OptionSheet sheetWithTitle:@"外观 / 字体"
                              message:@"圆角、透明度、字体、字号只影响这一张卡"];

    CGFloat currentCorner = (options.cardCornerRadius > 0) ? options.cardCornerRadius : 12.0;
    for (NSNumber *value in @[@8, @12, @16, @20, @28]) {
        [sheet addOptionWithTitle:[NSString stringWithFormat:@"圆角 %@pt", value]
                         selected:(ABS(currentCorner - value.doubleValue) < 0.5)
                      destructive:NO
                          handler:^{
            __strong typeof(weakSelf) self = weakSelf;
            if (self == nil) return;
            [self changeCornerRadiusOfCardID:cardID to:value.doubleValue];
        }];
    }

    CGFloat currentOpacity = (options.cardOpacity > 0) ? options.cardOpacity : 1.0;
    for (NSNumber *value in @[@1.0, @0.9, @0.8, @0.7, @0.6]) {
        [sheet addOptionWithTitle:[NSString stringWithFormat:@"透明度 %d%%",
                                   (int)(value.doubleValue * 100.0 + 0.5)]
                         selected:(ABS(currentOpacity - value.doubleValue) < 0.01)
                      destructive:NO
                          handler:^{
            __strong typeof(weakSelf) self = weakSelf;
            if (self == nil) return;
            [self changeOpacityOfCardID:cardID to:value.doubleValue];
        }];
    }

    NSArray<NSArray<NSString *> *> *fonts = @[
        @[@"system", @"字体 系统"],
        @[@"rounded", @"字体 圆体"],
        @[@"serif", @"字体 衬线"],
        @[@"mono", @"字体 等宽"],
    ];
    NSString *currentDesign = options.fontDesign.length ? options.fontDesign : @"system";
    for (NSArray<NSString *> *item in fonts) {
        [sheet addOptionWithTitle:item[1]
                         selected:[currentDesign isEqualToString:item[0]]
                      destructive:NO
                          handler:^{
            __strong typeof(weakSelf) self = weakSelf;
            if (self == nil) return;
            [self changeFontDesignOfCardID:cardID to:item[0]];
        }];
    }

    CGFloat currentScale = (options.fontScale > 0) ? options.fontScale : 1.0;
    NSArray<NSArray *> *scales = @[
        @[@0.85, @"字号 小"], @[@1.0, @"字号 标准"],
        @[@1.15, @"字号 大"], @[@1.3, @"字号 特大"],
    ];
    for (NSArray *item in scales) {
        NSNumber *scale = item[0];
        NSString *title = item[1];
        [sheet addOptionWithTitle:title
                         selected:(ABS(currentScale - scale.doubleValue) < 0.01)
                      destructive:NO
                          handler:^{
            __strong typeof(weakSelf) self = weakSelf;
            if (self == nil) return;
            [self changeFontScaleOfCardID:cardID to:scale.doubleValue];
        }];
    }
    [sheet presentFrom:self];
}

- (void)changeCornerRadiusOfCardID:(NSString *)cardID to:(CGFloat)radius {
    A2HomeCard *card = [[_homeDocument activeProfile] cardWithID:cardID];
    if (card == nil) return;
    card.options.cardCornerRadius = radius;
    [self refreshHomeGrid];
    [self commitHomeDocumentChange];
    [A2Log log:@"[A2-HOME] 卡片圆角 → %.0fpt", radius];
}

- (void)changeOpacityOfCardID:(NSString *)cardID to:(CGFloat)opacity {
    A2HomeCard *card = [[_homeDocument activeProfile] cardWithID:cardID];
    if (card == nil) return;
    card.options.cardOpacity = opacity;
    [self refreshHomeGrid];
    [self commitHomeDocumentChange];
    [A2Log log:@"[A2-HOME] 卡片透明度 → %.0f%%", opacity * 100.0];
}

- (void)changeFontDesignOfCardID:(NSString *)cardID to:(NSString *)design {
    A2HomeCard *card = [[_homeDocument activeProfile] cardWithID:cardID];
    if (card == nil) return;
    card.options.fontDesign = [design isEqualToString:@"system"] ? @"" : design;
    [self refreshHomeGrid];
    [self commitHomeDocumentChange];
    [A2Log log:@"[A2-HOME] 卡片字体 → %@", design];
}

- (void)changeFontScaleOfCardID:(NSString *)cardID to:(CGFloat)scale {
    A2HomeCard *card = [[_homeDocument activeProfile] cardWithID:cardID];
    if (card == nil) return;
    card.options.fontScale = scale;
    [self refreshHomeGrid];
    [self commitHomeDocumentChange];
    [A2Log log:@"[A2-HOME] 卡片字号 → %.2f×", scale];
}

- (void)changeRecentLimitOfCardID:(NSString *)cardID to:(NSInteger)limit {
    A2HomeCard *card = [[_homeDocument activeProfile] cardWithID:cardID];
    if (card == nil || card.options.recentLimit == limit) return;
    card.options.recentLimit = limit;
    [self refreshHomeGrid];
    [self commitHomeDocumentChange];
    [A2Log log:@"[A2-HOME] 最近游玩条数 → %ld", (long)limit];
}

- (void)editGreetingTextForCardID:(NSString *)cardID {
    A2HomeCard *card = [[_homeDocument activeProfile] cardWithID:cardID];
    if (card == nil) return;
    __weak typeof(self) weakSelf = self;
    A2InputDialog *dialog = [A2InputDialog dialogWithTitle:@"问候文案"
                                                   message:@"留空则回到自动问候"
                                                     label:@"文案（最多 120 字）"
                                               initialText:card.options.greetingText];
    dialog.onFinish = ^(BOOL committed, NSString *text) {
        __strong typeof(weakSelf) self = weakSelf;
        if (self == nil || !committed) return;
        A2HomeCard *editing = [[self.homeDocument activeProfile] cardWithID:cardID];
        if (editing == nil) return;
        NSString *trimmed =
            [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        editing.options.greetingText = trimmed.length > 120 ? [trimmed substringToIndex:120] : trimmed;
        editing.options.greetingMode = trimmed.length > 0 ? A2HomeGreetingModeText : A2HomeGreetingModeAuto;
        [self refreshHomeGrid];
        [self commitHomeDocumentChange];
        [A2Log log:@"[A2-HOME] 问候文案已更新（%lu 字）",
                    (unsigned long)editing.options.greetingText.length];
    };
    [dialog presentFrom:self];
}

- (void)confirmRemoveCardID:(NSString *)cardID {
    A2HomeCard *card = [[_homeDocument activeProfile] cardWithID:cardID];
    if (card != nil) [self confirmRemoveHomeCard:card];
}

- (void)removeCardID:(NSString *)cardID {
    A2HomeCard *card = [[_homeDocument activeProfile] cardWithID:cardID];
    if (card != nil) [self removeHomeCard:card];
}

- (void)activateHomeCard:(A2HomeCard *)card {
    if (card == nil) return;

    // 插件卡：内容归插件（卡片来源层），本版没有插件运行时 ⇒ 只能如实说明。
    // 这一段必须在 switch 之前：插件卡的载体是「自定义卡片」类型，
    // 走进去只会得到「跳转目标不可用」这种与事实不符的提示。
    if (card.pluginId.length > 0 && card.contributionId.length > 0) {
        [A2Log criterion:@"[A2-HOME] 插件卡激活：plugin=%@ contribution=%@（本版无插件运行时）",
         card.pluginId, card.contributionId];
        [A2Toast show:@"插件卡片暂不支持（需要 P3 运行时）" inView:self.view];
        return;
    }

    switch (card.kind) {
        case A2HomeCardKindShortcutVersion:
        case A2HomeCardKindPinnedVersions:
        case A2HomeCardKindRecent: {
            // 这三类都是「启动某个版本」：引用解析不到就软失败提示，绝不删卡。
            if (card.target == nil) { [self openVersions]; return; }
            A2HomeResolvedTarget *resolved =
                [A2HomeRuntime.shared resolveTarget:card.target kind:card.kind];
            if (!resolved.isUsable || resolved.version == nil) {
                [A2Toast show:(resolved.message.length > 0 ? resolved.message : @"这个版本已经不在了")
                       inView:self.view];
                return;
            }
            [self activateHomeVersion:resolved.version];
            return;
        }
        case A2HomeCardKindShortcutWorld:
        case A2HomeCardKindShortcutServer:
        case A2HomeCardKindPinnedWorlds:
        case A2HomeCardKindPinnedServers:
            // 存档 / 服务器的真实入口本版还没有（与右栏「文件管理尚未接入」同一口径）。
            [A2Toast show:@"存档 / 服务器管理尚未接入" inView:self.view];
            return;
        case A2HomeCardKindGreeting:
        case A2HomeCardKindCalendar:
            return;   // 纯展示卡：点本体不跳转
        case A2HomeCardKindShortcutCustom: {
            NSString *reason = nil;
            if (![card.options isJumpUsableWithReason:&reason]) {
                [A2Toast show:(reason.length > 0 ? reason : @"这张卡的跳转目标不可用")
                       inView:self.view];
                return;
            }
            [self jumpToHomePage:card.options.jumpPage urlString:card.options.jumpURLString];
            return;
        }
        default:
            break;
    }

    // 走到这里 = 本版没有对应快捷入口的卡（插件卡）。只如实说明，不假装执行。
    [A2Log criterion:@"[A2-HOME] 卡片激活暂不支持：kind=%ld（插件卡）", (long)card.kind];
    [A2Toast show:@"插件卡片暂不支持（需要 P3 运行时）" inView:self.view];
}

- (void)jumpToHomePage:(A2HomeJumpPage)page urlString:(nullable NSString *)urlString {
    switch (page) {
        case A2HomeJumpPageVersions:        [self openVersions]; return;
        case A2HomeJumpPageVersionSettings: [self openVersionSettings]; return;
        case A2HomeJumpPageDownload:        [self openDownload]; return;
        case A2HomeJumpPageAccount:         [self openAccount]; return;
        case A2HomeJumpPageMultiplayer:     [self openMultiplayer]; return;
        case A2HomeJumpPageFiles:           [self openFiles]; return;
        case A2HomeJumpPageSettings:        [self openSettings]; return;
        case A2HomeJumpPageUnknown:         break;
    }

    // 网址卡：只认 http/https（白名单在 A2HomeWebURLFromString 里，这里不重复判 scheme）。
    NSURL *url = A2HomeWebURLFromString(urlString);
    if (url != nil) {
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
        return;
    }
    [A2Toast show:@"这张卡的跳转目标不可用" inView:self.view];
}

/// 网格里「启动某个版本」的唯一落点：切换当前版本 → 复用本 VC 的 launchGame。
/// 不新造启动链：看门狗、[A2-LAUNCH] 判据行、A2LaunchSession 全部沿用现成那份。
- (void)activateHomeVersion:(A2Version *)version {
    if (version == nil) return;
    if (version != A2VersionManager.shared.currentVersion) {
        // 切不过去就停在这里说清楚 —— 不能拿「上一个版本」假装启动了用户点的那一个。
        if (![A2VersionManager.shared selectCurrentVersion:version]) {
            [A2Toast show:@"这个版本当前不可用（可能已损坏或被删除）" inView:self.view];
            return;
        }
    }
    [self launchGame];
}

- (void)confirmRemoveHomeCard:(A2HomeCard *)card {
    if (card == nil) return;
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"移除卡片"
                                            message:[NSString stringWithFormat:
                       @"「%@」会从当前方案里删掉，之后可以用「＋ 卡片」重新加回来。",
                       A2HomeKindDisplayName(card.kind)]
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"移除"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) self = weakSelf;
        if (self == nil) return;
        [self removeHomeCard:card];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

/// 移除一张卡：只改内存里的方案 + 走 A2HomeStore 的合并窗口落盘。
/// 特意**不**新增存储能力 —— 方案本来就是 store 管的那一篇文档。
- (void)removeHomeCard:(A2HomeCard *)card {
    A2HomeProfile *profile = _homeDocument.activeProfile;
    NSUInteger index = [profile.cards indexOfObjectIdenticalTo:card];
    if (index == NSNotFound) return;

    [profile.cards removeObjectAtIndex:index];
    [_homeGridView reloadCards];
    [self commitHomeDocumentChange];
    [A2Log log:@"[A2-HOME] 移除卡片 kind=%@，剩余 %lu 张",
                A2HomeCardKindToken(card.kind), (unsigned long)profile.cards.count];
}

- (BOOL)ensureHomeWritable {
    if (!A2HomeStore.shared.isReadOnly) return YES;
    [A2Toast show:@"此布局由更新版本的 Air2 创建，当前版本只能查看" inView:self.view];
    [A2Log criterion:@"[A2-HOME] 只读模式，拒绝进入编辑 / 结构改动"];
    return NO;
}

- (void)commitHomeDocumentChange {
    if (_homeDocument == nil) return;
    if (A2HomeStore.shared.isReadOnly) {
        _homeGridView.bannerText = @"当前布局只读：改动不会保存";
        [A2Log criterion:@"[A2-HOME] 只读模式，拒绝写入布局改动"];
        return;
    }
    [A2HomeStore.shared scheduleSaveDocument:_homeDocument];
}

#pragma mark 主页设置（布局 / 方案 / 导入导出 / 恢复默认）

- (void)presentHomeMoreMenu {
    if (_homeDocument == nil) return;
    A2HomeProfile *profile = [_homeDocument activeProfile];
    if (profile == nil) return;
    BOOL freeLayout = (profile.layout == A2HomeLayoutModeFree);
    __weak typeof(self) weakSelf = self;

    A2OptionSheet *sheet =
        [A2OptionSheet sheetWithTitle:@"主页"
                              message:[NSString stringWithFormat:@"方案『%@』· %lu 张卡",
                                       profile.name ?: @"默认", (unsigned long)profile.cards.count]];
    [sheet addOptionWithTitle:@"布局：网格（顺序即布局）"
                     selected:!freeLayout
                  destructive:NO
                      handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (self == nil) return;
        [self setHomeLayoutMode:A2HomeLayoutModeGrid];
    }];
    [sheet addOptionWithTitle:@"布局：自由（存坐标）"
                     selected:freeLayout
                  destructive:NO
                      handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (self == nil) return;
        [self setHomeLayoutMode:A2HomeLayoutModeFree];
    }];
    [sheet addOptionWithTitle:@"布局方案…" selected:NO destructive:NO handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (self == nil) return;
        [self presentHomeProfileMenu];
    }];
    [sheet addOptionWithTitle:@"导出为 JSON…" selected:NO destructive:NO handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (self == nil) return;
        [self exportHomeLayout];
    }];
    [sheet addOptionWithTitle:@"从 JSON 导入…" selected:NO destructive:NO handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (self == nil) return;
        [self importHomeLayout];
    }];
    [sheet addOptionWithTitle:@"恢复默认布局" selected:NO destructive:YES handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (self == nil) return;
        [self confirmRestoreDefaultHome];
    }];
    [sheet presentFrom:self];
}

- (void)setHomeLayoutMode:(A2HomeLayoutMode)mode {
    if (![self ensureHomeWritable]) return;
    A2HomeProfile *profile = [_homeDocument activeProfile];
    if (profile == nil || profile.layout == mode) return;
    if (mode == A2HomeLayoutModeFree) {
        // 网格 → 自由：按最宽列数把当前顺序播种成坐标（与设备无关，窄屏切也不会压成一列）。
        [A2HomePacker seedFreePositionsForCards:profile.cards columns:A2HomeMaxColumns];
        [A2Log log:@"[A2-HOME] 切自由布局：为 %lu 张卡初始化坐标",
                    (unsigned long)profile.cards.count];
    } else {
        [A2Log log:@"[A2-HOME] 切网格布局：坐标不再写出（顺序即布局）"];
    }
    profile.layout = mode;
    [self refreshHomeGrid];
    [self commitHomeDocumentChange];
}

- (void)presentHomeProfileMenu {
    A2HomeDocument *document = _homeDocument;
    if (document == nil) return;
    __weak typeof(self) weakSelf = self;
    A2OptionSheet *sheet =
        [A2OptionSheet sheetWithTitle:@"布局方案"
                              message:@"切换 / 新建 / 重命名 / 删除；至少要保留一个方案"];
    for (A2HomeProfile *profile in document.profiles) {
        NSString *profileID = profile.profileID;
        NSString *title = [NSString stringWithFormat:@"%@（%lu 张卡）",
                                                      profile.name ?: @"默认",
                                                      (unsigned long)profile.cards.count];
        [sheet addOptionWithTitle:title
                         selected:[profileID isEqualToString:document.activeProfileID]
                      destructive:NO
                          handler:^{
            __strong typeof(weakSelf) self = weakSelf;
            if (self == nil) return;
            [self selectHomeProfileID:profileID];
        }];
    }
    [sheet addOptionWithTitle:@"新建方案（复制当前）" selected:NO destructive:NO handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (self == nil) return;
        [self createHomeProfile];
    }];
    [sheet addOptionWithTitle:@"重命名当前方案…" selected:NO destructive:NO handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (self == nil) return;
        [self renameCurrentHomeProfile];
    }];
    if (document.profiles.count > 1) {
        [sheet addOptionWithTitle:@"删除当前方案" selected:NO destructive:YES handler:^{
            __strong typeof(weakSelf) self = weakSelf;
            if (self == nil) return;
            [self deleteCurrentHomeProfile];
        }];
    }
    [sheet presentFrom:self];
}

- (void)selectHomeProfileID:(NSString *)profileID {
    A2HomeDocument *document = _homeDocument;
    if (document == nil || profileID.length == 0) return;
    A2HomeProfile *profile = [document profileWithID:profileID];
    if (profile == nil) return;
    document.activeProfileID = profileID;
    [self refreshHomeGrid];
    [self commitHomeDocumentChange];
    [A2Log log:@"[A2-HOME] 切换方案 → 『%@』（%lu 张卡）", profile.name ?: @"默认",
                (unsigned long)profile.cards.count];
}

- (void)createHomeProfile {
    if (![self ensureHomeWritable]) return;
    A2HomeDocument *document = _homeDocument;
    if (document == nil) return;
    __weak typeof(self) weakSelf = self;
    A2InputDialog *dialog = [A2InputDialog dialogWithTitle:@"新建方案"
                                                   message:@"会复制当前方案的卡片"
                                                     label:@"方案名"
                                               initialText:nil];
    dialog.onFinish = ^(BOOL committed, NSString *text) {
        __strong typeof(weakSelf) self = weakSelf;
        if (self == nil || !committed) return;
        A2HomeProfile *profile = [self.homeDocument addProfileNamed:text];
        if (profile == nil) return;
        self.homeDocument.activeProfileID = profile.profileID;
        [self refreshHomeGrid];
        [self commitHomeDocumentChange];
        [A2Log log:@"[A2-HOME] 新建方案『%@』（方案共 %lu 个）",
                    profile.name ?: @"默认", (unsigned long)self.homeDocument.profiles.count];
    };
    [dialog presentFrom:self];
}

- (void)renameCurrentHomeProfile {
    if (![self ensureHomeWritable]) return;
    A2HomeProfile *profile = [_homeDocument activeProfile];
    if (profile == nil) return;
    __weak typeof(self) weakSelf = self;
    A2InputDialog *dialog = [A2InputDialog dialogWithTitle:@"重命名方案"
                                                   message:nil
                                                     label:@"方案名"
                                               initialText:profile.name];
    dialog.onFinish = ^(BOOL committed, NSString *text) {
        __strong typeof(weakSelf) self = weakSelf;
        if (self == nil || !committed) return;
        NSString *trimmed =
            [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (trimmed.length == 0) return;
        A2HomeProfile *editing = [self.homeDocument activeProfile];
        editing.name = trimmed;
        [self refreshHomeGrid];
        [self commitHomeDocumentChange];
        [A2Log log:@"[A2-HOME] 方案改名 → 『%@』", trimmed];
    };
    [dialog presentFrom:self];
}

- (void)deleteCurrentHomeProfile {
    if (![self ensureHomeWritable]) return;
    A2HomeDocument *document = _homeDocument;
    A2HomeProfile *profile = [document activeProfile];
    if (profile == nil) return;
    if (![document removeProfileWithID:profile.profileID]) {
        [A2Toast show:@"至少要保留一个方案" inView:self.view];
        return;
    }
    [self refreshHomeGrid];
    [self commitHomeDocumentChange];
    [A2Log log:@"[A2-HOME] 删除方案『%@』（剩 %lu 个）", profile.name ?: @"默认",
                (unsigned long)document.profiles.count];
}

- (void)confirmRestoreDefaultHome {
    A2HomeProfile *profile = [_homeDocument activeProfile];
    if (profile == nil) return;
    __weak typeof(self) weakSelf = self;
    A2OptionSheet *sheet =
        [A2OptionSheet sheetWithTitle:@"恢复默认布局"
                              message:[NSString stringWithFormat:
        @"方案『%@』的卡片会换成默认那套；其它方案不受影响。原配置备份为 home-layout.bak.json",
        profile.name ?: @"默认"]];
    [sheet addOptionWithTitle:@"恢复默认" selected:NO destructive:YES handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (self == nil) return;
        [self restoreDefaultHome];
    }];
    [sheet presentFrom:self];
}

- (void)restoreDefaultHome {
    if (![self ensureHomeWritable]) return;
    A2HomeProfile *profile = [_homeDocument activeProfile];
    if (profile == nil) return;
    NSError *error = nil;
    // 只重置当前方案的内容：多方案下整篇重置等于把别的布局一起删了。
    if (![A2HomeStore.shared restoreDefaultContentOfProfile:profile.profileID
                                                inDocument:_homeDocument
                                                     error:&error]) {
        [A2Toast show:(error.localizedDescription ?: @"恢复默认失败") inView:self.view];
        return;
    }
    _homeGridView.editing = NO;
    [self updateHomeEditButtonAppearance];
    [self refreshHomeGrid];
    [A2Toast show:@"已恢复默认卡片" inView:self.view];
    [A2Log log:@"[A2-HOME] 恢复默认：方案『%@』→ %lu 张默认卡（其它方案不动）",
                profile.name ?: @"默认", (unsigned long)profile.cards.count];
}

#pragma mark 导出 / 导入

- (void)exportHomeLayout {
    NSError *error = nil;
    NSURL *url = [A2HomeStore.shared exportDocument:_homeDocument error:&error];
    if (url == nil) {
        [A2Toast show:(error.localizedDescription ?: @"导出失败") inView:self.view];
        return;
    }
    UIActivityViewController *activity =
        [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
    activity.popoverPresentationController.sourceView = _homeMoreButton ?: self.view;
    activity.popoverPresentationController.sourceRect = _homeMoreButton.bounds;
    [self presentViewController:activity animated:YES completion:nil];
}

- (void)importHomeLayout {
    if (![self ensureHomeWritable]) return;
    // 只收 JSON：导入走同一套 normalize，版本号更高时明确拒绝、不动现有配置。
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeJSON] asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *url = urls.firstObject;
    if (url == nil) return;
    NSString *message = nil;
    A2HomeDocument *updated = nil;
    A2HomeImportOutcome outcome =
        [A2HomeStore.shared importFromURL:url message:&message document:&updated];
    if (outcome == A2HomeImportOutcomeOK && updated != nil) {
        _homeDocument = updated;
        [self refreshHomeGrid];
    }
    [A2Toast show:(message.length > 0 ? message : @"导入未完成") inView:self.view];
}

/// 设置页把一张插件卡加进 / 移出布局之后：重读文档、重画网格。
/// 只碰网格自己那份文档 —— 经典模式没有网格，一个视图也不动。
- (void)handleHomeDocumentChanged:(NSNotification *)note {
    (void)note;
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self handleHomeDocumentChanged:nil]; });
        return;
    }
    if (_homeGridView == nil) return;
    // 盘上那份才是事实（设置页已经写完了），所以重新读，而不是就地改内存。
    _homeDocument = [A2HomeStore.shared loadDocument];
    [self refreshHomeGrid];
}

- (void)handleHomeSettingsChanged:(NSNotification *)note {
    NSString *key = note.userInfo[A2SettingsChangedKeyKey];
    BOOL isGrid = [key isEqualToString:A2HomeSettingsKeyGridEnabled];
    BOOL isCardStyle = [key hasPrefix:@"home.card."];
    if (!isGrid && !isCardStyle) return;
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self handleHomeSettingsChanged:note]; });
        return;
    }
    if (isCardStyle) {
        // 统一外观 / 全局圆角透明度字体字号变了：重读当前方案并重画卡片。
        [self refreshHomeGrid];
        return;
    }
    // 热应用：建 / 拆内容区，再按新的落点重画插件分区（不用杀进程）。
    [self refreshHomeGridMode];
    [self reloadPluginInsertions];
    [self applyTheme];
}

#pragma mark - A2HomeGridViewDelegate

- (void)homeGridViewDidRequestAddCard:(A2HomeGridView *)gridView {
    [self presentHomeCardPicker];
}

- (void)homeGridViewDidRequestEnterEditing:(A2HomeGridView *)gridView {
    if (![self ensureHomeWritable]) return;
    if (!_homeGridView.isEditing) {
        [self toggleHomeGridEditing];
        [A2Log log:@"[A2-HOME] 长按卡片 → 进入编辑态"];
    }
}

- (void)homeGridView:(A2HomeGridView *)gridView didActivateCard:(A2HomeCard *)card {
    [self activateHomeCard:card];
}

- (void)homeGridView:(A2HomeGridView *)gridView didActivateVersion:(A2Version *)version {
    [self activateHomeVersion:version];
}

- (void)homeGridView:(A2HomeGridView *)gridView didRequestMenuForCard:(A2HomeCard *)card {
    [self presentCardMenuForCardID:card.cardID];
}

- (void)homeGridViewDidChangeLayout:(A2HomeGridView *)gridView {
    // profile.cards / 坐标已由网格就地更新（显示坐标不落盘），这里只负责保存。
    [self commitHomeDocumentChange];
}

#pragma mark ① 账号段

- (UIButton *)homeActionButtonWithSymbol:(NSString *)symbol
                                  action:(SEL)action
                             accessibility:(NSString *)accessibility {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightMedium];
    [button setImage:[UIImage systemImageNamed:symbol withConfiguration:cfg]
            forState:UIControlStateNormal];
    button.accessibilityLabel = accessibility;
    button.tag = 700;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [button.widthAnchor constraintEqualToConstant:A2MinTouchTarget].active = YES;
    [button.heightAnchor constraintEqualToConstant:A2MinTouchTarget].active = YES;
    return button;
}

- (void)buildAccountSection {
    _accountSection = [[UIView alloc] initWithFrame:CGRectZero];
    _accountSection.translatesAutoresizingMaskIntoConstraints = NO;

    // 六个动作：前两行是主页网格（编辑/加卡、更多），第三行是全局入口。
    // 不再挂顶栏 —— 顶栏没有标题后，按钮会显得“乱飘”；放进账户卡左侧，
    // 头像块自然被推到右边，两侧也不再空。
    _homeEditButton = [self homeActionButtonWithSymbol:@"square.and.pencil"
                                                action:@selector(toggleHomeGridEditing)
                                           accessibility:@"编辑主页"];
    _homeAddButton = [self homeActionButtonWithSymbol:@"plus"
                                               action:@selector(presentHomeCardPicker)
                                          accessibility:@"添加卡片"];
    _homeMoreButton = [self homeActionButtonWithSymbol:@"ellipsis.circle"
                                                action:@selector(presentHomeMoreMenu)
                                           accessibility:@"主页设置"];
    UIButton *accountButton = [self homeActionButtonWithSymbol:@"person.crop.circle"
                                                       action:@selector(openAccount)
                                                  accessibility:@"账户"];
    UIButton *downloadButton = [self homeActionButtonWithSymbol:@"arrow.down.circle"
                                                        action:@selector(openDownload)
                                                   accessibility:@"下载"];
    UIButton *settingsButton = [self homeActionButtonWithSymbol:@"gearshape"
                                                       action:@selector(openSettings)
                                                  accessibility:@"设置"];

    // 固定 2 列 × 3 行（横 2 个、竖 3 个）。
    // 间距 4，给右侧账户块留出足够宽度；不再按屏宽切 3 列。
    NSArray<NSArray<UIButton *> *> *rows =
        @[@[_homeEditButton, _homeAddButton],
          @[_homeMoreButton, accountButton],
          @[downloadButton, settingsButton]];

    UIStackView *actionGrid = [[UIStackView alloc] initWithArrangedSubviews:@[]];
    actionGrid.translatesAutoresizingMaskIntoConstraints = NO;
    actionGrid.axis = UILayoutConstraintAxisVertical;
    actionGrid.spacing = 4.0;
    actionGrid.alignment = UIStackViewAlignmentLeading;
    for (NSArray<UIButton *> *rowButtons in rows) {
        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:rowButtons];
        row.translatesAutoresizingMaskIntoConstraints = NO;
        row.axis = UILayoutConstraintAxisHorizontal;
        row.spacing = 4.0;
        [actionGrid addArrangedSubview:row];
    }

    // 账户块：头像 / 名字 / 类型；整体放在动作网格右侧，块内仍然居中。
    UIControl *accountBlock = [[UIControl alloc] initWithFrame:CGRectZero];
    accountBlock.translatesAutoresizingMaskIntoConstraints = NO;
    [accountBlock addTarget:self action:@selector(openAccount)
           forControlEvents:UIControlEventTouchUpInside];
    [accountBlock setContentHuggingPriority:1 forAxis:UILayoutConstraintAxisHorizontal];

    // 有账号：显示皮肤头像；无账号：显示「＋」
    _avatarView = [[A2SkinHeadView alloc] initWithFrame:CGRectZero];
    _avatarView.translatesAutoresizingMaskIntoConstraints = NO;

    _plusLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _plusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _plusLabel.text = @"＋";
    _plusLabel.font = [UIFont systemFontOfSize:44 weight:UIFontWeightLight];
    _plusLabel.textAlignment = NSTextAlignmentCenter;
    _plusLabel.hidden = YES;

    _accountNameLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _accountNameLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _accountNameLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    _accountNameLabel.textAlignment = NSTextAlignmentCenter;
    _accountNameLabel.text = @"添加账号";

    _accountTypeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _accountTypeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _accountTypeLabel.font = [A2Typography caption];
    _accountTypeLabel.textAlignment = NSTextAlignmentCenter;
    _accountTypeLabel.hidden = YES;

    [accountBlock addSubview:_avatarView];
    [accountBlock addSubview:_plusLabel];
    [accountBlock addSubview:_accountNameLabel];
    [accountBlock addSubview:_accountTypeLabel];

    [NSLayoutConstraint activateConstraints:@[
        [_avatarView.topAnchor constraintEqualToAnchor:accountBlock.topAnchor],
        [_avatarView.centerXAnchor constraintEqualToAnchor:accountBlock.centerXAnchor],
        [_avatarView.widthAnchor constraintEqualToConstant:64],
        [_avatarView.heightAnchor constraintEqualToConstant:64],

        [_plusLabel.centerXAnchor constraintEqualToAnchor:accountBlock.centerXAnchor],
        [_plusLabel.centerYAnchor constraintEqualToAnchor:accountBlock.topAnchor
                                                 constant:36],

        [_accountNameLabel.topAnchor constraintEqualToAnchor:accountBlock.topAnchor
                                                    constant:76],
        [_accountNameLabel.leadingAnchor constraintEqualToAnchor:accountBlock.leadingAnchor],
        [_accountNameLabel.trailingAnchor constraintEqualToAnchor:accountBlock.trailingAnchor],

        [_accountTypeLabel.topAnchor constraintEqualToAnchor:_accountNameLabel.bottomAnchor
                                                    constant:2],
        [_accountTypeLabel.leadingAnchor constraintEqualToAnchor:accountBlock.leadingAnchor],
        [_accountTypeLabel.trailingAnchor constraintEqualToAnchor:accountBlock.trailingAnchor],
        [_accountTypeLabel.bottomAnchor constraintEqualToAnchor:accountBlock.bottomAnchor],
    ]];

    UIStackView *line = [[UIStackView alloc] initWithArrangedSubviews:@[actionGrid, accountBlock]];
    line.translatesAutoresizingMaskIntoConstraints = NO;
    line.axis = UILayoutConstraintAxisHorizontal;
    line.alignment = UIStackViewAlignmentCenter;
    line.spacing = 8.0;
    [_accountSection addSubview:line];

    [NSLayoutConstraint activateConstraints:@[
        [line.topAnchor constraintEqualToAnchor:_accountSection.topAnchor],
        [line.bottomAnchor constraintEqualToAnchor:_accountSection.bottomAnchor],
        [line.leadingAnchor constraintEqualToAnchor:_accountSection.leadingAnchor],
        [line.trailingAnchor constraintEqualToAnchor:_accountSection.trailingAnchor],
    ]];
}

#pragma mark ② 版本段

- (void)buildVersionSection {
    _versionSection = [[UIControl alloc] initWithFrame:CGRectZero];
    _versionSection.translatesAutoresizingMaskIntoConstraints = NO;
    [_versionSection addTarget:self action:@selector(a2_openVersionsFrom:)
              forControlEvents:UIControlEventTouchUpInside];

    // 版本图标（草方块）
    _versionIcon = [[UIImageView alloc] initWithFrame:CGRectZero];
    _versionIcon.translatesAutoresizingMaskIntoConstraints = NO;
    _versionIcon.contentMode = UIViewContentModeScaleAspectFit;
    _versionIcon.image = [UIImage systemImageNamed:@"cube.fill"];
    _versionIcon.layer.cornerRadius = A2RadiusS;
    _versionIcon.layer.cornerCurve = kCACornerCurveContinuous;
    _versionIcon.clipsToBounds = YES;

    _versionNameLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _versionNameLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _versionNameLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    _versionNameLabel.text = @"未选择版本";
    _versionNameLabel.numberOfLines = 1;
    _versionNameLabel.lineBreakMode = NSLineBreakByTruncatingTail;

    _versionMetaLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _versionMetaLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _versionMetaLabel.font = [A2Typography caption];
    _versionMetaLabel.text = @"点击进入版本管理";
    _versionMetaLabel.numberOfLines = 1;
    _versionMetaLabel.lineBreakMode = NSLineBreakByTruncatingTail;

    UIStackView *textStack = [[UIStackView alloc] initWithArrangedSubviews:
                              @[_versionNameLabel, _versionMetaLabel]];
    textStack.translatesAutoresizingMaskIntoConstraints = NO;
    textStack.axis = UILayoutConstraintAxisVertical;
    textStack.spacing = 1;

    // 齿轮：进入版本设置
    _versionGear = [UIButton buttonWithType:UIButtonTypeSystem];
    _versionGear.translatesAutoresizingMaskIntoConstraints = NO;
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIFontWeightRegular];
    [_versionGear setImage:[UIImage systemImageNamed:@"gearshape.fill" withConfiguration:cfg]
                  forState:UIControlStateNormal];
    [_versionGear addTarget:self action:@selector(a2_openVersionSettingsFrom:)
           forControlEvents:UIControlEventTouchUpInside];

    [_versionSection addSubview:_versionIcon];
    [_versionSection addSubview:textStack];
    [_versionSection addSubview:_versionGear];

    [NSLayoutConstraint activateConstraints:@[
        [_versionIcon.leadingAnchor constraintEqualToAnchor:_versionSection.leadingAnchor],
        [_versionIcon.centerYAnchor constraintEqualToAnchor:_versionSection.centerYAnchor],
        [_versionIcon.widthAnchor constraintEqualToConstant:36],
        [_versionIcon.heightAnchor constraintEqualToConstant:36],
        [_versionIcon.topAnchor constraintEqualToAnchor:_versionSection.topAnchor],
        [_versionIcon.bottomAnchor constraintEqualToAnchor:_versionSection.bottomAnchor],

        [textStack.leadingAnchor constraintEqualToAnchor:_versionIcon.trailingAnchor
                                                constant:A2SpaceM],
        [textStack.centerYAnchor constraintEqualToAnchor:_versionSection.centerYAnchor],
        [textStack.trailingAnchor constraintLessThanOrEqualToAnchor:_versionGear.leadingAnchor
                                                           constant:-A2SpaceS],

        [_versionGear.trailingAnchor constraintEqualToAnchor:_versionSection.trailingAnchor],
        [_versionGear.centerYAnchor constraintEqualToAnchor:_versionSection.centerYAnchor],
        [_versionGear.widthAnchor constraintEqualToConstant:36],
        [_versionGear.heightAnchor constraintEqualToConstant:36],
    ]];
}

#pragma mark ③ 操作段

- (void)buildLaunchSection {
    _launchButton = [[A2PrimaryButton alloc] initWithTitle:@"启动游戏" style:A2ButtonStylePrimary];
    _launchButton.minHeight = A2ButtonHeight;
    _launchButton.icon = [UIImage systemImageNamed:@"play.fill"];
    // 主卡在右栏里是内容撑高，不是把按钮拉长：按钮只占标准 52pt。
    // 之前只给 minHeight，UIStackView 会把剩余高度全塞给它，横屏上变成一块巨板。
    [_launchButton.heightAnchor constraintEqualToConstant:A2ButtonHeight].active = YES;
    [_launchButton addTarget:self action:@selector(launchGame)
            forControlEvents:UIControlEventTouchUpInside];
}

#pragma mark - 数据刷新

- (void)refreshCurrentVersionUI {
    A2Version *current = A2VersionManager.shared.currentVersion;
    if (!current) {
        _versionNameLabel.text = @"未选择版本";
        _versionMetaLabel.text = @"点右下角进入版本管理";
        return;
    }

    _versionNameLabel.text = current.name;

    // 版本图标优先顺序：
    //   1. 用户自定义图标（.air_version/VersionIcon.png）
    //   2. 加载器图标（Fabric/Forge/NeoForge/Quilt/OptiFine 的品牌图）
    //   3. 草方块（原版）
    NSString *iconPath = [current.launcherDataPath stringByAppendingPathComponent:@"VersionIcon.png"];
    UIImage *icon = nil;

    if (iconPath.length && [NSFileManager.defaultManager fileExistsAtPath:iconPath]) {
        icon = [UIImage imageWithContentsOfFile:iconPath];
    }
    if (!icon && current.loaderInfo.length) {
        icon = [A2Icon loaderIconForLoaderInfo:current.loaderInfo];
    }
    if (!icon) {
        icon = [A2Icon vanillaIcon];
    }

    if (icon) {
        _versionIcon.image = icon;
        _versionIcon.backgroundColor = UIColor.clearColor;
    }

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    [parts addObject:current.loaderInfo.length ? current.loaderInfo : @"原版"];
    // 隔离矩阵：显示生效档位名（完全共享 / 低…自定义），后面带项数由版本页展开。
    NSString *isolationText = current.isolationPlan.hasAnyIsolation
        ? A2IsolationPresetDisplayName(current.isolationPlan.preset)
        : @"完全共享";
    [parts addObject:[NSString stringWithFormat:@"隔离·%@", isolationText]];
    // 主界面要能看出游戏数据放在哪个目录 —— 只给名字（如 minecraft），
    // 不给整条长路径（那条路径在版本管理左栏的副标题里）。
    [parts addObject:[NSString stringWithFormat:@"目录·%@", A2GamePath.gameHomeDisplayName]];
    _versionMetaLabel.text = [parts componentsJoinedByString:@" · "];
}

/// 刷新账号段。
///
/// 未登录时显示「＋」大图标 + 「添加账号」（对应 ZL2 截图的空状态），
/// 有账号时显示皮肤头像 + 名字 + 账号类型。
- (void)refreshAccountUI {
    A2Account *acc = A2AccountManager.shared.currentAccount;
    if (!acc) {
        _avatarView.hidden = YES;
        _plusLabel.hidden = NO;
        _accountNameLabel.text = @"添加账号";
        _accountTypeLabel.hidden = YES;
        return;
    }

    _avatarView.hidden = NO;
    _plusLabel.hidden = YES;
    _accountTypeLabel.hidden = NO;

    _avatarView.skinPath = acc.skinPath;
    _avatarView.fallbackText = acc.username;
    _accountNameLabel.text = acc.username;
    _accountTypeLabel.text = acc.typeDisplayName;

    // 本地没有皮肤时按需拉一次；拉到后只更新头像，不整块重刷（避免递归）。
    if (acc.skinPath.length == 0) {
        __weak typeof(self) weakSelf = self;
        [A2AccountManager.shared ensureSkinForAccount:acc completion:^(A2Account *a) {
            __strong typeof(weakSelf) self = weakSelf;
            if (a.skinPath.length) self->_avatarView.skinPath = a.skinPath;
        }];
    }
}

#pragma mark 文字链接

- (UIButton *)makeTextLink:(NSString *)title action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    b.tag = 705;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

#pragma mark - 动作与导航

- (void)launchGame {
    [self launchGameWithInstanceGuardApproved:NO];
}

- (void)launchGameWithInstanceGuardApproved:(BOOL)guardApproved {
    BOOL chainOn = [A2LaunchSession runtimeChainEnabled];
    A2Version *cur = A2VersionManager.shared.currentVersion;
    // ★点下去第一行就要有★：开关状态 + 当前版本，免得“点了没反应、日志也没有”。
    [A2Log log:@"[A2-LAUNCH] tap：启动链开关=%@ 版本=%@ guardApproved=%@",
                 chainOn ? @"开" : @"关", cur.name ?: @"(未选版本)",
                 guardApproved ? @"是" : @"否"];

    // 插件 guard 是同步等待（内部会泵主 RunLoop），用户连点会重入 launchGame。
    // 守卫期间 / 已进入启动链后都直接忽略后续 tap，避免多份拒绝提示和 UIKit 重入。
    if (self.launchTapGate.guardInFlight || self.launchTapGate.launchInFlight) {
        [A2Log criterion:@"[A2-LAUNCH] 已在守卫/启动中，忽略重复点击"];
        return;
    }

    // P4：主页「启动游戏」就是真正的“打开实例”。必须在任何启动/重启动作之前
    // 问完 instance.guard；拒绝就停在这里，不建 VM、也不重启启动器。
    if (cur != nil && !guardApproved) {
        if (![self.launchTapGate beginGuard]) {
            [A2Log criterion:@"[A2-LAUNCH] 守卫已在评估中，忽略重复点击"];
            return;
        }
        self.launchButton.loading = YES;
        BOOL allowed = [A2PluginJSRuntimeHost evaluateInstanceGuardEvent:@"onBeforeOpen"
                                                                 version:cur
                                                                 changes:@{}
                                                                    from:self];
        [self.launchTapGate finishGuard];
        if (!allowed) {
            self.launchButton.loading = NO;
            [A2Log criterion:@"[A2-LAUNCH] 实例守卫拒绝 ⇒ 停止启动 %@",
             cur.name ?: @"(未选版本)"];
            return;
        }
    } else if (guardApproved) {
        [A2Log criterion:@"[A2-LAUNCH] 重启后继续启动：onBeforeOpen 已在重启前通过"];
    }

    if (![self.launchTapGate beginLaunch]) {
        [A2Log criterion:@"[A2-LAUNCH] 已有启动在飞，忽略重复点击"];
        return;
    }

    // ★[A2-RELAUNCH]★ 进程内 JVM 只能建一次。游戏退出后 JVM 还在，
    //   再走 JNI_CreateJavaVM 必然失败 ⇒ 自动重启启动器，重启后接着启动。
    if ([A2LauncherRelaunch requiresRestartBeforeGameLaunch]) {
        self.launchButton.loading = YES;
        [A2Log criterion:@"[A2-LAUNCH] JVM 已存在 ⇒ 自动重启启动器（重启后自动启动游戏）"];
        [A2Toast show:@"正在重启启动器以再次进入游戏…" inView:self.view];
        [A2LauncherRelaunch restartAndLaunchGameAfterRelaunch];
        return;
    }

    _launchButton.loading = YES;

    __block BOOL finished = NO;
    __weak typeof(self) weakSelf = self;
    // ★看门狗★：链在后台队列里跑（建 VM 可能卡住），不能无限转圈 ——
    //   90 秒还没回来就如实收尾并提示；最后一步看上面那条 [A2-CHAIN]/[A2-LAUNCH] 行。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(90 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (finished) return;
        [A2Log log:@"[A2-LAUNCH] ★看门狗：90 秒未返回★（最后一步见上一条 [A2-CHAIN]/[A2-LAUNCH] 判据行）"];
        weakSelf.launchButton.loading = NO;
        [A2Toast show:@"启动链 90 秒没有返回，已停止等待（详情见日志）" inView:weakSelf.view];
    });

    // 自研启动链默认关 ⇒ 结果恒为「未启用」，下面仍弹原来那句提示，**开箱行为不变**。
    [A2LaunchSession startCurrentVersionWithCompletion:^(A2LaunchSessionResult *result) {
        finished = YES;
        [self.launchTapGate finishLaunch];
        self.launchButton.loading = NO;
        if (result.started) {
            // ★2026-10-18★ 启动成功 ⇒ 不再弹提示（游戏视图会整屏盖上来）；
            //   只记一行日志，方便判据。
            [A2Log log:@"[A2-LAUNCH] 启动链完成，已交棒给游戏视图（不再弹提示）"];
            return;
        }
        if ([result.message hasPrefix:@"自研启动链未启用"]) {
            // 保持与「未接入」时代完全一致的过渡文案（链未启用时零行为变化）。
            [A2Toast show:@"启动流程尚未接入" inView:self.view];
        } else {
            [A2Toast show:result.message inView:self.view];
        }
    }];
}

- (void)pushScreen:(UIViewController *)vc style:(A2TransitionStyle)style {
    if (self.lastTapPointValid) {
        [A2NavigationController setNextZoomOrigin:self.lastTapWindowPoint];
    }
    if ([self.navigationController isKindOfClass:A2NavigationController.class]) {
        [(A2NavigationController *)self.navigationController pushViewController:vc
                                                                     transition:style
                                                                       fromView:self.lastTapSourceView
                                                                       animated:YES];
    } else {
        // ★没有导航栈时：从被点的卡片放大呈现（iOS 桌面观感）★
        //   之前这里是右滑，观感上就是"从右边冒出来"，用户明确指出过。
        [vc a2_presentZoomFrom:self.lastTapSourceView presenter:self];
    }
}

- (void)openAccount {
    [self pushScreen:[[A2AccountViewController alloc] init] style:A2TransitionStyleZoom];
}

- (void)a2_recordTapSource:(UITapGestureRecognizer *)g {
    CGPoint pInView = [g locationInView:g.view];
    if (g.view.window != nil) {
        self.lastTapWindowPoint = [g.view convertPoint:pInView toView:g.view.window];
        self.lastTapPointValid = YES;
    }
    UIView *v = [g.view hitTest:pInView withEvent:nil];
    if ([v isKindOfClass:UIControl.class]) {      // 按钮等控件：直接用它自己
        self.lastTapSourceView = v;
        return;
    }
    UIView *card = v;
    // 往上找"卡片"：有圆角、或就是那个块的容器（最多 4 层）
    for (int i = 0; i < 4 && card.superview != nil; i++) {
        if (card.layer.cornerRadius > 4.0) break;
        card = card.superview;
    }
    self.lastTapSourceView = card ?: v;
}

- (void)openSettings {
    [self pushScreen:[[A2SettingsViewController alloc] init] style:A2TransitionStyleZoom];
}

- (void)openDownload {
    // 用标准的缩放淡入，不用从底部滑入。
    // 底部滑入适合模态小面板（比如选择器、确认框），
    // 而下载是个完整的页面，横屏下从底部推一整屏非常突兀。
    [self pushScreen:[[A2DownloadViewController alloc] init] style:A2TransitionStyleZoom];
}

- (void)openMultiplayer {
    // 确保联机模块已初始化
    [A2Multiplayer.shared initializeIfNeeded];
    A2MultiplayerViewController *vc = [[A2MultiplayerViewController alloc] init];
    [self pushScreen:vc style:A2TransitionStyleZoom];
}
- (void)openFiles       { [A2Toast show:@"文件管理尚未接入" inView:self.view]; }
/// ★2026-11-07★ 带 sender 的入口：把被点的卡片/齿轮当作放大转场的起始视图。
///   原来用无参 action，手势记录抢不到时序 ⇒ 转场拿不到来源 ⇒ 退回"中心放大"。
- (void)a2_openVersionsFrom:(id)sender {
    if ([sender isKindOfClass:UIView.class]) self.lastTapSourceView = sender;
    [self openVersions];
}

- (void)a2_openVersionSettingsFrom:(id)sender {
    if ([sender isKindOfClass:UIView.class]) self.lastTapSourceView = sender;
    [self openVersionSettings];
}

- (void)openVersionSettings {
    // 齿轮与「版本设置」进当前版本的单版本设置页（真实页面）。
    // 无版本时给提示，不进空页面；只有「游戏目录」进版本管理列表。
    A2Version *current = A2VersionManager.shared.currentVersion;
    if (!current) {
        [A2Toast show:@"还没有安装版本" inView:self.view];
        return;
    }
    [self pushScreen:[[A2VersionSettingsViewController alloc] initWithVersionName:current.name]
               style:A2TransitionStyleZoom];
}
/// 只有「游戏目录」进这里：版本管理列表。
- (void)openVersions {
    [self pushScreen:[[A2VersionListViewController alloc] init] style:A2TransitionStyleZoom];
}

@end

