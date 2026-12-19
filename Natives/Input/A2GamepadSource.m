//
//  A2GamepadSource.m
//  Air2
//
//  手柄输入源 —— GCController 接入。
//  ---------------------------------------------------------------------------
//  iOS 14+ 的 GCController 支持蓝牙/Xbox/PS 手柄。本类只做"翻译"：
//    GCControllerButtonInput.value → a2_input_gamepad_button(button, down)
//    GCControllerAxisInput.value   → a2_input_gamepad_axis(axis, value)
//  映射解算与投递全在 A2InputEngine，本类不碰 GLFW 事件总线。
//
//  ★为什么不轮询★：按钮用 valueChangedHandler 异步回调（不占主线程）；
//    摇杆也用回调（不是每帧 poll），节省电量。
//
#import "A2GamepadSource.h"
#import "A2InputEngine.h"
#import "a2_log.h"
#import <GameController/GameController.h>

@interface A2GamepadSource ()
@property (nonatomic, assign, readwrite) BOOL isRunning;
@property (nonatomic, assign, readwrite) NSInteger connectedCount;
@property (nonatomic, strong) NSMutableArray<GCController *> *controllers;
@end

@implementation A2GamepadSource

+ (instancetype)shared {
    static A2GamepadSource *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[self alloc] init]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) _controllers = [NSMutableArray array];
    return self;
}

#pragma mark - 生命周期

- (void)start {
    if (self.isRunning) return;
    self.isRunning = YES;

    __weak typeof(self) weak = self;
    [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(onControllerConnected:)
                                              name:GCControllerDidConnectNotification
                                            object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(onControllerDisconnected:)
                                              name:GCControllerDidDisconnectNotification
                                            object:nil];

    // 接管已经连上的手柄
    for (GCController *c in GCController.controllers) [self attachController:c];

    a2_log_criterion(@"[A2-INPUT] 手柄源已启动（已连接 %lu）",
                     (unsigned long) GCController.controllers.count);
}

- (void)stop {
    if (!self.isRunning) return;
    [NSNotificationCenter.defaultCenter removeObserver:self];
    for (GCController *c in _controllers) {
        c.extendedGamepad.valueChangedHandler = nil;
        c.gamepad.valueChangedHandler = nil;
        c.microGamepad.valueChangedHandler = nil;
    }
    [_controllers removeAllObjects];
    self.connectedCount = 0;
    self.isRunning = NO;
    a2_log_criterion(@"[A2-INPUT] 手柄源已停止");
}

#pragma mark - 连接通知

- (void)onControllerConnected:(NSNotification *)n {
    GCController *c = n.object;
    if ([c isKindOfClass:GCController.class]) [self attachController:c];
}

- (void)onControllerDisconnected:(NSNotification *)n {
    GCController *c = n.object;
    if ([c isKindOfClass:GCController.class]) {
        c.extendedGamepad.valueChangedHandler = nil;
        c.gamepad.valueChangedHandler = nil;
        [_controllers removeObjectIdenticalTo:c];
        self.connectedCount = _controllers.count;
    }
}

#pragma mark - 附加回调

- (void)attachController:(GCController *)controller {
    if ([_controllers containsObject:controller]) return;
    [_controllers addObject:controller];
    self.connectedCount = _controllers.count;

    __weak typeof(self) weak = self;

    if (controller.extendedGamepad) {
        GCExtendedGamepad *pad = controller.extendedGamepad;
        pad.valueChangedHandler = ^(GCExtendedGamepad *p, GCControllerElement *element) {
            [weak handleExtended:pad element:element];
        };
    } else if (controller.gamepad) {
        GCGamepad *pad = controller.gamepad;
        pad.valueChangedHandler = ^(GCGamepad *p, GCControllerElement *element) {
            [weak handleGamepad:pad element:element];
        };
    } else if (controller.microGamepad) {
        GCMicroGamepad *pad = controller.microGamepad;
        pad.valueChangedHandler = ^(GCMicroGamepad *p, GCControllerElement *element) {
            [weak handleMicro:pad element:element];
        };
    }

    a2_log_criterion(@"[A2-INPUT] 手柄已接入：%@（%@）",
                     controller.vendorName ?: @"未知",
                     controller.extendedGamepad ? @"扩展" : (controller.gamepad ? @"标准" : @"迷你"));
}

/// 比对按钮新旧值：只在按下/抬起瞬间转发（避免重复）
static void EmitButton(GCControllerButtonInput *btn, int code, BOOL *lastState) {
    BOOL down = btn.isPressed;
    if (down == *lastState) return;
    *lastState = down;
    // ★映射编辑器捕获模式★：转发给 OC 层（下一轮在 A2InputMappingEditor 实现 a2_gamepad_capture）
    extern void a2_gamepad_capture_forward(int code, int down);
    if (a2_gamepad_capture_forward(code, down)) return;
    a2_input_gamepad_button(code, down ? 1 : 0);
}

