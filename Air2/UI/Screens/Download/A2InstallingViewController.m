//
//  A2InstallingViewController.m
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
//  安装进度页 —— 接真实的 A2GameInstaller，把阶段/进度映射到环形+线性+分步清单。
//

#import "A2InstallingViewController.h"
#import "A2GlassCard.h"
#import "A2PrimaryButton.h"
#import "A2RingProgress.h"
#import "A2ProgressBar.h"
#import "A2Toast.h"
#import "A2ThemeManager.h"
#import "A2ColorScheme.h"
#import "A2Typography.h"
#import "A2Metrics.h"
#import "A2GameInstaller.h"
#import "A2ModPackInstaller.h"
#import "A2DownloadTaskCenter.h"
#import "A2DownloadEngine.h"
#import "A2TaskLogOutput.h"
#import "A2TaskLogCard.h"
#import "A2VersionManager.h"
#import "A2ModLoaderAPI.h"
#import "A2Log.h"

#pragma mark - 步骤行

typedef NS_ENUM(NSInteger, A2InstallStepState) {
    A2InstallStepStateWaiting = 0,
    A2InstallStepStateActive,
    A2InstallStepStateDone,
    A2InstallStepStateSkipped,
};

/// 分步清单的一行：状态图标 + 阶段名 + 右侧百分比/说明。
@interface A2InstallStepRow : UIView
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *percentLabel;
@property (nonatomic, assign) A2InstallStepState state;
- (instancetype)initWithTitle:(NSString *)title;
- (void)applyState:(A2InstallStepState)state percentText:(NSString *)percentText;
- (void)applyTheme;
@end

@implementation A2InstallStepRow

- (instancetype)initWithTitle:(NSString *)title {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    self.translatesAutoresizingMaskIntoConstraints = NO;

    _iconView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _iconView.translatesAutoresizingMaskIntoConstraints = NO;
    _iconView.contentMode = UIViewContentModeScaleAspectFit;
    [self addSubview:_iconView];

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _titleLabel.text = title;
    _titleLabel.font = [A2Typography body];
    _titleLabel.numberOfLines = 1;
    [self addSubview:_titleLabel];

    _percentLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _percentLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _percentLabel.font = [A2Typography caption];
    _percentLabel.textAlignment = NSTextAlignmentRight;
    _percentLabel.numberOfLines = 1;
    [_percentLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                                  forAxis:UILayoutConstraintAxisHorizontal];
    [self addSubview:_percentLabel];

    [NSLayoutConstraint activateConstraints:@[
        [_iconView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_iconView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_iconView.widthAnchor constraintEqualToConstant:20],
        [_iconView.heightAnchor constraintEqualToConstant:20],

        [_titleLabel.leadingAnchor constraintEqualToAnchor:_iconView.trailingAnchor
                                                  constant:A2SpaceM],
        [_titleLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],

        [_percentLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:_titleLabel.trailingAnchor
                                                                 constant:A2SpaceS],
        [_percentLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_percentLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],

        [self.heightAnchor constraintEqualToConstant:28],
    ]];

    _state = A2InstallStepStateWaiting;
    [self applyTheme];
    return self;
}

- (void)applyState:(A2InstallStepState)state percentText:(NSString *)percentText {
    _state = state;
    _percentLabel.text = percentText;
    [self applyTheme];
}

- (void)applyTheme {
    A2ColorScheme *t = A2ThemeManager.shared.scheme;
    NSString *symbol = @"circle";
    UIColor *iconColor = t.cOutline;
    switch (_state) {
        case A2InstallStepStateWaiting:
            symbol = @"circle";
            iconColor = t.cOutline;
            break;
        case A2InstallStepStateActive:
            symbol = @"circle.lefthalf.filled";
            iconColor = t.cPrimary;
            break;
        case A2InstallStepStateDone:
            symbol = @"checkmark.circle.fill";
            iconColor = t.cSuccess;
            break;
        case A2InstallStepStateSkipped:
            symbol = @"minus.circle";
            iconColor = t.cOnSurfaceVariant;
            break;
    }
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium];
    _iconView.image = [UIImage systemImageNamed:symbol withConfiguration:cfg];
    _iconView.tintColor = iconColor;

    BOOL dimmed = (_state == A2InstallStepStateDone || _state == A2InstallStepStateSkipped);
    _titleLabel.textColor = dimmed ? t.cOnSurfaceVariant : t.cOnSurface;
    _percentLabel.textColor = (_state == A2InstallStepStateActive) ? t.cPrimary : t.cOnSurfaceVariant;
}

