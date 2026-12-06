//
//  A2ShaderOptionsViewController.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2ShaderOptionsViewController.h"
#import "A2ShaderPackOptionsDocument.h"
#import "A2ShaderPackOptionsWriter.h"
#import "A2ShaderOption.h"   // A2ShaderOption / A2ShaderOptionScreen / A2ShaderProfile
#import "A2ShaderpackPrefs.h"
#import "A2SettingsSection.h"
#import "A2SettingsRow.h"
#import "A2OptionSheet.h"
#import "A2Toast.h"
#import "A2ThemeManager.h"
#import "A2Metrics.h"
#import "A2Log.h"
#import <float.h>
#import <math.h>

#pragma mark - slider 配件

/// A2SettingsRow 的右侧只放一个自定义视图；slider + 数值标签装在这里。
/// 单独建类是为了让 UISlider 的 target 有落点，不往 VC 里塞一堆 tag。
@interface A2ShaderOptionSliderView : UIView
@property (nonatomic, strong) A2ShaderOption *option;
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) UILabel *valueLabel;
@property (nonatomic, copy, nullable) void (^onChange)(void);
- (void)applyTheme;
@end

@implementation A2ShaderOptionSliderView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    [self setContentHuggingPriority:UILayoutPriorityRequired
                            forAxis:UILayoutConstraintAxisHorizontal];
    [self setContentCompressionResistancePriority:UILayoutPriorityRequired
                                          forAxis:UILayoutConstraintAxisHorizontal];

    _slider = [[UISlider alloc] initWithFrame:CGRectZero];
    _slider.translatesAutoresizingMaskIntoConstraints = NO;
    _slider.continuous = YES;
    [_slider addTarget:self action:@selector(sliderChanged:)
      forControlEvents:UIControlEventValueChanged];

    _valueLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightRegular];
    _valueLabel.textAlignment = NSTextAlignmentRight;
    _valueLabel.numberOfLines = 1;
    _valueLabel.adjustsFontSizeToFitWidth = YES;
    _valueLabel.minimumScaleFactor = 0.7;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[_slider, _valueLabel]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 8;
    [self addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:self.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [self.heightAnchor constraintGreaterThanOrEqualToConstant:32],
        [_slider.widthAnchor constraintEqualToConstant:92],
        [_valueLabel.widthAnchor constraintEqualToConstant:64],
    ]];

    [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(themeChanged:)
                                              name:A2ThemeDidChangeNotification
                                            object:nil];
    [self applyTheme];
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)themeChanged:(NSNotification *)note {
    (void) note;
    [self applyTheme];
}

- (void)applyTheme {
    A2ColorScheme *scheme = A2ThemeManager.shared.scheme;
    self.slider.minimumTrackTintColor = scheme.cPrimary;
    self.slider.maximumTrackTintColor = [scheme.cOutlineVariant colorWithAlphaComponent:0.6];
    self.valueLabel.textColor = scheme.cOnSurfaceVariant;
}

- (void)setOption:(A2ShaderOption *)option {
    _option = option;
    self.slider.accessibilityLabel = option.displayName;

    if (option.discrete && option.choices.count > 1) {
        self.slider.minimumValue = 0;
        self.slider.maximumValue = (float)(option.choices.count - 1);
        NSUInteger index = 0;
        double current = option.numericValue;
        double nearest = DBL_MAX;
        for (NSUInteger i = 0; i < option.choices.count; i++) {
            double v = option.choices[i].doubleValue;
            double d = fabs(v - current);
            if (d < nearest) { nearest = d; index = i; }
        }
        self.slider.value = (float)index;
    } else {
        double lo = option.minValue;
        double hi = option.maxValue;
        if (!(hi > lo)) hi = lo + 1.0;
        self.slider.minimumValue = (float)lo;
        self.slider.maximumValue = (float)hi;
        self.slider.value = (float)MAX(lo, MIN(hi, option.numericValue));
    }
    [self updateValueLabel];
}

- (void)updateValueLabel {
    if (self.option.kind == A2ShaderOptionKindEnum ||
        (self.option.discrete && self.option.choices.count > 1)) {
        self.valueLabel.text = [self.option displayValue];
    } else {
        self.valueLabel.text = self.option.value;
    }
}

