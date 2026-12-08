//
//  PojavMemoryProjection.m
//  Air2
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  实现见头文件。★只用 Foundation★（所以能被 tests/Backend 直编直跑）。
//

#import "PojavMemoryProjection.h"

@implementation PojavMemoryPlan

- (instancetype)initWithEffectiveHeapMB:(NSInteger)effectiveHeapMB
                         deviceMemoryMB:(NSInteger)deviceMemoryMB
                        processLimitMB:(NSInteger)processLimitMB
                            requestedMB:(NSInteger)requestedMB
                                   mode:(A2LaunchMemoryMode)mode
                       clampedByCeiling:(BOOL)clampedByCeiling
                            probeSource:(NSString *)probeSource {
    self = [super init];
    if (self) {
        _effectiveHeapMB = effectiveHeapMB;
        _deviceMemoryMB = deviceMemoryMB;
        _processLimitMB = processLimitMB;
        _requestedMB = requestedMB;
        _mode = mode;
        _clampedByCeiling = clampedByCeiling;
        _probeSource = [probeSource copy];
    }
    return self;
}

- (NSString *)modeName {
    return (self.mode == A2LaunchMemoryModeManual) ? @"manual" : @"auto";
}

- (NSString *)summaryLine {
    // 字段顺序与命名保持稳定：它是判据行，会被 `grep "\[POJAV-MEM\]"` 抓。
    return [NSString stringWithFormat:
            @"[POJAV-MEM] mode=%@ req=%ld ceiling=%ld xmx=%ld clamped=%d phys=%ld src=%@",
            self.modeName,
            (long)self.requestedMB,
            (long)self.processLimitMB,
            (long)self.effectiveHeapMB,
            self.clampedByCeiling ? 1 : 0,
            (long)self.deviceMemoryMB,
            self.probeSource];
}

@end

/// ★注入的提供者★：只在启动前由门面设一次，之后只读。
/// 用 `@synchronized` 而不是裸静态变量：设与读可能不在同一线程
/// （门面在主线程设，`JavaLauncher` 在启动后台线程读），而这是**唯一**一处跨线程状态。
static PojavMemoryInputProvider _inputProvider = nil;

@implementation PojavMemoryProjection

void PojavMemoryProjectionSetInputProvider(PojavMemoryInputProvider provider) {
    @synchronized([PojavMemoryProjection class]) {
        // ARC 下必须 copy：栈上的 block 出了作用域就没了。
        _inputProvider = [provider copy];
    }
}

void PojavMemoryProjectionClearInputProvider(void) {
    PojavMemoryProjectionSetInputProvider(nil);
}

+ (BOOL)hasInjectedInputs {
    @synchronized([PojavMemoryProjection class]) {
        return _inputProvider != nil;
    }
}

+ (PojavMemoryPlan *)planWithInjectedInputs {
    PojavMemoryInputProvider provider = nil;
    @synchronized([PojavMemoryProjection class]) {
        provider = _inputProvider;
    }
    if (provider != nil) {
        PojavMemoryPlan *plan = provider();
        if (plan != nil) {
            return plan;
        }
        // provider 返回 nil ⇒ 当成「这次没探测到」而不是崩。
        // （不要在这里编一个值出来：编出来的值无法与「真的算过」区分。）
    }
    return [self planWithProbe:nil requestedMB:0 mode:A2LaunchMemoryModeAuto];
}

+ (PojavMemoryPlan *)planWithProbe:(A2MemoryProbe *)probe
                       requestedMB:(NSInteger)requestedMB
                              mode:(A2LaunchMemoryMode)mode {
    if (probe == nil) {
        // ★nil 不等于「0MB 可用」★：它是「没探测」。两个读数都给 0，由 A2LaunchMemory
        // 走默认值保底（并且 probeSource 会如实标 default），不要在这里擅自填一个魔法数。
        return [self planWithAvailableMB:0 physicalMB:0 requestedMB:requestedMB mode:mode];
    }
    return [self planWithAvailableMB:probe.availableMB
                          physicalMB:probe.physicalMB
                         requestedMB:requestedMB
                                mode:mode];
}

+ (PojavMemoryPlan *)planWithAvailableMB:(NSInteger)availableMB
                              physicalMB:(NSInteger)physicalMB
                             requestedMB:(NSInteger)requestedMB
                                    mode:(A2LaunchMemoryMode)mode {
    A2MemoryProbe *probe = [A2MemoryProbe probeWithAvailableMB:availableMB physicalMB:physicalMB];

    // ① 安全顶：预算算法的唯一实现在 A2LaunchMemory，本文件只调它（不复制公式）。
    NSInteger ceiling = [A2LaunchMemory safeHeapCeilingMBForProbe:probe];

    // ② 最终 -Xmx：手动档超顶会被压回安全顶（这一步同时负责 min/max 钳制）。
    NSInteger xmx = [A2LaunchMemory xmxMBWithCeilingMB:ceiling
                                                  mode:mode
                                           requestedMB:requestedMB];

    // ③ 「钳制是否真的发生」只认一个判据：手动档给了正数、且最终值比它小。
    //    ★不要用「requested > ceiling」单独判★：两者相等时也算「没被压」，
    //    而 requested 为负数/0 时上游语义就是走自动档，不该报 clamped。
    BOOL clamped = (mode == A2LaunchMemoryModeManual &&
                    requestedMB > 0 &&
                    xmx < requestedMB);

    return [[PojavMemoryPlan alloc] initWithEffectiveHeapMB:xmx
                                            deviceMemoryMB:physicalMB
                                           processLimitMB:ceiling
                                               requestedMB:requestedMB
                                                      mode:mode
                                          clampedByCeiling:clamped
                                               probeSource:probe.source];
}

@end