@end

#pragma mark - 安装页

@interface A2InstallingViewController ()

@property (nonatomic, copy) NSString *mcVersion;
@property (nonatomic, copy) NSString *versionName;
@property (nonatomic, strong, nullable) NSNumber *loaderType;
@property (nonatomic, copy, nullable) NSString *loaderVersion;

/// 任务中心里的安装任务 ID；页面只是这个任务的观察者，离开页面任务继续跑。
@property (nonatomic, copy, nullable) NSString *installTaskID;
/// 整合包模式：zip 路径（nil 表示普通安装）
@property (nonatomic, strong, nullable) NSNumber *apiType;
@property (nonatomic, copy, nullable) NSString *apiVersion;
@property (nonatomic, copy, nullable) NSString *modPackPath;
@property (nonatomic, assign) BOOL finished;

@property (nonatomic, strong) A2RingProgress *ring;
@property (nonatomic, strong) UILabel *stageLabel;
@property (nonatomic, strong) A2ProgressBar *progressBar;
@property (nonatomic, strong) NSMutableArray<A2InstallStepRow *> *stepRows;

@property (nonatomic, strong) A2PrimaryButton *cancelButton;

@property (nonatomic, strong) A2GlassCard *failureCard;
@property (nonatomic, strong) UILabel *failureDetailLabel;

@property (nonatomic, strong) A2GlassCard *successCard;

@property (nonatomic, assign) A2InstallStage currentStage;

// 安装日志卡片（A2InstallingViewController.m:250/335 使用 _logOutput/_logCard）
// —— 此前只写了使用点、漏了属性声明，导致 CI 报 “use of undeclared identifier”。
@property (nonatomic, strong) A2TaskLogOutput *logOutput;
@property (nonatomic, strong) A2TaskLogCard *logCard;

/// PCL 式“剩余文件”卡片：随批量引擎的单文件完成事件实时刷新。
@property (nonatomic, strong) A2GlassCard *fileCard;
@property (nonatomic, strong) UILabel *fileSummaryLabel;
@property (nonatomic, strong) UIStackView *fileRowsStack;
@property (nonatomic, strong) NSMutableArray<NSString *> *pendingFileNames;
@property (nonatomic, assign) NSUInteger batchDoneCount;
@property (nonatomic, assign) NSUInteger batchTotalCount;
@property (nonatomic, assign) BOOL fileRefreshScheduled;

/// 取消确认窗（reason 只用于 `[A2-INSTALL]` 日志：区分「点取消按钮」与「点返回」）。
- (void)confirmCancelWithReason:(NSString *)reason;

@end

@implementation A2InstallingViewController

/// 7 项阶段中文名，与 A2InstallStage 一一对应。
static NSArray<NSString *> *A2InstallStageTitles(void) {
    return @[
        @"获取版本清单",
        @"下载版本信息",
        @"下载客户端",
        @"下载依赖库",
        @"下载资源文件",
        @"安装模组加载器",
        @"完成安装",
    ];
}

- (instancetype)initWithMCVersion:(NSString *)mcVersion
                      versionName:(NSString *)versionName
                       loaderType:(NSNumber *)loaderType
                    loaderVersion:(NSString *)loaderVersion
                          apiType:(NSNumber *)apiType
                       apiVersion:(NSString *)apiVersion {
    self = [super init];
    if (!self) return nil;
    _mcVersion = [mcVersion copy];
    _versionName = [versionName copy];
    _loaderType = loaderType;
    _loaderVersion = [loaderVersion copy];
    _apiType = apiType;
    _apiVersion = [apiVersion copy];
    _stepRows = [NSMutableArray array];
    _currentStage = A2InstallStageFetchManifest;
    return self;
}

