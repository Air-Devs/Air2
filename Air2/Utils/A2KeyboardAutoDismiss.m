//
//  A2KeyboardAutoDismiss.m
//  Air2
//
//  统一行为：任何页面在「输入法展开、有输入框是第一响应者」的时候，
//  只要用户滚动了页面（UIScrollView / UITableView / UICollectionView 都算），
//  立刻结束编辑并收起键盘。
//
//  为什么用全局方式而不是逐页改：
//    · 启动器里带输入框的页面有十几个（搜索、账号、设置、路径、实例名…），
//      逐页接 scrollViewDidScroll 必然会漏，且以后新页面还得记得加；
//    · 这里只对 UIScrollView 的 setContentOffset: 做一次 swizzle，
//      不改任何页面代码、不拦截手势、不影响滚动本身。
//
//  判定条件（三条同时满足才收键盘）：
//    ① 当前有第一响应者，且它是 UITextField / UITextView
//    ② 键盘确实在显示（用 UIKeyboardDidShow/Hide 通知维护一个标志）
//    ③ 本次 contentOffset 真的变了（忽略无意义的重复设置）
//
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static BOOL sA2KeyboardVisible = NO;

/// 在视图树里找第一响应者（UIKit 没有公开 API 直接拿）。
static UIResponder *A2FindFirstResponder(UIView *view) {
    if (view.isFirstResponder) {
        return view;
    }
    for (UIView *sub in view.subviews) {
        UIResponder *found = A2FindFirstResponder(sub);
        if (found) {
            return found;
        }
    }
    return nil;
}

@implementation UIScrollView (A2KeyboardAutoDismiss)

+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        [[NSNotificationCenter defaultCenter] addObserverForName:UIKeyboardDidShowNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            sA2KeyboardVisible = YES;
        }];
        [[NSNotificationCenter defaultCenter] addObserverForName:UIKeyboardDidHideNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            sA2KeyboardVisible = NO;
        }];

        Method original = class_getInstanceMethod(self, @selector(setContentOffset:));
        Method replacement = class_getInstanceMethod(self, @selector(a2_setContentOffset:));
        if (original && replacement) {
            method_exchangeImplementations(original, replacement);
        }
    });
}

- (void)a2_setContentOffset:(CGPoint)contentOffset {
    // 先走原实现（此时 a2_ 与 setContentOffset: 已交换）
    [self a2_setContentOffset:contentOffset];

    if (!sA2KeyboardVisible) {
        return;
    }
    if (CGPointEqualToPoint(self.contentOffset, contentOffset)) {
        return;
    }

    UIWindow *keyWindow = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) {
            continue;
        }
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow) {
                keyWindow = window;
                break;
            }
        }
        if (keyWindow) {
            break;
        }
    }
    UIResponder *responder = A2FindFirstResponder(keyWindow.rootViewController.view);
    if (![responder isKindOfClass:[UITextField class]] &&
        ![responder isKindOfClass:[UITextView class]]) {
        return;
    }

    // 收起键盘：结束编辑（UITextView 需要把 scrollEnabled 临时打开才收得掉的情况也存在，
    // 这里先走标准 resignFirstResponder；它对 UITextField / UITextView 都有效）
    [responder resignFirstResponder];
    NSLog(@"[A2-KEYBOARD] 页面滚动，已收起键盘");
}

@end