- (void)sliderChanged:(UISlider *)sender {
    A2ShaderOption *option = self.option;
    if (!option) return;

    if (option.discrete && option.choices.count > 1) {
        NSInteger index = (NSInteger)llround(sender.value);
        index = MAX(0, MIN((NSInteger)option.choices.count - 1, index));
        sender.value = (float)index;
        option.value = option.choices[(NSUInteger)index];
    } else {
        [option setNumericValue:sender.value];
        sender.value = (float)option.numericValue;
    }
    [self updateValueLabel];
    if (self.onChange) self.onChange();
}

@end

#pragma mark - 进度遮罩

/// 解析 / 写 64MB 包时覆盖整个页面：既显示进度，也阻断重复点击与返回。
@interface A2ShaderProgressView : UIView
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UILabel *messageLabel;
- (instancetype)initWithMessage:(NSString *)message;
@end

@implementation A2ShaderProgressView

- (instancetype)initWithMessage:(NSString *)message {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.28];

    UIView *card = [[UIView alloc] initWithFrame:CGRectZero];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = A2ThemeManager.shared.scheme.cSurfaceContainerHigh;
    card.layer.cornerRadius = A2RadiusXL;
    card.layer.cornerCurve = kCACornerCurveContinuous;

    _spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    _spinner.translatesAutoresizingMaskIntoConstraints = NO;
    _spinner.color = A2ThemeManager.shared.scheme.cPrimary;

    _messageLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _messageLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _messageLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    _messageLabel.textColor = A2ThemeManager.shared.scheme.cOnSurface;
    _messageLabel.textAlignment = NSTextAlignmentCenter;
    _messageLabel.numberOfLines = 2;
    _messageLabel.text = message;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[_spinner, _messageLabel]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = A2SpaceM;
    [card addSubview:stack];
    [self addSubview:card];

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:240],
        [card.heightAnchor constraintGreaterThanOrEqualToConstant:104],

        [stack.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
        [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:card.leadingAnchor constant:A2SpaceL],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:card.trailingAnchor constant:-A2SpaceL],
    ]];
    [_spinner startAnimating];
    return self;
}

@end

#pragma mark - VC

@interface A2ShaderOptionsViewController ()
@property (nonatomic, copy) NSString *packPath;
@property (nonatomic, strong, nullable) A2ShaderPackOptionsDocument *document;
@property (nonatomic, strong, nullable) UIButton *saveButton;
@property (nonatomic, strong, nullable) A2ShaderProgressView *progressView;
@property (nonatomic, strong) dispatch_queue_t workQueue;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, assign) NSUInteger loadGeneration;
@end

@implementation A2ShaderOptionsViewController

- (instancetype)initWithPackPath:(NSString *)packPath {
    self = [super init];
    if (!self) return nil;
    _packPath = [packPath copy] ?: @"";
    // 串行队列：同一个面板的解析/保存不会互相踩；UI 线程只负责最后展示。
    _workQueue = dispatch_queue_create("dev.airdevs.air2.shader-options", DISPATCH_QUEUE_SERIAL);
    return self;
}

- (void)viewDidLoad {
    self.pageTitle = @"光影包设置";
    [super viewDidLoad];
    if (!self.workQueue) {
        self.workQueue = dispatch_queue_create("dev.airdevs.air2.shader-options",
                                               DISPATCH_QUEUE_SERIAL);
    }

    __weak typeof(self) weakSelf = self;
    self.saveButton = [self addTrailingButtonWithSymbol:@"checkmark.circle.fill" action:^{
        [weakSelf saveAndStay];
    }];
    self.saveButton.hidden = YES;

    self.onBack = ^{
        __strong typeof(weakSelf) self = weakSelf;
        [self handleBackWithUnsavedPrompt];
    };

    [self beginLoadingDocument];
}

#pragma mark 进度

- (void)showProgress:(NSString *)message {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self showProgress:message];
        });
        return;
    }
    [self hideProgress];
    A2ShaderProgressView *progress = [[A2ShaderProgressView alloc] initWithMessage:message];
    [self.view addSubview:progress];
    [NSLayoutConstraint activateConstraints:@[
        [progress.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [progress.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [progress.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [progress.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];
    self.progressView = progress;
}

- (void)hideProgress {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self hideProgress];
        });
        return;
    }
    [self.progressView removeFromSuperview];
    self.progressView = nil;
}

#pragma mark 解析