- (instancetype)initWithModPackPath:(NSString *)zipPath
                        versionName:(NSString *)versionName {
    self = [super initWithNibName:nil bundle:nil];
    if (!self) return nil;
    _mcVersion = @"";        // 整合包的 MC 版本从清单里解析
    _versionName = [versionName copy];
    _modPackPath = [zipPath copy];
    _stepRows = [NSMutableArray array];
    _currentStage = A2InstallStageFetchManifest;
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.pageTitle = _modPackPath.length ? @"安装整合包" : @"安装中";

    __weak typeof(self) weakSelf = self;
    self.onBack = ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (self.finished) {
            [self backToDownloadCenter];
        } else {
            // 返回不再等于取消：安装任务留在后台继续，可在「任务」里看进度。
            [self backgroundTapped];
        }
    };

    _logOutput = [[A2TaskLogOutput alloc] initWithTitle:[NSString stringWithFormat:@"安装 %@", _versionName]];
    _pendingFileNames = [NSMutableArray array];

    [self setupProgressCard];
    [self setupStepList];
    [self setupFileListCard];
    [self setupLogCard];
    [self setupCancelButton];
    [self setupFailureCard];
    [self setupSuccessCard];
    [self setupThemeObserver];

    [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(handleBatchFileEvent:)
                                              name:A2DownloadBatchItemDidFinishNotification
                                            object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(handleBatchStart:)
                                              name:A2DownloadBatchDidStartNotification
                                            object:nil];
    [self applyTheme];
    [self startInstall];
}

- (void)dealloc {
    // ★不取消安装★：安装器归 A2DownloadTaskCenter 持有，离开页面 = 后台继续。
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)setupThemeObserver {
    [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(handleThemeChanged:)
                                              name:A2ThemeDidChangeNotification
                                            object:nil];
}

- (void)handleThemeChanged:(NSNotification *)note {
    [self applyTheme];
}

#pragma mark - UI

- (void)setupProgressCard {
    A2GlassCard *card = [[A2GlassCard alloc] initWithFrame:CGRectZero];
    card.cornerRadius = A2RadiusXL;
    card.elevation = A2CardElevationLow;

    _ring = [[A2RingProgress alloc] initWithFrame:CGRectZero];
    _ring.translatesAutoresizingMaskIntoConstraints = NO;
    _ring.lineWidth = 7;
    _ring.centerText = @"0%";
    _ring.captionText = _versionName;

    _stageLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _stageLabel.font = [A2Typography titleLarge];
    _stageLabel.textAlignment = NSTextAlignmentCenter;
    _stageLabel.numberOfLines = 2;
    _stageLabel.text = @"正在准备…";

    _progressBar = [[A2ProgressBar alloc] initWithFrame:CGRectZero];
    _progressBar.translatesAutoresizingMaskIntoConstraints = NO;
    _progressBar.detailText = @"总进度 0%";

    // 环形进度要固定尺寸并居中，而堆栈 Fill 对齐会把子视图拉满宽度，
    // 两者冲突。用一个等宽的盒子包住环，盒子随堆栈撑满，环在盒内居中。
    UIView *ringBox = [[UIView alloc] initWithFrame:CGRectZero];
    ringBox.translatesAutoresizingMaskIntoConstraints = NO;
    [ringBox addSubview:_ring];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        ringBox, _stageLabel, _progressBar,
    ]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = A2SpaceM;
    stack.alignment = UIStackViewAlignmentFill;

    [card.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [ringBox.heightAnchor constraintEqualToConstant:140],
        [_ring.widthAnchor constraintEqualToConstant:140],
        [_ring.heightAnchor constraintEqualToConstant:140],
        [_ring.centerXAnchor constraintEqualToAnchor:ringBox.centerXAnchor],
        [_ring.centerYAnchor constraintEqualToAnchor:ringBox.centerYAnchor],

        [stack.topAnchor constraintEqualToAnchor:card.contentView.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:card.contentView.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:card.contentView.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:card.contentView.trailingAnchor],
    ]];

    [self addSection:card];
}

- (void)setupFileListCard {
    _fileCard = [[A2GlassCard alloc] initWithFrame:CGRectZero];
    _fileCard.cornerRadius = A2RadiusL;
    _fileCard.elevation = A2CardElevationLow;
    _fileCard.hidden = YES;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectZero];
    title.font = [A2Typography titleCard];
    title.text = @"下载文件";

    _fileSummaryLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _fileSummaryLabel.font = [A2Typography caption];
    _fileSummaryLabel.numberOfLines = 1;

    _fileRowsStack = [[UIStackView alloc] initWithFrame:CGRectZero];
    _fileRowsStack.axis = UILayoutConstraintAxisVertical;
    _fileRowsStack.spacing = 2;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:
                          @[title, _fileSummaryLabel, _fileRowsStack]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = A2SpaceS;
    stack.alignment = UIStackViewAlignmentFill;
    [_fileCard.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:_fileCard.contentView.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:_fileCard.contentView.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:_fileCard.contentView.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:_fileCard.contentView.trailingAnchor],
    ]];
    [self addSection:_fileCard];
}

