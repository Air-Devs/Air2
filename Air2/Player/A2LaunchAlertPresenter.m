//
//  A2LaunchAlertPresenter.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  实现见头文件。★本文件只剩「找宿主」一件事★。
//
//  10 次免责确认（实验性启动链那套）已随用户澄清迁去插件安装侧，
//  这里不留一份「暂时没人调用的」确认实现：不会被调用的弹窗代码只会误导下一个人。
//

#import "A2LaunchAlertPresenter.h"

@implementation A2LaunchAlertPresenter

+ (nullable UIWindow *)topWindow {
    UIWindow *fallback = nil;
    // 第一轮只认前台 scene 的 keyWindow；第二轮才退到前台 scene 的首个窗口。
    for (NSInteger pass = 0; pass < 2; pass++) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            BOOL foreground = (windowScene.activationState == UISceneActivationStateForegroundActive ||
                               windowScene.activationState == UISceneActivationStateForegroundInactive);
            if (!foreground) continue;
            for (UIWindow *w in windowScene.windows) {
                if (pass == 0 && w.isKeyWindow) return w;
                if (pass == 1 && fallback == nil && !w.hidden) fallback = w;
            }
        }
    }
    // 极端情况（scene 尚未进入前台态）：仍给出任意一个未隐藏窗口，别让失败页/崩溃页无处可挂。
    if (fallback == nil) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (!w.hidden) return w;
            }
        }
    }
    return fallback;
}

+ (nullable UIViewController *)topViewController {
    UIViewController *top = [self topWindow].rootViewController;
    while (top.presentedViewController != nil) top = top.presentedViewController;
    return top;
}

@end
