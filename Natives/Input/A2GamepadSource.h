//
//  A2GamepadSource.h
//  Air2
//
//  手柄输入源 —— GCController 接入，转发到统一输入引擎。
//  ---------------------------------------------------------------------------
//  · 监听 GCControllerDidConnect/DisconnectNotification
//  · 按键值变化 → a2_input_gamepad_button / a2_input_gamepad_axis
//  · 手柄直通开关从 A2InputMappingTable 读（mod 自带手柄支持时绕过映射）
//  · 从设置页或 App 启动调用 +start；不调用就不占用任何资源
//
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface A2GamepadSource : NSObject

/// 单例（主线程）
+ (instancetype)shared;

/// 开始监听手柄连接（幂等）。有已连接手柄时立即接管。
- (void)start;

/// 停止监听并释放所有手柄回调（幂等）。
- (void)stop;

/// 当前是否在运行
@property (nonatomic, readonly) BOOL isRunning;

/// 已连接手柄数量（诊断用）
@property (nonatomic, readonly) NSInteger connectedCount;

@end

NS_ASSUME_NONNULL_END