- (void)handleBatchStart:(NSNotification *)note {
    NSDictionary *info = note.userInfo;
    if (!info) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self handleBatchStart:note];
        });
        return;
    }
    NSArray<NSString *> *names = info[A2DownloadBatchItemsKey];
    if (![names isKindOfClass:NSArray.class] || names.count == 0) return;
    [_pendingFileNames setArray:names];
    _batchDoneCount = 0;
    _batchTotalCount = names.count;
    _fileCard.hidden = NO;
    [self refreshFileList];
}

- (void)handleBatchFileEvent:(NSNotification *)note {
    NSDictionary *info = note.userInfo;
    if (!info) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self handleBatchFileEvent:note];
        });
        return;
    }

    _batchDoneCount = [info[A2DownloadBatchItemDoneCountKey] unsignedIntegerValue];
    _batchTotalCount = [info[A2DownloadBatchItemTotalCountKey] unsignedIntegerValue];
    NSUInteger index = [info[A2DownloadBatchItemIndexKey] unsignedIntegerValue];
    if (index < _pendingFileNames.count) {
        _pendingFileNames[index] = @"";
    }
    _fileCard.hidden = NO;

    if (_fileRefreshScheduled) return;
    _fileRefreshScheduled = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        self.fileRefreshScheduled = NO;
        [self refreshFileList];
    });
}

