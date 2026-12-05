//
//  A2BackendSession.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2BackendSession.h"

// ---------------------------------------------------------------------------
// 迁移表
// ---------------------------------------------------------------------------
//
//  Idle ──prepare──▶ Preparing ──launch──▶ Launching ──didLaunch──▶ Running
//    ▲                   │                    │                       │
//    │                   └────fail────────────┴──────fail─────────────┤
//    │                                                                │
//    └──────────── stop / didExit ◀── Stopping ◀────────────stop──────┘
//
// 七条，一条不多：
//   Idle→Preparing      点启动
//   Preparing→Launching 预检通过
//   Preparing→Idle      预检失败（JRE 缺失 / 版本不支持）：**必须回到 Idle**，
//                       否则用户改完设置再点启动会被「Preparing 不能到 Preparing」挡住
//   Launching→Running   后端回报 DidLaunch
//   Launching→Stopping  后端回报 DidFail（建了 VM 但立刻崩）：要先收 surface 再回 Idle
//   Running→Stopping    游戏退出 / 用户停止
//   Stopping→Idle       收尾完成
//
// 为什么没有 Launching→Idle：启动失败的现场（surface、线程、JVM 记账）必须先过
// Stopping 收干净。允许直跳 Idle 就等于允许「失败后资源没人收」。
typedef struct {
    A2SessionState from;
    A2SessionState to;
} A2SessionTransitionC;

static const A2SessionTransitionC kA2SessionTransitions[] = {
    { A2SessionStateIdle,      A2SessionStatePreparing },
    { A2SessionStatePreparing, A2SessionStateLaunching },
    { A2SessionStatePreparing, A2SessionStateIdle      },
    { A2SessionStateLaunching, A2SessionStateRunning   },
    { A2SessionStateLaunching, A2SessionStateStopping  },
    { A2SessionStateRunning,   A2SessionStateStopping  },
    { A2SessionStateStopping,  A2SessionStateIdle      },
};

static const size_t kA2SessionTransitionCount =
    sizeof(kA2SessionTransitions) / sizeof(kA2SessionTransitions[0]);

@implementation A2BackendSession

- (instancetype)init {
    self = [super init];
    if (self) {
        _state = A2SessionStateIdle;
        _lastIllegalTransition = nil;
    }
    return self;
}

+ (BOOL)isTransitionFrom:(A2SessionState)from to:(A2SessionState)to {
    for (size_t i = 0; i < kA2SessionTransitionCount; i++) {
        if (kA2SessionTransitions[i].from == from && kA2SessionTransitions[i].to == to) {
            return YES;
        }
    }
    return NO;
}

+ (NSString *)nameForState:(A2SessionState)state {
    switch (state) {
        case A2SessionStateIdle:      return @"Idle";
        case A2SessionStatePreparing: return @"Preparing";
        case A2SessionStateLaunching: return @"Launching";
        case A2SessionStateRunning:   return @"Running";
        case A2SessionStateStopping:  return @"Stopping";
    }
    return [NSString stringWithFormat:@"Unknown(%ld)", (long)state];
}

- (BOOL)transitionTo:(A2SessionState)nextState {
    if (![[self class] isTransitionFrom:self.state to:nextState]) {
        _lastIllegalTransition = [NSString stringWithFormat:@"%@→%@",
                                  [[self class] nameForState:self.state],
                                  [[self class] nameForState:nextState]];
        return NO;
    }
    _state = nextState;
    _lastIllegalTransition = nil;   // 迁移成功后清掉上一次的拒绝记录，避免日志里出现陈旧值
    return YES;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<A2BackendSession %@>",
            [[self class] nameForState:self.state]];
}

@end
