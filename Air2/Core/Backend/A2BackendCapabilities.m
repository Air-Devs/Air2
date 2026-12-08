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
                     threadPolicy:(A2JvmThreadPolicy)threadPolicy
                      entryPolicy:(A2JvmEntryPolicy)entryPolicy {
    NSParameterAssert(backendID.length > 0);
    self = [super init];
    if (self) {
        _backendID = [backendID copy];
        _javaMajors = [javaMajors copy] ?: [NSSet set];
        _supportsLegacyLWJGL2 = supportsLegacyLWJGL2;
        _providesOwnSurface = providesOwnSurface;
        _experimental = experimental;
        _threadPolicy = threadPolicy;
        _entryPolicy = entryPolicy;
    }
    return self;
}

- (instancetype)initWithBackendID:(NSString *)backendID
                       javaMajors:(NSSet<NSNumber *> *)javaMajors
            supportsLegacyLWJGL2:(BOOL)supportsLegacyLWJGL2
               providesOwnSurface:(BOOL)providesOwnSurface
                     experimental:(BOOL)experimental
                     threadPolicy:(A2JvmThreadPolicy)threadPolicy {
    return [self initWithBackendID:backendID
                        javaMajors:javaMajors
             supportsLegacyLWJGL2:supportsLegacyLWJGL2
                providesOwnSurface:providesOwnSurface
                      experimental:experimental
                      threadPolicy:threadPolicy
                       entryPolicy:A2JvmEntryPolicyAuto];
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
    return [NSString stringWithFormat:@"<A2Backend %@ java=%@ lwjgl2=%@ ownSurface=%@ exp=%@ thread=%@ entry=%@>",
            self.backendID,
            [[self.javaMajors allObjects] componentsJoinedByString:@","],
            self.supportsLegacyLWJGL2 ? @"Y" : @"N",
            self.providesOwnSurface ? @"Y" : @"N",
            self.experimental ? @"Y" : @"N",
            self.threadPolicy == A2JvmThreadPolicyMain ? @"main" : @"dedicated",
            A2JvmEntryPolicyName(self.entryPolicy)];
}

// ---------------------------------------------------------------------------
// 两张能力表
// ---------------------------------------------------------------------------
//
// self 的五条事实（都能在代码里指到出处）：
//   · java 8/17/21/25 —— 现代档位（17/21/25）走 a2_launch 主链；java-8 用于
//     1.12.2 及更早（与 lwjglx 兼容层配套，见 A2LaunchSession 的 1.12 分支）。
//   · supportsLegacyLWJGL2 = YES —— self 跑 1.0~1.12.2 走 **LWJGL 3.3.3 + lwjglx
//     兼容层 + KW gl4es**（A2LaunchSession 里 wantsLWJGL2=NO、1.12 分支选 333）。
//     语义是「支持 legacy LWJGL2 API」，实现不是真 lwjgl-2 fat jar。
//     ★1.13~1.16.5 仍是 self 的缺口（固定管线 GL、无 SFPEW/GL4ES 转译接线），
//     矩阵那段仍只给 pojav —— 本行能力声明不改变那条产品事实。★
//   · providesOwnSurface = NO —— surface 由宿主给的 A2GameHostView 提供。
//   · experimental = NO —— 它是当前默认链路。
//   · threadPolicy = Dedicated —— `a2_launch_jvm_with_argv` 不要求调用方在主线程，
//     自研链的线程模型是「`a2_vmloader` 内部起 8MB 大栈线程建 VM」。把它改成 Main
//     等于改启动链行为，不是能力声明能决定的事。
//   · entryPolicy = Auto —— 入口交给 native 按 JRE 版本分流（java-8→JLI、现代→JNI），
//     这正是自研链现在的既有行为，不需要覆盖。
//
// ★2026-12-07 修正★：此前本表写「self 无 java-8 / 不支持 LWJGL2、1.17 是硬下界」，
//   与 A2LaunchRunner/A2LaunchSession 的实际老版本路径（lwjglx 兼容层）矛盾。
//   据自研后端实测（1.0~1.12.2、1.17~26.2 均可启动），此处改正。
//
// pojav 的五条事实（来源：fix/logging-pojav-renderer @ 1a6deae 的代码）：
//   · java 8/17/21/25 —— 四档 JRE 都在 CI 产物里；JavaLauncher 侧按版本 JSON 取档。
//   · supportsLegacyLWJGL2 = YES —— 这是引入它的**唯一理由**。
//   · providesOwnSurface = YES —— 它自己的 SurfaceViewController + egl_bridge 建面。
//   · threadPolicy = Main —— Pojav 的 `JLI_Launch` 靠 `-XstartOnFirstThread` 在
//     thread 0 上建 VM（`A2LaunchRunner` 的自研 argv 也注入了这一项，但自研链的
//     native 侧会自己处理线程；Pojav 侧不会 —— 这是两条链在**语义**上的真实差异）。
//   · entryPolicy = JLI —— 上游 `JavaLauncher.m` 一直是 `pJLI_Launch`（含 java-21）。
//     合并主线 cace9bd 后 native 会按版本分流（现代→JNI），**所以这一项必须显式声明**：
//     否则 Pojav 经统一入口启动会静默从 JLI 变 JNI。
//   · experimental = YES —— 高版本可用性未真机验证（26.3 SDL 黑屏），标「实验」；
//     旧版本（≤1.16.5）虽然是它的主场，但整条链路在本仓仍是新接入，同样先标实验，
//     Phase 4 Gate 通过后再谈取消标记。
//
static A2BackendCapabilities *A2MakeSelfCapabilities(void) {
    return [[A2BackendCapabilities alloc] initWithBackendID:A2BackendIDSelf
                                                 javaMajors:[NSSet setWithArray:@[ @8, @17, @21, @25 ]]
                                      supportsLegacyLWJGL2:YES
                                         providesOwnSurface:NO
                                               experimental:NO
                                               threadPolicy:A2JvmThreadPolicyDedicated
                                                entryPolicy:A2JvmEntryPolicyAuto];
}

static A2BackendCapabilities *A2MakePojavCapabilities(void) {
    return [[A2BackendCapabilities alloc] initWithBackendID:A2BackendIDPojav
                                                 javaMajors:[NSSet setWithArray:@[ @8, @17, @21, @25 ]]
                                      supportsLegacyLWJGL2:YES
                                         providesOwnSurface:YES
                                               experimental:YES
                                               threadPolicy:A2JvmThreadPolicyMain
                                                entryPolicy:A2JvmEntryPolicyJLI];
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
