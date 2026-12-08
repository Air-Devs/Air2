//
//  A2PojavBackendDiagnostics.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  口径与"为什么这样切"见头文件。这里只记两处实现上的选择：
//
//  ① provider 里的 block **每次现取**设置值（不缓存 BOOL）。
//     门面本身也是每次 launch 现调 provider（见 A2PojavBackend.h），两端一致 ⇒
//     「设置里改完立刻生效」是一条链上的事实，不是某一层碰巧没缓存。
//
//  ② `diagnosticLine` 每次**新建**一个门面实例，不复用、不存单例。
//     门面刻意没有单例（生命周期归协调方）；探测也照这个口径来，
//     否则这里会变成"实际只有一个实例、但看起来像两个"的假象。
//

#import "A2PojavBackendDiagnostics.h"

#import "A2PojavBackend.h"
#import "A2Log.h"

NSString *const A2PojavBackendEnabledDefaultsKey = @"backend.pojav.enabled";

/// provider 是否注入过。★只用于诊断行★（门面不暴露这个状态，也不该暴露：
/// 那会变成「第二份能力真相」，能力真相只有 `A2BackendCapabilities` 一份）。
static BOOL gProviderInstalled = NO;

@implementation A2PojavBackendDiagnostics

+ (BOOL)isEnabled {
    return [NSUserDefaults.standardUserDefaults boolForKey:A2PojavBackendEnabledDefaultsKey];
}

+ (void)setEnabled:(BOOL)enabled {
    BOOL before = [self isEnabled];
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setBool:enabled forKey:A2PojavBackendEnabledDefaultsKey];
    [defaults synchronize];

    // 判据行：带上"旧 → 新"，真机上才能和启动日志排时间线（只有新值的话，
    // 分不清"这次改的"还是"上次就是开的"）。
    [A2Log log:@"[POJAV-BACKEND][SWITCH] %@：%@ → %@",
     A2PojavBackendEnabledDefaultsKey, before ? @"开" : @"关", enabled ? @"开" : @"关"];
}

+ (void)installEnablementProvider {
    [A2PojavBackend setEnablementProvider:^BOOL{
        return [A2PojavBackendDiagnostics isEnabled];
    }];
    @synchronized (self) { gProviderInstalled = YES; }

    [A2Log criterion:@"[POJAV-BACKEND] provider 已注入（键 %@，当前=%@）",
     A2PojavBackendEnabledDefaultsKey, [self isEnabled] ? @"开" : @"关"];
}

+ (BOOL)isProviderInstalled {
    @synchronized (self) { return gProviderInstalled; }
}

+ (NSString *)diagnosticLine {
    A2PojavBackend *backend = [[A2PojavBackend alloc] init];

    // 后半段**逐字拼接**门面自己的 statusLine：格式只在门面里写一份。
    NSString *line = [NSString stringWithFormat:
                      @"[POJAV-BACKEND] probe provider=%@ armed=%d | %@",
                      [self isProviderInstalled] ? @"installed" : @"missing",
                      [self isEnabled] ? 1 : 0,
                      [backend statusLine]];

    [A2Log criterion:@"%@", line];
    return line;
}

@end
