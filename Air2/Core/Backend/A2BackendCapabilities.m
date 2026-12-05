//
//  A2BackendCapabilities.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2BackendCapabilities.h"

NSString *const A2BackendIDSelf  = @"self";
NSString *const A2BackendIDPojav = @"pojav";

@implementation A2BackendCapabilities

- (instancetype)initWithBackendID:(NSString *)backendID
                       javaMajors:(NSSet<NSNumber *> *)javaMajors
            supportsLegacyLWJGL2:(BOOL)supportsLegacyLWJGL2
               providesOwnSurface:(BOOL)providesOwnSurface
                     experimental:(BOOL)experimental
                     threadPolicy:(A2JvmThreadPolicy)threadPolicy {
    NSParameterAssert(backendID.length > 0);
    self = [super init];
    if (self) {
        _backendID = [backendID copy];
        _javaMajors = [javaMajors copy] ?: [NSSet set];
        _supportsLegacyLWJGL2 = supportsLegacyLWJGL2;
        _providesOwnSurface = providesOwnSurface;
        _experimental = experimental;
        _threadPolicy = threadPolicy;
    }
    return self;
}

- (instancetype)init {
    // 走 NS_UNAVAILABLE 编译期拦截；这里保留运行期兜底，避免 `[A2BackendCapabilities new]`
    // 这类动态写法悄悄造出一个「没有 backendID 的后端」。
    NSAssert(NO, @"A2BackendCapabilities 必须用 initWithBackendID:... 构造");
    return [self initWithBackendID:@"invalid"
                       javaMajors:[NSSet set]
            supportsLegacyLWJGL2:NO
               providesOwnSurface:NO
                     experimental:YES
                     threadPolicy:A2JvmThreadPolicyDedicated];
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<A2Backend %@ java=%@ lwjgl2=%@ ownSurface=%@ exp=%@ thread=%@>",
            self.backendID,
            [[self.javaMajors allObjects] componentsJoinedByString:@","],
            self.supportsLegacyLWJGL2 ? @"Y" : @"N",
            self.providesOwnSurface ? @"Y" : @"N",
            self.experimental ? @"Y" : @"N",
            self.threadPolicy == A2JvmThreadPolicyMain ? @"main" : @"dedicated"];
}

// ---------------------------------------------------------------------------
// 两张能力表
// ---------------------------------------------------------------------------
//
// self 的五条事实（都能在代码里指到出处）：
//   · java 17/21/25 —— a2_launch 走 JLI，仓内三个档位都验证过；**没有 8**：
//     LWJGL2 链路（1.12.2 及以前）自研侧从未实现，1.16.5 以下也没跑通过。
//   · supportsLegacyLWJGL2 = NO —— 同上，这是 1.17 成为硬下界的直接原因。
//   · providesOwnSurface = NO —— surface 由宿主给的 A2GameHostView 提供。
//   · experimental = NO —— 它是当前默认链路。
//   · threadPolicy = Dedicated —— `a2_launch_jvm_with_argv` 不要求调用方在主线程，
//     自研链的线程模型是「`a2_vmloader` 内部起 8MB 大栈线程建 VM」。把它改成 Main
//     等于改启动链行为，不是能力声明能决定的事。
//
// pojav 的五条事实（来源：fix/logging-pojav-renderer @ 1a6deae 的代码）：
//   · java 8/17/21/25 —— 四档 JRE 都在 CI 产物里；JavaLauncher 侧按版本 JSON 取档。
//   · supportsLegacyLWJGL2 = YES —— 这是引入它的**唯一理由**。
//   · providesOwnSurface = YES —— 它自己的 SurfaceViewController + egl_bridge 建面。
//   · threadPolicy = Main —— Pojav 的 `JLI_Launch` 靠 `-XstartOnFirstThread` 在
//     thread 0 上建 VM（`A2LaunchRunner` 的自研 argv 也注入了这一项，但自研链的
//     native 侧会自己处理线程；Pojav 侧不会 —— 这是两条链在**语义**上的真实差异）。
//   · experimental = YES —— 高版本可用性未真机验证（26.3 SDL 黑屏），标「实验」；
//     旧版本（≤1.16.5）虽然是它的主场，但整条链路在本仓仍是新接入，同样先标实验，
//     Phase 4 Gate 通过后再谈取消标记。
//
static A2BackendCapabilities *A2MakeSelfCapabilities(void) {
    return [[A2BackendCapabilities alloc] initWithBackendID:A2BackendIDSelf
                                                 javaMajors:[NSSet setWithArray:@[ @17, @21, @25 ]]
                                      supportsLegacyLWJGL2:NO
                                         providesOwnSurface:NO
                                               experimental:NO
                                               threadPolicy:A2JvmThreadPolicyDedicated];
}

static A2BackendCapabilities *A2MakePojavCapabilities(void) {
    return [[A2BackendCapabilities alloc] initWithBackendID:A2BackendIDPojav
                                                 javaMajors:[NSSet setWithArray:@[ @8, @17, @21, @25 ]]
                                      supportsLegacyLWJGL2:YES
                                         providesOwnSurface:YES
                                               experimental:YES
                                               threadPolicy:A2JvmThreadPolicyMain];
}

+ (NSDictionary<NSString *, A2BackendCapabilities *> *)registry {
    // dispatch_once：常量对象只构造一次，且对多线程读取安全。
    // ★不要改成可变字典 + 运行时注册★：那会让「能力」变成可被插件/设置篡改的东西。
    static NSDictionary<NSString *, A2BackendCapabilities *> *registry;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        A2BackendCapabilities *selfCaps = A2MakeSelfCapabilities();
        A2BackendCapabilities *pojavCaps = A2MakePojavCapabilities();
        registry = @{ selfCaps.backendID : selfCaps,
                      pojavCaps.backendID : pojavCaps };
    });
    return registry;
}

+ (A2BackendCapabilities *)selfCapabilities {
    return [self registry][A2BackendIDSelf];
}

+ (A2BackendCapabilities *)pojavCapabilities {
    return [self registry][A2BackendIDPojav];
}

@end
