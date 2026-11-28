//
//  A2LauncherRelaunch.h
//  Air2
//
//  ★进程内 JVM 只能建一次★
//  游戏 main 返回后 VM 仍然活着；第二次 JNI_CreateJavaVM 会失败。
//  所以「再启动一次游戏」的唯一正确路径是：重启启动器进程，再自动点一次启动。
//
//  本类只做两件事：
//    ① 给 UI 一个判据：现在点「启动游戏」是否必须先重启；
//    ② 保存「重启后自动启动」标记 → 尝试拉起自身 → 退出当前进程。
//
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 重启后自动启动游戏的 NSUserDefaults 键（启动器首屏会读一次并清零）。
FOUNDATION_EXPORT NSString *const A2LauncherRelaunchAutoLaunchKey;

@interface A2LauncherRelaunch : NSObject

/// 本次进程是否已经创建过 JVM（再点启动游戏必须先重启）。
+ (BOOL)requiresRestartBeforeGameLaunch;

/// 设置「重启后自动启动游戏」标记，尝试用 file URL 拉起自身，然后退出当前进程。
/// 拉起失败也没关系：用户点图标重开时，标记仍会触发自动启动。
+ (void)restartAndLaunchGameAfterRelaunch;

@end

NS_ASSUME_NONNULL_END
