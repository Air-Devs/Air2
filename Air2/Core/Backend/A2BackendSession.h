//
//  A2BackendSession.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  ★ADR-026 原则 1★ 会话状态机：**迁移表是数据，不是 if 链**。
//
//  ## 为什么单独把状态机拿出来
//
//  双后端最容易出现的诡异 bug 不是「启动失败」，而是「上一个会话还没退干净，
//  下一个已经开始了」：surface 被两边 makeCurrent、输入投递给已销毁的视图、
//  JVM 记账错位。这些都不是靠加锁能解决的，只能靠「同一时刻只有一个会话处在
//  Running」这条不变式；而不变式需要一个**唯一入口**去改状态。
//
//  ## 不自动纠正
//
//  非法迁移 ⇒ 返回 NO 并记下 `lastIllegalTransition`，状态**保持不变**。
//  静默纠正（比如把 Preparing→Running 直接当 Running）会把状态机 bug 藏起来，
//  等它下次以「黑屏但日志一切正常」的形式出现时就很难查了。
//
//  ## 这个类不知道后端是谁
//
//  纯状态机，不持有 backend / surface / request。因此它能被单测完整覆盖
//  （7 条合法迁移 + 全部非法组合），也能被将来的多会话场景直接复用。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, A2SessionState) {
    A2SessionStateIdle = 0,    // 没有会话
    A2SessionStatePreparing,   // 预检中（JRE / 渲染器 / 版本边界）
    A2SessionStateLaunching,   // 已交给后端建 JVM
    A2SessionStateRunning,     // JVM 已建、主类已派发
    A2SessionStateStopping,    // 正在收 surface / 断输入
};

@interface A2BackendSession : NSObject

@property (nonatomic, assign, readonly) A2SessionState state;

/// 最近一次被拒绝的迁移描述（如 `Preparing→Running`）；从未发生非法迁移时为 nil。
/// 上层拿它打判据行：`[BACKEND] illegal-transition=Preparing→Running`。
@property (nonatomic, copy, readonly, nullable) NSString *lastIllegalTransition;

- (instancetype)init NS_DESIGNATED_INITIALIZER;

/// 尝试迁移。合法 ⇒ 改状态并返回 YES；非法 ⇒ 状态不变、返回 NO。
/// ★这是改状态的唯一入口★（`state` 是 readonly 的）。
- (BOOL)transitionTo:(A2SessionState)nextState;

/// 迁移是否合法（纯查询，不改状态）。测试用它遍历全部组合。
+ (BOOL)isTransitionFrom:(A2SessionState)from
                      to:(A2SessionState)to;

/// 状态的人读名（判据行/日志用）。
+ (NSString *)nameForState:(A2SessionState)state;

@end

NS_ASSUME_NONNULL_END