- (void)refreshFileList {
    if (_batchTotalCount == 0) return;
    NSUInteger remaining = (_batchDoneCount >= _batchTotalCount)
        ? 0 : (_batchTotalCount - _batchDoneCount);
    _fileSummaryLabel.text = remaining > 0
        ? [NSString stringWithFormat:@"剩余 %lu / 共 %lu 个文件",
           (unsigned long)remaining, (unsigned long)_batchTotalCount]
        : [NSString stringWithFormat:@"文件下载完成（共 %lu 个）",
           (unsigned long)_batchTotalCount];

    for (UIView *v in [_fileRowsStack.arrangedSubviews copy]) {
        [_fileRowsStack removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    A2ColorScheme *t = A2ThemeManager.shared.scheme;
    NSUInteger shown = 0;
    for (NSString *name in _pendingFileNames) {
        if (name.length == 0) continue;   // 已完成，行消失
        UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
        label.font = [A2Typography caption];
        label.lineBreakMode = NSLineBreakByTruncatingMiddle;
        label.numberOfLines = 1;
        label.text = [@"• " stringByAppendingString:name];
        label.textColor = t.cOnSurfaceVariant;
        [_fileRowsStack addArrangedSubview:label];
        if (++shown >= 5) break;
    }
    if (shown == 0) {
        UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
        label.font = [A2Typography caption];
        label.text = @"文件下载完成";
        label.textColor = t.cSuccess;
        [_fileRowsStack addArrangedSubview:label];
    }
}

- (void)setupLogCard {
    _logCard = [[A2TaskLogCard alloc] initWithFrame:CGRectZero];
    _logCard.logOutput = _logOutput;
    [self addSection:_logCard];

    // 日志区要占满剩余空间 —— 它是这个页面信息量最大的部分
    [NSLayoutConstraint activateConstraints:@[
        [_logCard.heightAnchor constraintGreaterThanOrEqualToConstant:140],
    ]];
}

- (void)setupStepList {
    A2GlassCard *card = [[A2GlassCard alloc] initWithFrame:CGRectZero];
    card.cornerRadius = A2RadiusL;
    card.elevation = A2CardElevationLow;

    UIStackView *stack = [[UIStackView alloc] initWithFrame:CGRectZero];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = A2SpaceS;

    BOOL hasLoader = (_loaderType != nil);
    NSArray<NSString *> *titles = A2InstallStageTitles();
    for (NSUInteger i = 0; i < titles.count; i++) {
        A2InstallStepRow *row = [[A2InstallStepRow alloc] initWithTitle:titles[i]];
        // 未选加载器时，加载器那项直接标注为跳过。
        if (!hasLoader && i == (NSUInteger)A2InstallStageInstallLoader) {
            [row applyState:A2InstallStepStateSkipped percentText:@"跳过（未选加载器）"];
        } else {
            [row applyState:A2InstallStepStateWaiting percentText:@"等待"];
        }
        [_stepRows addObject:row];
        [stack addArrangedSubview:row];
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

- (void)setupCancelButton {
    A2PrimaryButton *background =
        [[A2PrimaryButton alloc] initWithTitle:@"后台下载" style:A2ButtonStyleSecondary];
    background.icon = [UIImage systemImageNamed:@"arrow.down.circle"];
    [background addTarget:self action:@selector(backgroundTapped)
         forControlEvents:UIControlEventTouchUpInside];

    _cancelButton = [[A2PrimaryButton alloc] initWithTitle:@"取消安装" style:A2ButtonStyleSecondary];
    _cancelButton.icon = [UIImage systemImageNamed:@"xmark"];
    [_cancelButton addTarget:self action:@selector(confirmCancel)
            forControlEvents:UIControlEventTouchUpInside];

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[background, _cancelButton]];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = A2SpaceM;
    row.distribution = UIStackViewDistributionFillEqually;
    [row.heightAnchor constraintEqualToConstant:A2ButtonHeight].active = YES;
    [self addSection:row];
}

- (void)setupFailureCard {
    _failureCard = [[A2GlassCard alloc] initWithFrame:CGRectZero];
    _failureCard.cornerRadius = A2RadiusL;
    _failureCard.elevation = A2CardElevationLow;
    _failureCard.hidden = YES;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectZero];
    title.font = [A2Typography titleCard];
    title.textAlignment = NSTextAlignmentCenter;
    title.text = @"安装失败";

    _failureDetailLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _failureDetailLabel.font = [A2Typography caption];
    _failureDetailLabel.textAlignment = NSTextAlignmentCenter;
    _failureDetailLabel.numberOfLines = 0;

    A2PrimaryButton *retry = [[A2PrimaryButton alloc] initWithTitle:@"重试"
                                                              style:A2ButtonStylePrimary];
    [retry addTarget:self action:@selector(retryInstall)
     forControlEvents:UIControlEventTouchUpInside];

    A2PrimaryButton *back = [[A2PrimaryButton alloc] initWithTitle:@"返回"
                                                             style:A2ButtonStyleSecondary];
    [back addTarget:self action:@selector(backToDownloadCenter)
    forControlEvents:UIControlEventTouchUpInside];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        title, _failureDetailLabel, retry, back,
    ]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = A2SpaceM;
    stack.alignment = UIStackViewAlignmentFill;

    [_failureCard.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:_failureCard.contentView.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:_failureCard.contentView.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:_failureCard.contentView.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:_failureCard.contentView.trailingAnchor],
        [retry.heightAnchor constraintEqualToConstant:A2ButtonHeight],
        [back.heightAnchor constraintEqualToConstant:A2ButtonHeight],
    ]];

    [self addSection:_failureCard];
}

- (void)setupSuccessCard {
    _successCard = [[A2GlassCard alloc] initWithFrame:CGRectZero];
    _successCard.cornerRadius = A2RadiusL;
    _successCard.elevation = A2CardElevationLow;
    _successCard.hidden = YES;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectZero];
    title.font = [A2Typography titleCard];
    title.textAlignment = NSTextAlignmentCenter;
    title.text = @"安装成功";

    A2PrimaryButton *done = [[A2PrimaryButton alloc] initWithTitle:@"完成"
                                                             style:A2ButtonStylePrimary];
    done.icon = [UIImage systemImageNamed:@"checkmark"];
    [done addTarget:self action:@selector(doneTapped) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[title, done]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = A2SpaceM;
    stack.alignment = UIStackViewAlignmentFill;

    [_successCard.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:_successCard.contentView.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:_successCard.contentView.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:_successCard.contentView.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:_successCard.contentView.trailingAnchor],
        [done.heightAnchor constraintEqualToConstant:A2ButtonHeight],
    ]];

    [self addSection:_successCard];
}

#pragma mark - 安装

