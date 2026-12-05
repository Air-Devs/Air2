//
//  A2BackendRequest.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  ★ADR-026★ 一次启动的**不可变、已解析**请求。
//
//  ## 为什么全 readonly，且只有工厂方法
//
//  后端的职责是「把 request 变成 JVM」，一个字节都不该改。字段全 readonly ⇒
//  编译期就没有 setter 可用，「后端偷偷改内存/换 javaHome/塞一个 -D」这类事
//  在类型层面就不成立。这不是风格问题：双后端最常见的腐化就是
//  「Pojav 那条路需要 XX，所以在后端里补一句」。
//
//  ## 为什么要 -JSONObject
//
//  真机排障时唯一可靠的依据是「这次到底用什么参数启动的」。`-JSONObject` 让
//  请求能以**结构化**形式进日志（而不是被人拼成一句人读文本后丢掉细节）。
//  ★写日志前必须经 A2Log 脱敏★：environment 与 accountProjection 里可能有 token。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// JVM 线程策略。★一个枚举，不是两套模型★（ADR-026 §5.2）：
/// 两套线程模型会让「为什么这条路能跑、那条不能」变成靠运气；
/// 做成枚举后，两种模式都能在同一个组件里被单独验证。
typedef NS_ENUM(NSInteger, A2JvmThreadPolicy) {
    /// 专用 pthread（现有 a2_vmloader 行为）：JLI_Launch 在自建线程上跑。
    A2JvmThreadPolicyDedicated = 0,
    /// 主线程（对应 `-XstartOnFirstThread` 语义）。
    A2JvmThreadPolicyMain      = 1,
};

@interface A2BackendRequest : NSObject

// ---- 身份 ----
@property (nonatomic, copy, readonly) NSString *backendID;   // self / pojav
@property (nonatomic, copy, readonly) NSString *versionID;

// ---- JVM ----
@property (nonatomic, copy, readonly) NSString *javaHome;
@property (nonatomic, assign, readonly) NSInteger javaMajor;
@property (nonatomic, assign, readonly) A2JvmThreadPolicy threadPolicy;
@property (nonatomic, assign, readonly) NSInteger memoryMB;

// ---- 启动参数（全部已拼好，后端不再加工）----
@property (nonatomic, copy, readonly) NSString *mainClass;
@property (nonatomic, copy, readonly) NSString *classpath;                    // 冒号分隔
@property (nonatomic, copy, readonly) NSArray<NSString *> *jvmArguments;      // 不含 -cp / 主类
@property (nonatomic, copy, readonly) NSArray<NSString *> *programArguments;  // 主类之后的参数

// ---- 数据 ----
@property (nonatomic, copy, readonly) NSString *gameDir;
@property (nonatomic, copy, readonly) NSString *dataHome;
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSString *> *environment;
/// 账号的**只读投影**（不是 A2Account 本体：后端不得改账号状态）。
@property (nonatomic, copy, readonly, nullable) NSDictionary *accountProjection;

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
                accountProjection:(nullable NSDictionary *)accountProjection NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

/// 结构化快照，用于日志与真机排障。★调用方负责脱敏后再落盘★。
- (NSDictionary<NSString *, id> *)JSONObject;

@end

NS_ASSUME_NONNULL_END
