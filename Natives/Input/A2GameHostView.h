// ============================================================================
//  Natives/Input/A2GameHostView.h
//  Air2 —— 游戏宿主视图（画面载体 + 触摸的唯一入口）
// ----------------------------------------------------------------------------
//  职责只有三件：
//    · 画面载体：`+layerClass` 返回 CAMetalLayer（渲染层直接呈现到「视图自己的层」）
//    · 触摸入口：落在空白处的触摸 → A2InputRouter（光标 / 左键）；
//                落在控件（UIControl 子类）上的触摸 → 本类不接管，交给控件自己
//    · 控件挂载：`a2_host_view_attach_controls()` 把控件层挂到最上层
//
//  ★为什么继承 A2GlfwView（a2_glfw_input.h）而不是从 UIView 重写一遍★
//    外接键盘（pressesBegan/Ended）、滚轮（pan 手势）、尺寸变化（layoutSubviews →
//    宿主尺寸重算）、canBecomeFirstResponder 这四件在基类里已经跑通；
//    本类只替换「触摸」这一段 —— 换出口，不重写整份输入层（复制一份就是石山）。
//
//  ★回退开关★ 环境变量 `A2InputRouter=0` ⇒ 触摸整段交回基类，
//    行为与改造前完全一致（1.20.1 / MG 路径不许回归）。
// ============================================================================
#ifndef A2_GAME_HOST_VIEW_H
#define A2_GAME_HOST_VIEW_H

#import <UIKit/UIKit.h>
#import "a2_glfw_input.h"      // 基类 A2GlfwView

/// 游戏宿主视图。
@interface A2GameHostView : A2GlfwView

/// 造宿主视图并绑定 GLFW 窗口句柄。
/// 调用点：Natives/Input/a2_glfw_window.m 的 a2_glfw_window_create（主队列内，建窗 2/6 处）。
- (instancetype)initWithWindowHandle:(long)window;

@end

/// ★控件层挂载的唯一入口★（调用方不需要持有宿主视图）。
/// 取 `a2_glfw_window_game_view()` 拿到的最近宿主视图；确认是 A2GameHostView 后
/// 把 controls 作为子视图加到它最上层（frame/autoresizing 一并设好）。
/// 调用点：Natives/Input/a2_glfw_window.m 的控件层创建处（主队列 dispatch 块内，唯一一处）。
/// 必须在主线程调用（内部会碰 UIKit 布局）；非主线程时本函数自己转投主队列。
void a2_host_view_attach_controls(UIView *controls);

#endif /* A2_GAME_HOST_VIEW_H */
