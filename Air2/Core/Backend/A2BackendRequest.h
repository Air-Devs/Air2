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

/// JVM **入口**策略（JLI_Launch vs JNI_CreateJavaVM）。★与线程策略正交★：
/// 线程策略管「在哪个线程上跑」，入口策略管「用谁的启动器建 VM」。
///
/// 为什么必须显式化（这是合并主线 cace9bd 之后新增的一条硬约束）：
///   `a2_launch.m` 现在按 **Java 版本**分流 —— java-8 走 JLI、现代 JRE 走 JNI。
///   而 Pojav 上游的 `JavaLauncher` 一直是 `pJLI_Launch`（java-21 也是 JLI）。
///   如果 Pojav 经统一入口启动，它会**静默从 JLI 变成 JNI**：不报错、不告警，
///   只是 JVM 初始化路径换了 —— 症状可能出现得极晚（首帧、甚至进世界之后）。
///   所以入口策略必须是**数据**，由 `A2BackendCapabilities` 声明、policy 带出、
///   写进 request，host 只负责兑现；**任何一层都不许靠"默认值看起来对"来成立**。
typedef NS_ENUM(NSInteger, A2JvmEntryPolicy) {
    /// 交给 native 按 JRE 版本决定（java-8→JLI，现代→JNI）。self 链用这个。
    A2JvmEntryPolicyAuto = 0,
    /// 必须 `JLI_Launch`（Pojav 链）。★host 无法兑现时**必须失败**，不许退化★。
    A2JvmEntryPolicyJLI  = 1,
    /// 必须 `JNI_CreateJavaVM`。诊断/排障用，正常路径不设。
    A2JvmEntryPolicyJNI  = 2,
};

/// 入口策略的字符串形式（日志/判据行用；未知值给 `unknown(<n>)`，不静默当 Auto）。
FOUNDATION_EXPORT NSString *A2JvmEntryPolicyName(A2JvmEntryPolicy policy);

@interface A2BackendRequest : NSObject

// ---- 身份 ----
@property (nonatomic, copy, readonly) NSString *backendID;   // self / pojav
@property (nonatomic, copy, readonly) NSString *versionID;

// ---- JVM ----
@property (nonatomic, copy, readonly) NSString *javaHome;
@property (nonatomic, assign, readonly) NSInteger javaMajor;
@property (nonatomic, assign, readonly) A2JvmThreadPolicy threadPolicy;
/// JVM 入口策略。**默认 Auto**，Pojav 链必须为 `JLI`（见 `A2JvmEntryPolicy` 的注释）。
@property (nonatomic, assign, readonly) A2JvmEntryPolicy entryPolicy;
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

/// ★指定初始化器★（带入口策略，推荐所有新调用点用它）。
- (instancetype)initWithBackendID:(NSString *)backendID
                        versionID:(NSString *)versionID
                         javaHome:(NSString *)javaHome
                        javaMajor:(NSInteger)javaMajor
                     threadPolicy:(A2JvmThreadPolicy)threadPolicy
                      entryPolicy:(A2JvmEntryPolicy)entryPolicy
                         memoryMB:(NSInteger)memoryMB
                        mainClass:(NSString *)mainClass
                        classpath:(NSString *)classpath
                     jvmArguments:(NSArray<NSString *> *)jvmArguments
                 programArguments:(NSArray<NSString *> *)programArguments
                          gameDir:(NSString *)gameDir
                         dataHome:(NSString *)dataHome
                      environment:(NSDictionary<NSString *, NSString *> *)environment
                accountProjection:(nullable NSDictionary *)accountProjection NS_DESIGNATED_INITIALIZER;

/// 旧形态（`entryPolicy` 取 `Auto`）。保留是为了让既有调用点与测试不必改一轮，
/// 但**Pojav 链的新代码不许用它** —— 那样入口策略会静默变成 Auto，
/// 正是本字段要消灭的那种错误。等价于用上一个方法并传 `A2JvmEntryPolicyAuto`。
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
                accountProjection:(nullable NSDictionary *)accountProjection;

- (instancetype)init NS_UNAVAILABLE;

/// 结构化快照，用于日志与真机排障。★调用方负责脱敏后再落盘★。
- (NSDictionary<NSString *, id> *)JSONObject;

@end

NS_ASSUME_NONNULL_END
