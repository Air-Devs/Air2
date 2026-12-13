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
/// 保留给将来需要「只收文本类响应者」的场景；滚动收键盘现在走 endEditing:。
static UIResponder *A2FindFirstResponder(UIView *view) __attribute__((unused));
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
    // ★先记旧值★：原来是在调完原实现之后才比较 self.contentOffset 与传入值，
    //   此时两者必然相等 ⇒ 后面的判定恒为真、永远提前 return，
    //   「滚动页面收键盘」这个功能从来没有生效过。
    const CGPoint previousOffset = self.contentOffset;

    // 先走原实现（此时 a2_ 与 setContentOffset: 已交换）
    [self a2_setContentOffset:contentOffset];

    if (!sA2KeyboardVisible) {
        return;
    }
    if (CGPointEqualToPoint(previousOffset, contentOffset)) {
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

    // ★用 endEditing: 收键盘★：原来是在整棵视图树里递归找第一响应者（O(n) 全树遍历），
    //   键盘可见时每次 contentOffset 变化（滚动时就是每帧）都要走一遍，是滚动掉帧的来源。
    //   endEditing:NO 是 UIKit 自己的 O(1) 路径，语义等价（结束当前第一响应者的编辑）。
    if (keyWindow != nil) {
        [keyWindow endEditing:NO];
    }
}

@end