- (void)handleExtended:(GCExtendedGamepad *)pad element:(GCControllerElement *)element {
    // 按钮状态用静态表（每个手柄共享；多手柄同时按同一键的极端情况忽略）
    static BOOL states[A2GamepadButtonCount] = {0};
    if (element == pad.buttonA) EmitButton(pad.buttonA, A2GamepadA, &states[A2GamepadA]);
    else if (element == pad.buttonB) EmitButton(pad.buttonB, A2GamepadB, &states[A2GamepadB]);
    else if (element == pad.buttonX) EmitButton(pad.buttonX, A2GamepadX, &states[A2GamepadX]);
    else if (element == pad.buttonY) EmitButton(pad.buttonY, A2GamepadY, &states[A2GamepadY]);
    else if (element == pad.leftShoulder) EmitButton(pad.leftShoulder, A2GamepadLeftBumper, &states[A2GamepadLeftBumper]);
    else if (element == pad.rightShoulder) EmitButton(pad.rightShoulder, A2GamepadRightBumper, &states[A2GamepadRightBumper]);
    else if (element == pad.dpad.up) EmitButton(pad.dpad.up, A2GamepadDPadUp, &states[A2GamepadDPadUp]);
    else if (element == pad.dpad.down) EmitButton(pad.dpad.down, A2GamepadDPadDown, &states[A2GamepadDPadDown]);
    else if (element == pad.dpad.left) EmitButton(pad.dpad.left, A2GamepadDPadLeft, &states[A2GamepadDPadLeft]);
    else if (element == pad.dpad.right) EmitButton(pad.dpad.right, A2GamepadDPadRight, &states[A2GamepadDPadRight]);
    else if (element == pad.buttonMenu) EmitButton(pad.buttonMenu, A2GamepadStart, &states[A2GamepadStart]);
    else if (element == pad.buttonHome) EmitButton(pad.buttonHome, A2GamepadGuide, &states[A2GamepadGuide]);
    else if (element == pad.leftThumbstickButton) EmitButton(pad.leftThumbstickButton, A2GamepadLeftThumb, &states[A2GamepadLeftThumb]);
    else if (element == pad.rightThumbstickButton) EmitButton(pad.rightThumbstickButton, A2GamepadRightThumb, &states[A2GamepadRightThumb]);
    else if (element == pad.leftThumbstick.xAxis) a2_input_gamepad_axis(A2GamepadAxisLeftX, pad.leftThumbstick.xAxis.value);
    else if (element == pad.leftThumbstick.yAxis) a2_input_gamepad_axis(A2GamepadAxisLeftY, pad.leftThumbstick.yAxis.value);
    else if (element == pad.rightThumbstick.xAxis) a2_input_gamepad_axis(A2GamepadAxisRightX, pad.rightThumbstick.xAxis.value);
    else if (element == pad.rightThumbstick.yAxis) a2_input_gamepad_axis(A2GamepadAxisRightY, pad.rightThumbstick.yAxis.value);
}

- (void)handleGamepad:(GCGamepad *)pad element:(GCControllerElement *)element {
    static BOOL states[A2GamepadButtonCount] = {0};
    if (element == pad.buttonA) EmitButton(pad.buttonA, A2GamepadA, &states[A2GamepadA]);
    else if (element == pad.buttonB) EmitButton(pad.buttonB, A2GamepadB, &states[A2GamepadB]);
    else if (element == pad.buttonX) EmitButton(pad.buttonX, A2GamepadX, &states[A2GamepadX]);
    else if (element == pad.buttonY) EmitButton(pad.buttonY, A2GamepadY, &states[A2GamepadY]);
    else if (element == pad.leftShoulder) EmitButton(pad.leftShoulder, A2GamepadLeftBumper, &states[A2GamepadLeftBumper]);
    else if (element == pad.rightShoulder) EmitButton(pad.rightShoulder, A2GamepadRightBumper, &states[A2GamepadRightBumper]);
    else if (element == pad.dpad.up) EmitButton(pad.dpad.up, A2GamepadDPadUp, &states[A2GamepadDPadUp]);
    else if (element == pad.dpad.down) EmitButton(pad.dpad.down, A2GamepadDPadDown, &states[A2GamepadDPadDown]);
    else if (element == pad.dpad.left) EmitButton(pad.dpad.left, A2GamepadDPadLeft, &states[A2GamepadDPadLeft]);
    else if (element == pad.dpad.right) EmitButton(pad.dpad.right, A2GamepadDPadRight, &states[A2GamepadDPadRight]);
}

- (void)handleMicro:(GCMicroGamepad *)pad element:(GCControllerElement *)element {
    static BOOL states[A2GamepadButtonCount] = {0};
    if (element == pad.buttonA) EmitButton(pad.buttonA, A2GamepadA, &states[A2GamepadA]);
    else if (element == pad.buttonX) EmitButton(pad.buttonX, A2GamepadX, &states[A2GamepadX]);
    else if (element == pad.dpad.up) EmitButton(pad.dpad.up, A2GamepadDPadUp, &states[A2GamepadDPadUp]);
    else if (element == pad.dpad.down) EmitButton(pad.dpad.down, A2GamepadDPadDown, &states[A2GamepadDPadDown]);
    else if (element == pad.dpad.left) EmitButton(pad.dpad.left, A2GamepadDPadLeft, &states[A2GamepadDPadLeft]);
    else if (element == pad.dpad.right) EmitButton(pad.dpad.right, A2GamepadDPadRight, &states[A2GamepadDPadRight]);
}

@end
