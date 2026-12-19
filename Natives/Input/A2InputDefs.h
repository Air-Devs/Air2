// ============================================================================
//  Natives/Input/A2InputDefs.h
//  Air2 —— 统一输入映射后端 [INPUT-UNIFY] · 类型定义（唯一真相源）
// ----------------------------------------------------------------------------
//  三种输入源（触屏 / 键盘 / 手柄）共用一套 API，映射到统一目标空间：
//    · 键盘按键（GLFW 键码）
//    · 鼠标按键（GLFW 键码 0/1/2）
//    · 鼠标移动四向（上/下/左/右，按下即持续移动）
//    · 键盘字符（Unicode CHAR，聊天/告示牌输入用）
//
//  ★为什么把"鼠标移动"当按键★：手柄没有真正的鼠标，但 MC 的菜单/热键栏靠
//    光标位置。把移动拆成四个"按键"（按下持续移动）后，手柄 D-pad 与摇杆
//    都能用同一套绑定表映射到光标，且"所有按键可用"这一条能机器断言。
//
//  ★手柄直通★：部分 mod 自带更好的手柄输入（如 HoloAPI / Controllable）。
//    开启直通后，手柄事件不经过映射表，直接以原始形式下发，让 mod 自己处理。
// ----------------------------------------------------------------------------
#ifndef A2_INPUT_DEFS_H
#define A2_INPUT_DEFS_H

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#pragma mark - 输入源

typedef NS_ENUM(NSInteger, A2InputSource) {
    A2InputSourceTouch    = 0,   ///< 触屏（虚拟按钮 / 空白处指针）
    A2InputSourceKeyboard = 1,   ///< 键盘按键
    A2InputSourceGamepad  = 2,   ///< 手柄（GCController）
};

#pragma mark - 目标空间

typedef NS_ENUM(NSInteger, A2InputTargetKind) {
    A2InputTargetKey        = 0,   ///< 键盘按键：code = GLFW 键码
    A2InputTargetMouseButton = 1,  ///< 鼠标键：0=左 1=右 2=中
    A2InputTargetMouseMove  = 2,   ///< 鼠标四向：0=上 1=下 2=左 3=右
    A2InputTargetChar       = 3,   ///< 字符：code = Unicode 码点
};

/// 鼠标移动四向（A2InputTargetMouseMove 的 code 取值）
typedef NS_ENUM(NSInteger, A2MouseMoveDirection) {
    A2MouseMoveUp    = 0,
    A2MouseMoveDown  = 1,
    A2MouseMoveLeft  = 2,
    A2MouseMoveRight = 3,
};

#define A2MouseMoveDirectionCount 4

#pragma mark - 手柄（编号对齐 GLFW_GAMEPAD_BUTTON_*）

typedef NS_ENUM(NSInteger, A2GamepadButton) {
    A2GamepadA = 0, A2GamepadB = 1, A2GamepadX = 2, A2GamepadY = 3,
    A2GamepadLeftBumper = 4, A2GamepadRightBumper = 5,
    A2GamepadBack = 6, A2GamepadStart = 7, A2GamepadGuide = 8,
    A2GamepadLeftThumb = 9, A2GamepadRightThumb = 10,
    A2GamepadDPadUp = 11, A2GamepadDPadRight = 12,
    A2GamepadDPadDown = 13, A2GamepadDPadLeft = 14,
};
#define A2GamepadButtonCount 15

typedef NS_ENUM(NSInteger, A2GamepadAxis) {
    A2GamepadAxisLeftX = 0, A2GamepadAxisLeftY = 1,
    A2GamepadAxisRightX = 2, A2GamepadAxisRightY = 3,
};
#define A2GamepadAxisCount 4

#pragma mark - 显示名（设置 UI / 日志共用）

NSString *A2InputSourceName(A2InputSource source);
NSString *A2InputTargetKindName(A2InputTargetKind kind);
NSString *A2GamepadButtonName(A2GamepadButton button);
NSString *A2MouseMoveDirectionName(A2MouseMoveDirection dir);

/// 给定目标空间，返回全部可映射的 code（设置里"列表选一个按键"用）。
/// 保证「所有按键可用」——列表就是这份数组，不手写第二遍。
NSArray<NSNumber *> *A2InputAllTargetCodesForKind(A2InputTargetKind kind);
/// 显示名（映射列表里显示）
NSString *A2InputTargetDisplayName(A2InputTargetKind kind, int code);

NS_ASSUME_NONNULL_END
#endif /* A2_INPUT_DEFS_H */