- (void)beginLoadingDocument {
    self.document = nil;
    self.saveButton.hidden = YES;
    self.saveButton.enabled = NO;
    [self showProgress:@"正在解析光影包…"];

    NSString *path = self.packPath;
    NSUInteger generation = ++self.loadGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.workQueue, ^{
        NSError *error = nil;
        A2ShaderPackOptionsDocument *doc =
            [A2ShaderPackOptionsDocument documentWithPackPath:path error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || self.loadGeneration != generation) return;
            self.saveButton.enabled = YES;
            if (!doc) {
                self.document = nil;
                self.saveButton.hidden = YES;
                [self showError:error];
                [self hideProgress];
                return;
            }
            self.document = doc;
            self.saveButton.hidden = NO;
            [self rebuildUI];
            [self hideProgress];
            [A2Log log:@"[A2-SHADER-OPT] 解析 %@：%lu 项 / %lu 屏 / %lu 预设 / 隐藏 %lu",
                  doc.packName, (unsigned long)doc.options.count,
                  (unsigned long)doc.screens.count, (unsigned long)doc.profiles.count,
                  (unsigned long)doc.hiddenOptionCount];
        });
    });
}

- (void)clearContent {
    UIStackView *stack = self.contentStack;
    for (UIView *v in [stack.arrangedSubviews copy]) {
        [stack removeArrangedSubview:v];
        [v removeFromSuperview];
    }
}

- (void)showError:(NSError *)error {
    [self clearContent];
    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:@"无法读取光影包"];
    A2SettingsRow *row = [[A2SettingsRow alloc] init];
    row.symbolName = @"exclamationmark.triangle.fill";
    row.symbolColor = A2ThemeManager.shared.scheme.cError;
    row.title = error.localizedDescription ?: @"解析失败";
    row.subtitle = self.packPath.length ? self.packPath : @"尚未选择光影包";
    [section addRow:row];
    [self addSection:section];
}

#pragma mark 页面

- (void)rebuildUI {
    [self clearContent];
    A2ShaderPackOptionsDocument *doc = self.document;
    if (!doc) return;

    [self addSection:[self headerSection]];
    for (A2ShaderOptionScreen *screen in doc.screens) {
        if (screen.options.count == 0) continue;
        A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:screen.title];
        for (A2ShaderOption *option in screen.options) {
            [section addRow:[self rowForOption:option]];
        }
        [self addSection:section];
    }

    NSString *outputName = [A2ShaderPackOptionsWriter defaultOutputPathForPackPath:doc.packPath].lastPathComponent;
    A2SettingsSection *footer = [[A2SettingsSection alloc] initWithTitle:@"保存与生效"];
    footer.footerText = [NSString stringWithFormat:
        @"保存会生成副本 %@，原 zip 不改。保存后 A2ShaderpackPath 指向副本，游戏启动时会以 -Dmetallum.iris.pack 加载；下次启动生效。",
        outputName];
    [self addSection:footer];
}

- (A2SettingsSection *)headerSection {
    A2ShaderPackOptionsDocument *doc = self.document;
    A2SettingsSection *section = [[A2SettingsSection alloc] initWithTitle:@"当前光影包"];

    A2SettingsRow *packRow = [[A2SettingsRow alloc] init];
    packRow.symbolName = @"sun.max.fill";
    packRow.title = doc.packName;
    packRow.subtitle = doc.packPath;
    packRow.valueText = [NSString stringWithFormat:@"%lu 项 · %lu 屏",
                         (unsigned long)doc.options.count, (unsigned long)doc.screens.count];
    [section addRow:packRow];

    if (doc.profiles.count > 0) {
        A2SettingsRow *profileRow = [[A2SettingsRow alloc] init];
        profileRow.symbolName = @"wand.and.stars";
        profileRow.title = @"应用预设";
        profileRow.subtitle = @"profile.*：一次写入整组值，仍需保存";
        profileRow.accessory = A2SettingsRowAccessoryDisclosure;
        __weak typeof(self) weakSelf = self;
        profileRow.onTap = ^{
            __strong typeof(weakSelf) self = weakSelf;
            [self presentProfiles];
        };
        [section addRow:profileRow];
    }

    A2SettingsRow *saveRow = [[A2SettingsRow alloc] init];
    saveRow.symbolName = @"square.and.arrow.down";
    saveRow.title = @"保存为光影包副本";
    saveRow.subtitle = [NSString stringWithFormat:@"%@ · 保存后下次启动生效",
                        [A2ShaderPackOptionsWriter defaultOutputPathForPackPath:doc.packPath].lastPathComponent];
    saveRow.accessory = A2SettingsRowAccessoryDisclosure;
    __weak typeof(self) weakSelf = self;
    saveRow.onTap = ^{
        __strong typeof(weakSelf) self = weakSelf;
        [self saveAndStay];
    };
    [section addRow:saveRow];

    A2SettingsRow *resetRow = [[A2SettingsRow alloc] init];
    resetRow.symbolName = @"arrow.counterclockwise";
    resetRow.title = @"恢复默认";
    resetRow.subtitle = @"回到当前 zip 内的值；尚未写入副本";
    resetRow.destructive = YES;
    resetRow.onTap = ^{
        __strong typeof(weakSelf) self = weakSelf;
        [self.document resetAllToDefaults];
        [self rebuildUI];
        [A2Toast show:@"已恢复当前包内默认值（尚未保存）" inView:self.view];
    };
    [section addRow:resetRow];

    if (doc.warnings.count > 0 || doc.hiddenOptionCount > 0) {
        NSMutableArray<NSString *> *notes = [NSMutableArray array];
        if (doc.hiddenOptionCount > 0) {
            [notes addObject:[NSString stringWithFormat:@"%lu 个 screen 引用项在 GLSL 里找不到声明，已隐藏",
                              (unsigned long)doc.hiddenOptionCount]];
        }
        [notes addObjectsFromArray:doc.warnings];
        section.footerText = [notes componentsJoinedByString:@"\n"];
    }
    return section;
}

