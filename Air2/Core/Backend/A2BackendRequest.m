//
//  A2BackendRequest.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2BackendRequest.h"

/// threadPolicy 的字符串形式（日志用）。未知值给 `unknown(<n>)`，不静默当 Dedicated。
static NSString *A2JvmThreadPolicyName(A2JvmThreadPolicy policy) {
    switch (policy) {
        case A2JvmThreadPolicyDedicated: return @"dedicated";
        case A2JvmThreadPolicyMain:      return @"main";
    }
    return [NSString stringWithFormat:@"unknown(%ld)", (long)policy];
}

@implementation A2BackendRequest

- (instancetype)initWithBackendID:(NSString *)backendID
                        versionID:(NSString *)versionID
                         javaHome:(NSString *)javaHome
                        javaMajor:(NSInteger)javaMajor
                     threadPolicy:(A2JvmThreadPolicy)threadPolicy
                         memoryMB:(NSInteger)memoryMB
                        mainClass:(NSString *)mainClass
                        classpath:(NSString *)classpath
                     jvmArguments:(NSArray<NSString *> *)jvmArguments
                 programArguments:(NSArray<NSString *> *)programArguments
                          gameDir:(NSString *)gameDir
                         dataHome:(NSString *)dataHome
                      environment:(NSDictionary<NSString *, NSString *> *)environment
                accountProjection:(nullable NSDictionary *)accountProjection {
    // 这四条是「请求本身就说不通」的情况，属于调用方 bug；用断言在开发期直接暴露。
    // 运行期不兜底：一个缺 mainClass 的请求走到后端只会变成一句难懂的 JLI 报错。
    NSParameterAssert(backendID.length > 0);
    NSParameterAssert(versionID.length > 0);
    NSParameterAssert(mainClass.length > 0);
    NSParameterAssert(javaMajor > 0);

    self = [super init];
    if (self) {
        _backendID = [backendID copy];
        _versionID = [versionID copy];
        _javaHome = [javaHome copy];
        _javaMajor = javaMajor;
        _threadPolicy = threadPolicy;
        _memoryMB = memoryMB;
        _mainClass = [mainClass copy];
        _classpath = [classpath copy];
        _jvmArguments = [jvmArguments copy] ?: @[];
        _programArguments = [programArguments copy] ?: @[];
        _gameDir = [gameDir copy];
        _dataHome = [dataHome copy];
        _environment = [environment copy] ?: @{};
        _accountProjection = [accountProjection copy];
    }
    return self;
}

- (instancetype)init {
    NSAssert(NO, @"A2BackendRequest 必须用 initWithBackendID:... 构造");
    return nil;
}

- (NSDictionary<NSString *, id> *)JSONObject {
    NSMutableDictionary<NSString *, id> *json = [NSMutableDictionary dictionary];
    json[@"backendID"] = self.backendID;
    json[@"versionID"] = self.versionID;
    json[@"javaHome"] = self.javaHome ?: @"";
    json[@"javaMajor"] = @(self.javaMajor);
    json[@"threadPolicy"] = A2JvmThreadPolicyName(self.threadPolicy);
    json[@"memoryMB"] = @(self.memoryMB);
    json[@"mainClass"] = self.mainClass;
    json[@"classpath"] = self.classpath ?: @"";
    json[@"jvmArguments"] = self.jvmArguments;
    json[@"programArguments"] = self.programArguments;
    json[@"gameDir"] = self.gameDir ?: @"";
    json[@"dataHome"] = self.dataHome ?: @"";
    json[@"environment"] = self.environment;
    // accountProjection 缺失时给 NSNull，保持「键集固定」（测试会断言键集不变）。
    json[@"accountProjection"] = self.accountProjection ?: (id)[NSNull null];
    return json;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<A2BackendRequest %@ %@ java=%ld %@ argv=%lu+%lu>",
            self.backendID, self.versionID, (long)self.javaMajor,
            A2JvmThreadPolicyName(self.threadPolicy),
            (unsigned long)self.jvmArguments.count,
            (unsigned long)self.programArguments.count];
}

@end
