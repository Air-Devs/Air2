// ============================================================================
//  Natives/Input/A2InputDefs.m
//  Air2 —— 统一输入映射后端 [INPUT-UNIFY] · 类型定义实现
// ----------------------------------------------------------------------------
//  目标 code 目录是「所有按键可用」的唯一真相源：设置 UI 的列表、绑定校验、
//  单测都读这里，不手写第二份 —— 手写就会漏键，漏键就是"按键不可用"。
// ============================================================================
#import "A2InputDefs.h"

NSString *A2InputSourceName(A2InputSource source) {
    switch (source) {
        case A2InputSourceTouch:    return @"触屏";
        case A2InputSourceKeyboard: return @"键盘";
        case A2InputSourceGamepad:  return @"手柄";
    }
    return @"未知";
}

NSString *A2InputTargetKindName(A2InputTargetKind kind) {
    switch (kind) {
        case A2InputTargetKey:         return @"键盘";
        case A2InputTargetMouseButton: return @"鼠标按键";
        case A2InputTargetMouseMove:   return @"鼠标移动";
        case A2InputTargetChar:        return @"字符";
    }
    return @"未知";
}

NSString *A2GamepadButtonName(A2GamepadButton b) {
    switch (b) {
        case A2GamepadA: return @"A"; case A2GamepadB: return @"B";
        case A2GamepadX: return @"X"; case A2GamepadY: return @"Y";
        case A2GamepadLeftBumper: return @"LB"; case A2GamepadRightBumper: return @"RB";
        case A2GamepadBack: return @"返回"; case A2GamepadStart: return @"开始";
        case A2GamepadGuide: return @"主页";
        case A2GamepadLeftThumb: return @"左摇杆按下"; case A2GamepadRightThumb: return @"右摇杆按下";
        case A2GamepadDPadUp: return @"方向键↑"; case A2GamepadDPadRight: return @"方向键→";
        case A2GamepadDPadDown: return @"方向键↓"; case A2GamepadDPadLeft: return @"方向键←";
    }
    return [NSString stringWithFormat:@"手柄键%ld", (long) b];
}

NSString *A2MouseMoveDirectionName(A2MouseMoveDirection d) {
    switch (d) {
        case A2MouseMoveUp: return @"光标上移"; case A2MouseMoveDown: return @"光标下移";
        case A2MouseMoveLeft: return @"光标左移"; case A2MouseMoveRight: return @"光标右移";
    }
    return @"未知";
}

#pragma mark - 键码目录（GLFW）

static NSArray<NSNumber *> *A2AllKeyCodes(void) {
    static NSArray<NSNumber *> *a = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray<NSNumber *> *m = [NSMutableArray array];
        // 可打印 ASCII（GLFW 32..96）
        for (int c = 32; c <= 96; c++) [m addObject:@(c)];
        // 世界键
        [m addObjectsFromArray:@[@161, @162]];
        // 编辑/导航/锁键
        for (int c = 256; c <= 269; c++) [m addObject:@(c)];
        for (int c = 280; c <= 284; c++) [m addObject:@(c)];
        // F1..F25
        for (int c = 290; c <= 314; c++) [m addObject:@(c)];
        // 小键盘 0..= 
        for (int c = 320; c <= 336; c++) [m addObject:@(c)];
        // 修饰键 + 菜单
        for (int c = 340; c <= 348; c++) [m addObject:@(c)];
        a = [m copy];
    });
    return a;
}

static NSString *A2KeyName(int code) {
    if (code == 32) return @"空格";
    if (code >= 33 && code <= 126) return [NSString stringWithFormat:@"%c", (char) code];
    if (code == 161) return @"世界键1"; if (code == 162) return @"世界键2";
    static NSDictionary<NSNumber *, NSString *> *names = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = @{
            @256:@"Esc", @257:@"回车", @258:@"Tab", @259:@"退格", @260:@"插入", @261:@"删除",
            @262:@"→", @263:@"←", @264:@"↓", @265:@"↑", @266:@"PgUp", @267:@"PgDn", @268:@"Home", @269:@"End",
            @280:@"CapsLock", @281:@"ScrollLock", @282:@"NumLock", @283:@"打印屏幕", @284:@"暂停",
            @330:@"小键盘.", @331:@"小键盘/", @332:@"小键盘*", @333:@"小键盘-", @334:@"小键盘+", @335:@"小键盘回车", @336:@"小键盘=",
            @340:@"左Shift", @341:@"左Ctrl", @342:@"左Alt", @343:@"左Super", @344:@"右Shift", @345:@"右Ctrl", @346:@"右Alt", @347:@"右Super", @348:@"菜单",
        };
    });
    NSString *n = names[@(code)];
    if (n) return n;
    if (code >= 290 && code <= 314) return [NSString stringWithFormat:@"F%d", code - 289];
    if (code >= 320 && code <= 329) return [NSString stringWithFormat:@"小键盘%d", code - 320];
    return [NSString stringWithFormat:@"键%d", code];
}

NSArray<NSNumber *> *A2InputAllTargetCodesForKind(A2InputTargetKind kind) {
    switch (kind) {
        case A2InputTargetKey: return A2AllKeyCodes();
        case A2InputTargetMouseButton: return @[@0, @1, @2];
        case A2InputTargetMouseMove: return @[@0, @1, @2, @3];
        case A2InputTargetChar: return @[];   // 字符不是"选一个"——它属于键盘自然输出
    }
    return @[];
}

NSString *A2InputTargetDisplayName(A2InputTargetKind kind, int code) {
    switch (kind) {
        case A2InputTargetKey: return A2KeyName(code);
        case A2InputTargetMouseButton:
            return code == 0 ? @"鼠标左键" : (code == 1 ? @"鼠标右键" : @"鼠标中键");
        case A2InputTargetMouseMove: return A2MouseMoveDirectionName((A2MouseMoveDirection) code);
        case A2InputTargetChar:
            return code > 0 ? [NSString stringWithFormat:@"字符「%C」", (unichar) code] : @"字符";
    }
    return @"未知";
}