- (A2SettingsRow *)rowForOption:(A2ShaderOption *)option {
    A2SettingsRow *row = [[A2SettingsRow alloc] init];
    row.title = option.displayName.length ? option.displayName : option.name;
    row.subtitle = option.detail.length ? option.detail : option.name;
    __weak typeof(self) weakSelf = self;

    if (option.kind == A2ShaderOptionKindBoolean) {
        row.accessory = A2SettingsRowAccessorySwitch;
        row.on = option.booleanValue;
        row.onToggle = ^(BOOL isOn) {
            option.booleanValue = isOn;
        };
        return row;
    }

    if (option.kind == A2ShaderOptionKindEnum) {
        row.valueText = [option displayValue];
        row.accessory = A2SettingsRowAccessoryDisclosure;
        __weak A2SettingsRow *weakRow = row;
        row.onTap = ^{
            __strong typeof(weakSelf) self = weakSelf;
            A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:option.displayName
                                                         message:option.detail ?: option.name];
            for (NSString *choice in option.choices) {
                NSString *label = option.choiceLabels[choice] ?: choice;
                [sheet addOptionWithTitle:label
                                 selected:[choice isEqualToString:option.value]
                              destructive:NO
                                  handler:^{
                    option.value = choice;
                    weakRow.valueText = [option displayValue];
                }];
            }
            [sheet presentFrom:self];
        };
        return row;
    }

    A2ShaderOptionSliderView *sliderView =
        [[A2ShaderOptionSliderView alloc] initWithFrame:CGRectZero];
    sliderView.option = option;
    row.customAccessoryView = sliderView;
    return row;
}

#pragma mark 预设

- (void)presentProfiles {
    A2ShaderPackOptionsDocument *doc = self.document;
    if (doc.profiles.count == 0) return;
    A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"应用预设"
                                                 message:@"profile.* 会覆盖当前面板值；保存后才写入副本"];
    __weak typeof(self) weakSelf = self;
    for (A2ShaderProfile *profile in doc.profiles) {
        [sheet addOptionWithTitle:profile.displayName
                         selected:NO
                      destructive:NO
                          handler:^{
            __strong typeof(weakSelf) self = weakSelf;
            NSUInteger changed = [self.document applyProfile:profile];
            [self rebuildUI];
            [A2Toast show:[NSString stringWithFormat:@"已应用 %@（%lu 项，尚未保存）",
                           profile.displayName, (unsigned long)changed]
                   inView:self.view];
        }];
    }
    [sheet presentFrom:self];
}

#pragma mark 保存 / 返回

