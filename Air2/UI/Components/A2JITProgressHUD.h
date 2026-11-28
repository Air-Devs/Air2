//  A2JITProgressHUD.h
//  Air2 —— 极简进度 HUD（JIT / DDI 这类"要等但没界面"的步骤用）
//  只做三件事：显示一句标题 + 一行进度文字；不接管触摸以外的东西。

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface A2JITProgressHUD : UIView

+ (instancetype)shared;

/// 显示并重置为 0%
- (void)showWithTitle:(NSString *)title;

/// 更新进度（0~1）与副标题（可为 nil）
- (void)updateProgress:(double)progress detail:(nullable NSString *)detail;

/// 更新副标题但不改进度
- (void)updateDetail:(nullable NSString *)detail;

- (void)hide;

@end

NS_ASSUME_NONNULL_END
