//
//  A2InputMappingEditor.m
//  Air2
//
//  按键映射编辑器实现。
//  ---------------------------------------------------------------------------
//  捕获键盘按键：重写 pressesBegan（第一响应者）
//  捕获手柄按键：临时启用 A2GamepadSource 的"捕获模式"（回调转给本 VC）
//  ---------------------------------------------------------------------------
#import "A2InputMappingEditor.h"
#import "A2BaseViewController.h"
#import "A2SettingsSection.h"
#import "A2SettingsRow.h"
#import "A2SettingsSection.h"
#import "A2OptionSheet.h"
#import "A2OptionSheet.h"
#import "A2InputMapping.h"
#import "A2InputDefs.h"
#import "A2InputEngine.h"
#import "A2InputSettings.h"
#import "A2ThemeManager.h"
#import "A2Typography.h"
#import "A2Metrics.h"
#import "A2Toast.h"
#import "A2Log.h"

/// 捕获模式：编辑器打开期间，手柄按键转发到这里（而不是输入引擎）
static A2InputMappingEditor *gCapturingEditor = nil;

/// 手柄捕获转发（A2GamepadSource 调用）：返回 YES 表示已被编辑器消费。
BOOL a2_gamepad_capture_forward(int code, int down) {
    if (!gCapturingEditor || down == 0) return NO;
    if (gCapturingEditor.chosenSource != A2InputSourceGamepad || gCapturingEditor.hasSource) return NO;
    gCapturingEditor.sourceCode = code;
    gCapturingEditor.hasSource = YES;
    [gCapturingEditor refreshStatus];
    [A2Toast show:@"已捕获手柄按键" inView:gCapturingEditor.view];
    return YES;
}

@interface A2InputMappingEditor ()
@property (nonatomic, assign) A2InputSource chosenSource;
@property (nonatomic, assign) int sourceCode;
@property (nonatomic, assign) BOOL hasSource;
@property (nonatomic, assign) A2InputTargetKind chosenTargetKind;
@property (nonatomic, assign) BOOL hasTargetKind;
@property (nonatomic, strong) A2BaseViewController *base;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, assign) int targetCode;
@property (nonatomic, assign) BOOL hasTarget;
@end

@implementation A2InputMappingEditor

+ (void)confirmRemoveMapping:(A2InputMapping *)mapping host:(UIViewController *)host {
    A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"删除映射"
                                                 message:@"确定删除这条按键映射？"];
    [sheet addOptionWithTitle:@"删除" selected:NO destructive:YES handler:^{
        [[A2InputMappingTable shared] removeMappingForSource:mapping.source
                                                       code:mapping.sourceCode
                                                 identifier:mapping.sourceIdentifier];
        [A2InputSettings syncEngine];
        [A2Toast show:@"已删除映射" inView:host.view];
    }];
    [sheet addOptionWithTitle:@"取消" selected:YES destructive:NO handler:nil];
    [sheet presentFrom:host];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = A2ThemeManager.shared.scheme.cSurface;
    gCapturingEditor = self;
    [self buildUI];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (gCapturingEditor == self) gCapturingEditor = nil;
}

- (void)buildUI {
    // 用简单 UILabel + UIButton 自绘（不依赖 A2BaseViewController 的复杂布局）
    CGFloat w = self.view.bounds.size.width;
    CGFloat margin = A2PageMargin;
    CGFloat y = 80;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(margin, y, w - 2 * margin, 40)];
    title.text = @"添加按键映射";
    title.font = [A2Typography titleLarge];
    title.textColor = A2ThemeManager.shared.scheme.cOnSurface;
    [self.view addSubview:title];
    y += 56;

    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(margin, y, w - 2 * margin, 60)];
    hint.text = @"① 选来源 → 按一下按键  ② 选目标类别 → 选目标键  ③ 完成";
    hint.font = [A2Typography body];
    hint.textColor = A2ThemeManager.shared.scheme.cOnSurfaceVariant;
    hint.numberOfLines = 2;
    [self.view addSubview:hint];
    y += 72;

    // ① 来源选择
    y = [self addButtonAtY:y title:@"① 来源：键盘（点此按键捕获）" action:@selector(chooseKeyboardSource)];
    y = [self addButtonAtY:y title:@"① 来源：手柄（点此按键捕获）" action:@selector(chooseGamepadSource)];
    y += 12;

    // ② 目标类别
    y = [self addButtonAtY:y title:@"② 目标：键盘按键" action:@selector(chooseTargetKey)];
    y = [self addButtonAtY:y title:@"② 目标：鼠标按键" action:@selector(chooseTargetMouse)];
    y = [self addButtonAtY:y title:@"② 目标：鼠标移动四向" action:@selector(chooseTargetMouseMove)];
    y += 12;

    // ③ 目标键列表（点选）
    y = [self addButtonAtY:y title:@"③ 点此选择目标键" action:@selector(showTargetList)];

    // 完成
    y = [self addButtonAtY:y title:@"完成" action:@selector(finish)];

    _statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(margin, y + 16, w - 2 * margin, 80)];
    _statusLabel.font = [A2Typography body];
    _statusLabel.textColor = A2ThemeManager.shared.scheme.cPrimary;
    _statusLabel.numberOfLines = 3;
    [self.view addSubview:_statusLabel];
    [self refreshStatus];
}