/// 只做文件与偏好写入，不碰 UI；必须在 workQueue 上调用。
- (nullable NSString *)writeCopyWithError:(NSError **)error
                             forDocument:(A2ShaderPackOptionsDocument *)doc {
    if (!doc) {
        if (error) {
            *error = [NSError errorWithDomain:A2ShaderPackOptionsErrorDomain
                                         code:A2ShaderPackOptionsErrorWriteFailed
                                     userInfo:@{NSLocalizedDescriptionKey: @"还没有解析到光影包"}];
        }
        return nil;
    }
    NSString *output = [A2ShaderPackOptionsWriter defaultOutputPathForPackPath:doc.packPath];
    if (![A2ShaderPackOptionsWriter writeDocument:doc toPath:output error:error]) return nil;

    [NSUserDefaults.standardUserDefaults setObject:output forKey:A2ShaderpackPathPrefKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    [A2Log log:@"[A2-SHADER-OPT] 已写副本 %@（改动 %lu 项；A2ShaderpackPath 已更新）",
          output.lastPathComponent, (unsigned long)doc.modifiedCount];
    return output;
}

/// 后台写副本 + 重新解析副本；主线程只收结果、重建 UI。
- (void)saveInBackgroundWithCompletion:(void (^ _Nullable)(BOOL saved,
                                                          NSString *output))completion {
    if (self.busy) return;
    A2ShaderPackOptionsDocument *doc = self.document;
    if (!doc || doc.modifiedCount == 0) {
        if (completion) completion(NO, nil);
        return;
    }

    self.busy = YES;
    self.saveButton.enabled = NO;
    [self showProgress:@"正在写入光影包副本…"];

    __weak typeof(self) weakSelf = self;
    dispatch_async(self.workQueue, ^{
        NSError *error = nil;
        NSString *output = [self writeCopyWithError:&error forDocument:doc];
        A2ShaderPackOptionsDocument *reloaded = nil;
        if (output) {
            reloaded = [A2ShaderPackOptionsDocument documentWithPackPath:output error:&error];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            self.busy = NO;
            self.saveButton.enabled = YES;

            if (!output) {
                [self hideProgress];
                [A2Toast show:[NSString stringWithFormat:@"保存失败：%@",
                               error.localizedDescription ?: @"未知错误"]
                       inView:self.view];
                if (completion) completion(NO, nil);
                return;
            }

            self.packPath = output;
            if (reloaded) {
                // 默认值变成「刚保存的值」，再改再存不会叠加错误。
                self.document = reloaded;
                self.saveButton.hidden = NO;
                [self rebuildUI];
            } else {
                self.document = nil;
                self.saveButton.hidden = YES;
                [self showError:error];
            }
            [self hideProgress];
            if (self.onPackSaved) self.onPackSaved(output);
            if (completion) completion(YES, output);
        });
    });
}

- (void)saveAndStay {
    A2ShaderPackOptionsDocument *doc = self.document;
    if (!doc) return;
    if (doc.modifiedCount == 0) {
        [A2Toast show:@"没有改动，无需保存" inView:self.view];
        return;
    }

    [self saveInBackgroundWithCompletion:^(BOOL saved, NSString *output) {
        if (!saved) return;
        if (self.document) {
            [A2Toast show:[NSString stringWithFormat:
                           @"已保存副本 %@（下次启动生效）",
                           output.lastPathComponent]
                   inView:self.view];
        } else {
            [A2Toast show:@"副本已写入，但重新读取失败（文件已保留）"
                   inView:self.view];
        }
    }];
}

- (void)handleBackWithUnsavedPrompt {
    if (self.busy) return;
    A2ShaderPackOptionsDocument *doc = self.document;
    if (!doc || doc.modifiedCount == 0) {
        [self leave];
        return;
    }

    A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"还有未保存的改动"
                                                 message:@"保存会生成 -a2opts.zip 副本；放弃则本次修改全部丢失。"
                                          ];
    __weak typeof(self) weakSelf = self;
    [sheet addOptionWithTitle:@"保存并返回" selected:NO destructive:NO handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        [self saveInBackgroundWithCompletion:^(BOOL saved, NSString *output) {
            if (!saved) return;   // 失败提示已经由 saveInBackground 弹出
            UIView *hostView = self.navigationController.view ?: self.view;
            [A2Toast show:[NSString stringWithFormat:
                           @"已保存副本 %@（下次启动生效）",
                           output.lastPathComponent]
                   inView:hostView];
            [self leave];
        }];
    }];
    [sheet addOptionWithTitle:@"放弃修改" selected:NO destructive:YES handler:^{
        __strong typeof(weakSelf) self = weakSelf;
        [self leave];
    }];
    [sheet addOptionWithTitle:@"取消" selected:NO destructive:NO handler:nil];
    [sheet presentFrom:self];
}

- (void)leave {
    if (self.navigationController) [self.navigationController popViewControllerAnimated:YES];
    else [self dismissViewControllerAnimated:YES completion:nil];
}

@end
