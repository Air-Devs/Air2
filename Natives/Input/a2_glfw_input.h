// ============================================================================
//  Natives/Input/a2_glfw_input.h
//  Air2 —— 自研 GLFW 输入层（阶段 A）· 宿主视图基类 + 合成输入投递口
// ----------------------------------------------------------------------------
//  职责：把 iOS 的触摸与外接键盘翻译成 GLFW 语义事件（实现在 a2_glfw_input.m）。
//
//  本头露出两样东西，各有唯一调用方（石山纪律：没有第三样）：
//    ① `A2GlfwView`（宿主视图基类）—— 供 A2GameHostView 继承（Natives/Input/A2GameHostView.m）。
//       原来这个类只声明在 .m 里；改造后宿主视图是它的子类，必须有一份可见声明，
//       子类里再写一份同样的 @interface 就是两处状态不一致 ⇒ 搬到本头。
//    ② `a2_glfw_input_post_*`（合成输入投递口 = 改造前的旧路径）——
//       调用点：A2InputRouter.m（sink 未注册时的退化路径 / sink 本身）、
//               A2GameControlsView.m（字符输入 CHAR，不在路由器三类事件之内）。
//       以前这些函数在各调用文件里用 `extern` 手抄签名（三处各一份），签名一改就漏 ⇒ 收到本头。
//
//  与 a2_glfw_window.h 的关系：两者互不 include（无循环）；各自的 .m 按需同时
//  包含两个头。窗口层用本头造视图；输入层用窗口层的事件总线投递事件。
//
//  净室：独立编写，未参考 Pojav / Boardwalk / Amethyst / LWJGL 源码。
// ============================================================================
#ifndef A2_GLFW_INPUT_H
#define A2_GLFW_INPUT_H

#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---------------------------------------------------------------------------
// 合成输入投递口（旧路径；改造后由 A2InputRouter 转调，见 Natives/Input/A2InputRouter.h）
// ---------------------------------------------------------------------------
/// 按键（GLFW 键码；action: 1=按下 0=抬起）。内含 26.3 的 SDL 镜像。
/// 调用点：A2InputRouter.m 的 sink（a2_host_router_key）与退化路径。
void a2_glfw_input_post_key(long window, int key, int action);

/// 鼠标键（GLFW 编号：0=左 1=右；action: 1=按下 0=抬起）。
/// 调用点：A2InputRouter.m 的 sink（a2_host_router_mouse）与退化路径。
void a2_glfw_input_post_mouse_button(long window, int button, int action);

/// 字符输入（Unicode 码点）。★不在路由器里★（不是键/鼠标键/光标）。
/// 调用点：A2GameControlsView.m 的系统键盘输入。
void a2_glfw_input_post_char(long window, int codepoint, int mods);

/// 光标位置（★逻辑点，不乘 scale★）。实现只有一份，宿主视图与路由器共用。
/// 调用点：A2GlfwView 的 -postCursor:、A2GameHostView 的 sink、A2InputRouter 的退化路径。
void a2_glfw_input_post_cursor(long window, double x, double y);

/// 按增量投递：从上次投递坐标续接，避免 lastPhysical 跳变。
void a2_glfw_input_post_cursor_delta(long window, double dx, double dy);

#ifdef __cplusplus
}
#endif

// ---------------------------------------------------------------------------
//  宿主视图基类 A2GlfwView
// ---------------------------------------------------------------------------
//  触摸（0.25s 长按 = 按住左键 / 位移 >8pt = 滑动视角 / 轻点 = 一次点击）、
//  外接键盘 presses*、滚轮 pan 手势、尺寸变化（layoutSubviews → 宿主尺寸重算）都在它里面。
//  A2GameHostView 继承它、只覆盖「触摸接管判定」与「两个投递口」——
//  判定不复制第二份，出口收到 A2InputRouter（唯一出口）。
/// ★兼容入口（2026-11-14）★ 老窗口实现 a2_glfw_window.m 里调的就是它。
/// 只做一件事：造一个 A2GlfwView 并绑定句柄。
/// 调用点：Natives/Input/a2_glfw_window.m 的 a2_glfw_window_create（主队列内）。
UIView *a2_glfw_input_make_view(long window);

@interface A2GlfwView : UIView

/// GLFW 窗口句柄。
/// ★不能叫 window★：UIView 自带 readonly 的 `window`(UIWindow *)，同名 long 会把它覆盖掉，
///   UIKit 把本视图加进层级时问 [view window] 会拿到句柄数字 ⇒ objc_msgSend 崩。
@property (nonatomic, assign) long glfwWindow;

/// 造视图并绑定窗口句柄（失败返回 nil）。
/// 调用点：A2GameHostView.m 的 -initWithWindowHandle:（super 调用）。
- (instancetype)initWithWindowHandle:(long)window;

/// ★两个投递口★（触摸合成的光标位置 / 左键）。默认实现直达事件总线。
/// A2GameHostView 覆盖它们，把出口收到 A2InputRouter（A2InputRouter=0 时调 super = 原路）。
/// 调用点：本类自己的触摸判定（touchesBegan/Moved/Ended 内）。
- (void)postCursor:(CGPoint)p;
- (void)postButton:(int)button action:(int)action mods:(int)mods;

@end

#endif /* A2_GLFW_INPUT_H */
