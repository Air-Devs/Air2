//
//  A2PojavArgvBuilder.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import <Foundation/Foundation.h>
#import "A2BackendRequest.h"

NS_ASSUME_NONNULL_BEGIN

/// 组装 argv 失败的原因。★每一项都对应一个"不报错但会错"的输入★ ——
/// 这是这个类存在的全部理由：把「classpath 有两份」「-jar 进了选项区」
/// 「javaHome 是相对路径」这类**只在真机上才炸**的输入，在启动前一刻拒掉。
typedef NS_ENUM(NSInteger, A2PojavArgvErrorCode) {
    /// `javaHome` 为空。
    A2PojavArgvErrorNoJavaHome = 1,
    /// `javaHome` 不是绝对路径（`<javaHome>/bin/java` 会变成相对路径，JLI 找不到）。
    A2PojavArgvErrorJavaHomeNotAbsolute = 2,
    /// `mainClass` 为空。
    A2PojavArgvErrorNoMainClass = 3,
    /// `classpath` 为空（Pojav 主类一定在 jar 里，没有 classpath 必然 NoClassDefFoundError）。
    A2PojavArgvErrorNoClasspath = 4,
    /// `jvmArguments` 里自带 `-cp` / `-classpath` / `--class-path`。
    A2PojavArgvErrorClasspathDuplicated = 5,
    /// `jvmArguments` 里出现 `-jar`（JLI 选项区的 `-jar` 是 jar 模式，会与主类模式互斥）。
    A2PojavArgvErrorJarMode = 6,
    /// `jvmArguments` 里出现空串（VM 选项区里的空串没有任何含义，只会让参数错位）。
    A2PojavArgvErrorEmptyJvmArgument = 7,
    /// `memoryMB` 大到不像是 MB（多半是单位传成了字节）。
    A2PojavArgvErrorMemoryOutOfRange = 8,
    /// `request` 本身为 nil（不是"字段为空"—— 那会让日志把人引到 javaHome 上去）。
    A2PojavArgvErrorNoRequest = 9,
};

FOUNDATION_EXPORT NSString *const A2PojavArgvErrorDomain;

/// 组装结果。★只读★：argv 一旦算出来就不许再改 ——
/// 改它的地方只会在门面里，而门面不该有"再加工一次"的机会。
@interface A2PojavArgvPlan : NSObject

/// 完整 argv（含 `argv[0] = <javaHome>/bin/java`）。
@property (nonatomic, copy, readonly) NSArray<NSString *> *arguments;
/// 判据行（人能读的"按什么规则拼的"）。日志打它，别把规则散在代码里。
@property (nonatomic, copy, readonly) NSArray<NSString *> *notes;
/// 本次**补进去**的 `-Xmx` 值（MB）；0 = 没补（`jvmArguments` 已自带，或 `memoryMB <= 0`）。
@property (nonatomic, assign, readonly) NSInteger appendedMemoryMB;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

@end

/// `A2BackendRequest` → java 命令行 argv。
///
/// 契约（与 `A2BackendRequest` 的字段注释一致）：
///   `jvmArguments` **已拼好**，但约定**不含** `-cp` 与主类；`programArguments` 是主类之后的参数。
///   所以本类只做**拼接 + 校验**，不解释任何 `-D` / `-X` 的含义。
///
/// 拼出来的顺序（★不要再调整★，JLI 的选项区到主类为止）：
///
///     <javaHome>/bin/java  <jvmArguments…>  [-Xmx<mb>M]  -cp <classpath>  <mainClass>  <programArguments…>
///
/// 为什么 `-Xmx` 是"缺了才补"而不是"总是加"：`jvmArguments` 里已有 `-Xmx` 时再加一条，
/// HotSpot 取**最后一条**，于是两处配置里安静地以"后写的那条"为准 —— 这正是 O5
/// （不出现第二套偏好真相）要防的。缺了则必须补：iOS 上 JVM 默认堆会让 jetsam
/// 在进世界时静默杀掉进程（无崩溃报告、日志突然截断）。
@interface A2PojavArgvBuilder : NSObject

+ (nullable A2PojavArgvPlan *)planWithRequest:(A2BackendRequest *)request
                                        error:(NSError *_Nullable *_Nullable)error;

/// ★低层入口（等价于上一个，只是不经过 `A2BackendRequest`）★。
///
/// 为什么公开它：`A2BackendRequest` 的指定初始化器里有
/// `NSParameterAssert(mainClass.length > 0)`,**Debug 下根本构造不出非法的 request**
/// —— 于是本类那几条「空值拒绝」就成了不可测的代码。而 Release 构建会定义
/// `NS_BLOCK_ASSERTIONS`，assert 被编译掉 ⇒ 那些防御恰恰在最需要它的构建里才生效。
/// 把校验放进纯函数入口，测试才能真的走一遍它们。
+ (nullable A2PojavArgvPlan *)planWithJavaHome:(nullable NSString *)javaHome
                                  jvmArguments:(nullable NSArray<NSString *> *)jvmArguments
                                     classpath:(nullable NSString *)classpath
                                     mainClass:(nullable NSString *)mainClass
                              programArguments:(nullable NSArray<NSString *> *)programArguments
                                      memoryMB:(NSInteger)memoryMB
                                         error:(NSError *_Nullable *_Nullable)error;

@end

NS_ASSUME_NONNULL_END