- (void)startInstall {
    A2DownloadTaskCenter *center = [A2DownloadTaskCenter shared];
    __weak typeof(self) weakSelf = self;

    // 整合包模式走另一条入口 —— 阶段映射到「下载资源」那一步。
    if (_modPackPath.length) {
        NSString *title = [NSString stringWithFormat:@"安装 %@",
                           _versionName.length ? _versionName : @"整合包"];
        NSString *taskID =
            [center enqueueModPackInstallWithTitle:title
                                         subtitle:@"整合包"
                                          zipPath:_modPackPath
                                      versionName:_versionName
                                  resourceVersion:_versionName
                                         progress:^(double progress, NSString *message) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            [self applyStage:A2InstallStageDownloadAssets progress:progress message:message];
        }
                                       completion:^(BOOL success, NSError *error) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            [self applyCompletion:success error:error];
        }];
        self.installTaskID = taskID;
        [A2Log log:@"download: 整合包安装已入队 task=%@", taskID];
        return;
    }

    A2InstallRequest *req = [A2InstallRequest new];
    req.mcVersion = _mcVersion;
    req.versionName = _versionName;
    req.loaderType = _loaderType;
    req.loaderVersion = _loaderVersion;
    req.apiModType = _apiType;
    req.apiModVersion = _apiVersion;
    req.gameHome = A2VersionManager.shared.gameHome;

    NSString *loaderName = _loaderType
        ? [A2ModLoaderAPI displayNameForType:(A2ModLoaderType)_loaderType.integerValue]
        : @"原版";
    NSString *meta = _loaderVersion.length
        ? [NSString stringWithFormat:@"%@ %@", loaderName, _loaderVersion]
        : loaderName;
    NSString *title = [NSString stringWithFormat:@"安装 %@",
                       _versionName.length ? _versionName : _mcVersion];

    NSString *taskID =
        [center enqueueGameInstallWithTitle:title
                                  subtitle:[NSString stringWithFormat:@"Minecraft %@", _mcVersion]
                                   request:req
                           resourceVersion:meta
                                  progress:^(A2InstallStage stage, double progress, NSString *message) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        [self applyStage:stage progress:progress message:message];
    }
                                completion:^(BOOL success, NSError *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        [self applyCompletion:success error:error];
    }];
    self.installTaskID = taskID;
    [A2Log log:@"download: 游戏安装已入队 task=%@ mc=%@", taskID, _mcVersion];
}

- (void)applyStage:(A2InstallStage)stage progress:(double)progress message:(NSString *)message {
    if (![NSThread isMainThread]) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf applyStage:stage progress:progress message:message];
        });
        return;
    }
    [self updateForStage:stage progress:progress message:message];
}

- (void)applyCompletion:(BOOL)success error:(NSError *)error {
    if (![NSThread isMainThread]) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf applyCompletion:success error:error];
        });
        return;
    }
    [self handleCompletion:success error:error];
}

/// 阶段的中文名（日志里用）
- (NSString *)stageDisplayName:(A2InstallStage)stage {
    switch (stage) {
        case A2InstallStageFetchManifest:     return @"[清单]";
        case A2InstallStageDownloadJSON:      return @"[版本信息]";
        case A2InstallStageDownloadJar:       return @"[客户端]";
        case A2InstallStageDownloadLibraries: return @"[依赖库]";
        case A2InstallStageDownloadAssets:    return @"[资源]";
        case A2InstallStageInstallLoader:     return @"[加载器]";
        case A2InstallStageFinalize:          return @"[收尾]";
        default:                              return @"[安装]";
    }
}