- (CGFloat)addButtonAtY:(CGFloat)y title:(NSString *)title action:(SEL)action {
    CGFloat w = self.view.bounds.size.width - 2 * A2PageMargin;
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = CGRectMake(A2PageMargin, y, w, A2ButtonHeight);
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [A2Typography button];
    b.backgroundColor = A2ThemeManager.shared.scheme.cPrimaryContainer;
    [b setTitleColor:A2ThemeManager.shared.scheme.cOnPrimaryContainer forState:UIControlStateNormal];
    b.layer.cornerRadius = A2RadiusM;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:b];
    return y + A2ButtonHeight + 8;
}

- (void)refreshStatus {
    NSString *src = self.hasSource
        ? [NSString stringWithFormat:@"%@ %@", A2InputSourceName(self.chosenSource),
           A2InputTargetDisplayName(A2InputTargetKey, self.sourceCode)]
        : @"未选择来源";
    NSString *tgt = self.hasTargetKind
        ? A2InputTargetKindName(self.chosenTargetKind)
        : @"未选择目标类别";
    _statusLabel.text = [NSString stringWithFormat:@"来源：%@\n目标类别：%@", src, tgt];
}

#pragma mark - 步骤

- (void)chooseKeyboardSource {
    self.chosenSource = A2InputSourceKeyboard;
    [A2Toast show:@"请按一下键盘上的按键…" inView:self.view];
    [self becomeFirstResponder];
}

- (void)chooseGamepadSource {
    self.chosenSource = A2InputSourceGamepad;
    [A2Toast show:@"请按一下手柄上的按键…" inView:self.view];
    // 手柄捕获：gCapturingEditor 已在 viewDidLoad 设置，A2GamepadSource 的回调会检查它
    // （下一轮：A2GamepadSource 里加捕获转发；本轮先提示）
}

- (void)chooseTargetKey { self.chosenTargetKind = A2InputTargetKey; [self refreshStatus]; }
- (void)chooseTargetMouse { self.chosenTargetKind = A2InputTargetMouseButton; [self refreshStatus]; }
- (void)chooseTargetMouseMove { self.chosenTargetKind = A2InputTargetMouseMove; [self refreshStatus]; }

- (void)showTargetList {
    if (!self.hasSource || !self.hasTargetKind) {
        [A2Toast show:@"请先选来源按键和目标类别" inView:self.view];
        return;
    }
    NSArray<NSNumber *> *codes = A2InputAllTargetCodesForKind(self.chosenTargetKind);
    A2OptionSheet *sheet = [A2OptionSheet sheetWithTitle:@"选择目标按键" message:nil];
    for (NSNumber *n in codes) {
        NSInteger code = n.integerValue;
        BOOL selected = NO;
        [sheet addOptionWithTitle:A2InputTargetDisplayName(self.chosenTargetKind, (int) code)
                         selected:selected destructive:NO handler:^{
            self->_targetCode = (int) code;
            self->_hasTarget = YES;
            [self refreshStatus];
        }];
    }
    [sheet addOptionWithTitle:@"取消" selected:YES destructive:NO handler:nil];
    [sheet presentFrom:self];
}

- (void)finish {
    if (!self.hasSource || !self.hasTargetKind || !self.hasTarget) {
        [A2Toast show:@"请完成三步：来源按键 → 目标类别 → 目标键" inView:self.view];
        return;
    }
    A2InputMapping *m = [A2InputMapping mappingFromSource:self.chosenSource
                                               sourceCode:self.sourceCode
                                               identifier:nil
                                               targetKind:self.chosenTargetKind
                                               targetCode:self.targetCode];
    [[A2InputMappingTable shared] setMapping:m];
    [A2InputSettings syncEngine];
    [A2Toast show:@"映射已保存" inView:self.view];
    [self dismissViewControllerAnimated:YES completion:nil];
}

#pragma mark - 键盘捕获

- (BOOL)canBecomeFirstResponder { return YES; }

- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    if (self.chosenSource != A2InputSourceKeyboard || self.hasSource) {
        [super pressesBegan:presses withEvent:event];
        return;
    }
    UIPress *p = presses.anyObject;
    UIKey *key = p.key;
    if (!key) return;
    // 用 UIKey.keyCode（HID）→ GLFW 键码（本地表，输入引擎已有）
    extern int a2_glfw_key_from_hid(long hid);
    int gkey = a2_glfw_key_from_hid((long) key.keyCode);
    if (gkey < 0) return;
    _sourceCode = gkey;
    _hasSource = YES;
    [self refreshStatus];
    [A2Toast show:@"已捕获按键" inView:self.view];
}

@end