- (void)updateForStage:(A2InstallStage)stage progress:(double)progress message:(NSString *)message {
    _currentStage = stage;
    _stageLabel.text = message.length ? message : @"安装中…";
    [A2Log log:@"download: 安装阶段 %ld 进度 %.0f%% %@",
        (long)stage, progress * 100, message ?: @""];

    // 阶段切换时写一行明确的日志；阶段内的高频进度用覆盖式
    NSString *stageName = [self stageDisplayName:stage];
    if (message.length > 0) {
        [_logOutput appendProgress:[NSString stringWithFormat:@"%@ %@", stageName, message]];
    }

    double total = ((double)stage + progress) / (double)A2InstallStageCount;
    [_ring setProgress:total animated:YES];
    _ring.centerText = [NSString stringWithFormat:@"%.0f%%", total * 100];
    // 两个进度条都显示【总进度】（用户批注：这两个进度条改为显示总进度，
    // 而不是当前文件下载进度）。环形本来喂的就是 total；
    // 线性条原来喂的是当前阶段的 progress，所以显示「本阶段 15%」，
    // 现在同样喂 total，和环上的百分比一致。
    [_progressBar setProgress:total animated:YES];
    _progressBar.detailText = [NSString stringWithFormat:@"总进度 %.0f%%", total * 100];

    BOOL hasLoader = (_loaderType != nil);
    for (NSUInteger i = 0; i < _stepRows.count; i++) {
        A2InstallStepRow *row = _stepRows[i];
        if (!hasLoader && i == (NSUInteger)A2InstallStageInstallLoader) {
            [row applyState:A2InstallStepStateSkipped percentText:@"跳过（未选加载器）"];
        } else if (i < (NSUInteger)stage) {
            [row applyState:A2InstallStepStateDone percentText:@"完成"];
        } else if (i == (NSUInteger)stage) {
            [row applyState:A2InstallStepStateActive
                percentText:[NSString stringWithFormat:@"%.0f%%", progress * 100]];
        } else {
            [row applyState:A2InstallStepStateWaiting percentText:@"等待"];
        }
    }
}

- (void)handleCompletion:(BOOL)success error:(NSError *)error {
    if (success) {
        _finished = YES;
        self.pageTitle = @"安装完成";
        _stageLabel.text = @"安装完成";
        [_ring setProgress:1.0 animated:YES];
        _ring.centerText = @"100%";
        [_progressBar setProgress:1.0 animated:YES];
        _progressBar.detailText = @"100%";

        BOOL hasLoader = (_loaderType != nil);
        for (NSUInteger i = 0; i < _stepRows.count; i++) {
            A2InstallStepRow *row = _stepRows[i];
            if (!hasLoader && i == (NSUInteger)A2InstallStageInstallLoader) {
                [row applyState:A2InstallStepStateSkipped percentText:@"跳过（未选加载器）"];
            } else {
                [row applyState:A2InstallStepStateDone percentText:@"完成"];
            }
        }

        _cancelButton.hidden = YES;
        _failureCard.hidden = YES;
        _successCard.hidden = NO;

        UINotificationFeedbackGenerator *fb = [UINotificationFeedbackGenerator new];
        [fb notificationOccurred:UINotificationFeedbackTypeSuccess];

        [A2Log log:@"download: 安装完成 %@", _versionName];
        // 让版本管理页刷新，用户回到列表就能看到新版本。
        [A2VersionManager.shared reload];
    } else {
        self.pageTitle = @"安装失败";
        _stageLabel.text = error.localizedDescription ?: @"安装失败";
        _failureDetailLabel.text = error.localizedDescription ?: @"未知错误";
        _cancelButton.hidden = YES;
        _successCard.hidden = YES;
        _failureCard.hidden = NO;

        UINotificationFeedbackGenerator *fb = [UINotificationFeedbackGenerator new];
        [fb notificationOccurred:UINotificationFeedbackTypeError];

        [A2Log log:@"download: 安装失败 %@：%@",
            _versionName, error.localizedDescription ?: @"未知错误"];
    }
}

#pragma mark - 动作

- (void)retryInstall {
    [A2Log log:@"download: 重试安装 %@", _versionName];
    _finished = NO;
    _failureCard.hidden = YES;
    _successCard.hidden = YES;
    _cancelButton.hidden = NO;
    self.pageTitle = @"安装中";
    _stageLabel.text = @"正在重试…";

    BOOL hasLoader = (_loaderType != nil);
    for (NSUInteger i = 0; i < _stepRows.count; i++) {
        A2InstallStepRow *row = _stepRows[i];
        if (!hasLoader && i == (NSUInteger)A2InstallStageInstallLoader) {
            [row applyState:A2InstallStepStateSkipped percentText:@"跳过（未选加载器）"];
        } else {
            [row applyState:A2InstallStepStateWaiting percentText:@"等待"];
        }
    }
    [_ring setProgress:0 animated:NO];
    _ring.centerText = @"0%";
    [_progressBar setProgress:0 animated:NO];
    _progressBar.detailText = @"总进度 0%";

    if (_installTaskID.length > 0) {
        [[A2DownloadTaskCenter shared] retryTaskWithID:_installTaskID];
    } else {
        [self startInstall];
    }
}

- (void)confirmCancel {
    [self confirmCancelWithReason:@"cancel_button"];
}

/// 取消安装的确认窗。
///
/// ★不留空壳★（对照上游 b8ef87d 的思路，按本分支的页面结构实现）：
///   本页没有独立的进度弹窗组件，用户看到的那一个「取消」大按钮只可能来自这里
///   或启动链的等待窗，所以标题与正文都必须有实际内容：
///     · 两个都空 ⇒ 不弹（直接按取消处理）——宁可无提示，也不给一个只有「取消」的空窗；
///     · 只有一个空 ⇒ 补上另一项的默认文案；
///     · 每一条弹出路径都落一行 `[A2-INSTALL]`，写明原因与 title/message 实际值。
- (void)confirmCancelWithReason:(NSString *)reason {
    if (_finished) {
        [self backToDownloadCenter];
        return;
    }

    NSString *title = @"取消安装";
    NSString *message = @"已下载的文件会保留，下次可以继续。";
    title = [title stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    message = [message stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];

    if (title.length == 0 && message.length == 0) {
        [A2Log log:@"[A2-INSTALL] 取消确认窗不弹（标题与正文都为空，不留空壳）reason=%@ version=%@",
                    reason ?: @"?", _versionName ?: @"?"];
        if (_installTaskID.length > 0) {
            [[A2DownloadTaskCenter shared] cancelTaskWithID:_installTaskID];
        }
        [self.navigationController popViewControllerAnimated:YES];
        return;
    }
    if (title.length == 0) title = @"取消安装";
    if (message.length == 0) message = @"确定要取消本次安装吗？已下载的文件会保留。";

    [A2Log log:@"[A2-INSTALL] 弹出取消确认窗 reason=%@ version=%@ title=%@ message=%@",
                reason ?: @"?", _versionName ?: @"?", title, message];

    // 已经有弹窗在上层时不再叠一个（叠出来的第二个常常首帧空白，看起来就是空壳）。
    if (self.presentedViewController != nil) {
        [A2Log log:@"[A2-INSTALL] 已有弹窗在上层（%@）⇒ 本次不再弹取消确认窗 reason=%@",
                    NSStringFromClass(self.presentedViewController.class), reason ?: @"?"];
        return;
    }

    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:title
                                            message:message
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"继续安装"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消安装"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *a) {
        __weak typeof(self) weakSelf = self;
        [A2Log log:@"download: 取消安装 %@ task=%@",
                    weakSelf.versionName, weakSelf.installTaskID ?: @"-"];
        if (weakSelf.installTaskID.length > 0) {
            [[A2DownloadTaskCenter shared] cancelTaskWithID:weakSelf.installTaskID];
        }
        [weakSelf.navigationController popViewControllerAnimated:YES];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

/// 转入后台：安装器由任务中心持有，本页销毁不会取消任务。
- (void)backgroundTapped {
    [A2Log log:@"download: 安装转入后台 %@ task=%@",
                _versionName ?: @"?", _installTaskID ?: @"-"];
    UIView *host = self.navigationController.view ?: self.view;
    [A2Toast show:@"已转入后台下载，可在「任务」中查看" inView:host];
    [self backToDownloadCenter];
}

- (void)doneTapped {
    [self backToDownloadCenter];
}

/// 回到下载中心（链路：下载中心 → 选版 → 选项 → 安装）。
/// 下载中心现在是「容器 + 内层栈」：本页所在的这条栈由内层导航器承载，
/// 栈底就是当前分类的内容页（选版页），退到栈底即回到下载区首屏。
- (void)backToDownloadCenter {
    UINavigationController *nav = self.navigationController;
    if (!nav) {
        [self dismissViewControllerAnimated:YES completion:nil];
        return;
    }
    UIViewController *root = nav.viewControllers.firstObject;
    if (root && root != self) {
        [nav popToViewController:root animated:YES];
        return;
    }
    [nav popViewControllerAnimated:YES];
}

#pragma mark - 主题

- (void)applyTheme {
    [super applyTheme];
    A2ColorScheme *t = A2ThemeManager.shared.scheme;
    _stageLabel.textColor = t.cOnSurface;
    _fileSummaryLabel.textColor = t.cOnSurfaceVariant;
    for (A2InstallStepRow *row in _stepRows) {
        [row applyTheme];
    }
}

@end
