//
//  A2PojavArgvBuilder.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2PojavArgvBuilder.h"

NSString *const A2PojavArgvErrorDomain = @"A2PojavArgvErrorDomain";

/// `memoryMB` 的合理上界（MB）。超过它基本只有一种解释：调用方把**字节**当成了 MB
/// （例如 8 GiB 传成 8589934592 ⇒ `-Xmx8589934592M` ≈ 8 PB）。
///
/// 为什么这里**不**用 `A2LaunchMemory` 的天花板（6144）：那是 self 链的**预算**结论
/// （按设备物理内存收敛），而本类是 Pojav 链的**形状翻译** —— Pojav 的内存档位由它
/// 自己的设置给出（`PojavMemoryProjection` 负责钳制）。在这里再钳一次就是第二套预算，
/// 两处不一致时要靠猜。这里只挡"明显不是 MB"的量级错误。
static const NSInteger kA2PojavArgvMaxPlausibleMB = 65536;   // 64 GiB

/// 私有指定初始化器：只在 `A2PojavArgvBuilder` 里用，不进头文件
/// （外部能构造它 = 外部能造出一份"看起来合法"的 argv）。
@interface A2PojavArgvPlan ()
- (instancetype)initWithArguments:(NSArray<NSString *> *)arguments
                            notes:(NSArray<NSString *> *)notes
                 appendedMemoryMB:(NSInteger)appendedMemoryMB;
@end

@implementation A2PojavArgvPlan

- (instancetype)initWithArguments:(NSArray<NSString *> *)arguments
                            notes:(NSArray<NSString *> *)notes
                 appendedMemoryMB:(NSInteger)appendedMemoryMB {
    self = [super init];
    if (self) {
        _arguments = [arguments copy];
        _notes = [notes copy];
        _appendedMemoryMB = appendedMemoryMB;
    }
    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<A2PojavArgvPlan argc=%lu xmx=%ld notes=%lu>",
            (unsigned long)self.arguments.count,
            (long)self.appendedMemoryMB,
            (unsigned long)self.notes.count];
}

@end

#pragma mark - 选项识别

/// 是否为"给定 classpath"的选项。四种写法都要认：漏一种就会拼出两条 classpath，
/// 而 HotSpot 对重复 `-cp` **不报错**（后者生效）⇒ 游戏用错 classpath，报
/// `NoClassDefFoundError` 却看不出是哪来的。
static BOOL A2ArgvIsClasspathOption(NSString *arg) {
    if ([arg isEqualToString:@"-cp"] || [arg isEqualToString:@"-classpath"] ||
        [arg isEqualToString:@"--class-path"]) {
        return YES;
    }
    return [arg hasPrefix:@"-classpath="] || [arg hasPrefix:@"--class-path="];
}

/// 是否为 jar 模式选项。只在**选项区**（主类之前）有意义；本类只看 `jvmArguments`。
static BOOL A2ArgvIsJarOption(NSString *arg) {
    return [arg isEqualToString:@"-jar"] || [arg hasPrefix:@"-jar="];
}

/// `jvmArguments` 里是否已经给了 `-Xmx`（两种写法：`-Xmx2G` / `-Xmx 2G`）。
static BOOL A2ArgvHasMaxHeapOption(NSArray<NSString *> *jvmArguments) {
    for (NSString *arg in jvmArguments) {
        if ([arg isEqualToString:@"-Xmx"]) return YES;              // 值在下一个参数
        if (arg.length > 4 && [arg hasPrefix:@"-Xmx"]) return YES;   // -Xmx2G
    }
    return NO;
}

#pragma mark - 组装

@interface A2PojavArgvBuilder ()
/// 统一失败出口：★保证「返回 nil 就一定带 error」★ ——
/// 只有 nil 没有原因的失败，在门面里只能显示"未知错误"。
+ (nullable A2PojavArgvPlan *)failWithCode:(A2PojavArgvErrorCode)code
                                   message:(NSString *)message
                                     error:(NSError *_Nullable *_Nullable)error;
@end

@implementation A2PojavArgvBuilder

+ (nullable A2PojavArgvPlan *)planWithRequest:(A2BackendRequest *)request
                                        error:(NSError *_Nullable *_Nullable)error {
    if (request == nil) {
        // ★专用码★：以前借用 NoJavaHome，日志会把「没传 request」读成「javaHome 为空」，
        //   于是排查方向从第一行就错了。
        return [self failWithCode:A2PojavArgvErrorNoRequest
                          message:@"request 为空（没有可组装的启动请求）"
                            error:error];
    }
    return [self planWithJavaHome:request.javaHome
                     jvmArguments:request.jvmArguments
                        classpath:request.classpath
                        mainClass:request.mainClass
                 programArguments:request.programArguments
                         memoryMB:request.memoryMB
                            error:error];
}

+ (nullable A2PojavArgvPlan *)planWithJavaHome:(nullable NSString *)javaHome
                                  jvmArguments:(nullable NSArray<NSString *> *)jvmArguments
                                     classpath:(nullable NSString *)classpath
                                     mainClass:(nullable NSString *)mainClass
                              programArguments:(nullable NSArray<NSString *> *)programArguments
                                      memoryMB:(NSInteger)memoryMB
                                         error:(NSError *_Nullable *_Nullable)error {
    // ---- ① 必需字段 ----
    // 空值一律**拒绝**而不是"用默认值补"：javaHome 空会摸到 /bin/java，
    // classpath 空会得到一个必然 NoClassDefFoundError 的启动 —— 两者都在
    // JVM 深处失败，日志离现场很远。
    if (javaHome.length == 0) {
        return [self failWithCode:A2PojavArgvErrorNoJavaHome
                          message:@"request.javaHome 为空"
                            error:error];
    }
    if (![javaHome hasPrefix:@"/"]) {
        return [self failWithCode:A2PojavArgvErrorJavaHomeNotAbsolute
                          message:[NSString stringWithFormat:
                                   @"request.javaHome 不是绝对路径：%@（<javaHome>/bin/java 会变成相对路径）",
                                   javaHome]
                            error:error];
    }
    if (mainClass.length == 0) {
        return [self failWithCode:A2PojavArgvErrorNoMainClass
                          message:@"mainClass 为空"
                            error:error];
    }
    if (classpath.length == 0) {
        return [self failWithCode:A2PojavArgvErrorNoClasspath
                          message:@"classpath 为空"
                            error:error];
    }

    // ---- ② 选项区合法性（每一条都是"HotSpot 不报错但行为错"的输入）----
    // nil 归一成空数组：`addObjectsFromArray:nil` 会抛异常，而 `for (x in nil)` 不会 ——
    // 两者行为不一致比"少一个参数"难查得多。
    NSArray<NSString *> *jvmArgs = jvmArguments ?: @[];
    NSArray<NSString *> *progArgs = programArguments ?: @[];
    for (NSString *arg in jvmArgs) {
        if (arg.length == 0) {
            return [self failWithCode:A2PojavArgvErrorEmptyJvmArgument
                              message:@"request.jvmArguments 里有空串（VM 选项区不允许空参数）"
                                error:error];
        }
        if (A2ArgvIsClasspathOption(arg)) {
            return [self failWithCode:A2PojavArgvErrorClasspathDuplicated
                              message:[NSString stringWithFormat:
                                       @"request.jvmArguments 里已有 %@：classpath 只能有一处"
                                       @"（两处时 HotSpot 静默取后者）", arg]
                                error:error];
        }
        if (A2ArgvIsJarOption(arg)) {
            return [self failWithCode:A2PojavArgvErrorJarMode
                              message:[NSString stringWithFormat:
                                       @"request.jvmArguments 里出现 %@：jar 模式与主类模式互斥"
                                       @"（且会让 a2_launch 走回退旧链）", arg]
                                error:error];
        }
    }

    // ---- ③ 补 -Xmx（缺了才补）----
    NSInteger appendedMB = 0;
    if (A2ArgvHasMaxHeapOption(jvmArgs)) {
        // 已有 ⇒ 不动。调用方的值优先 —— 本类不是预算决策者。
    } else if (memoryMB > 0) {
        if (memoryMB > kA2PojavArgvMaxPlausibleMB) {
            return [self failWithCode:A2PojavArgvErrorMemoryOutOfRange
                              message:[NSString stringWithFormat:
                                       @"memoryMB=%ld 超过合理上界 %ld MB（多半是单位传成了字节）",
                                       (long)memoryMB, (long)kA2PojavArgvMaxPlausibleMB]
                                error:error];
        }
        appendedMB = memoryMB;
    }

    // ---- ④ 拼接 ----
    NSMutableArray<NSString *> *argv = [NSMutableArray arrayWithCapacity:jvmArgs.count + 8];
    NSString *javaBinary = [javaHome stringByAppendingPathComponent:@"bin/java"];
    [argv addObject:javaBinary];                 // argv[0]：a2_launch 的 R3 会丢弃它
    [argv addObjectsFromArray:jvmArgs];
    if (appendedMB > 0) {
        [argv addObject:[NSString stringWithFormat:@"-Xmx%ldM", (long)appendedMB]];
    }
    [argv addObject:@"-cp"];
    [argv addObject:classpath];
    [argv addObject:mainClass];
    [argv addObjectsFromArray:progArgs];

    // ---- ⑤ 判据行 ----
    NSMutableArray<NSString *> *notes = [NSMutableArray array];
    [notes addObject:[NSString stringWithFormat:@"argv0=%@", javaBinary]];
    [notes addObject:[NSString stringWithFormat:@"jvm-args=%lu", (unsigned long)jvmArgs.count]];
    if (appendedMB > 0) {
        [notes addObject:[NSString stringWithFormat:
                          @"xmx=补 -Xmx%ldM（jvmArguments 未给；memoryMB=%ld）",
                          (long)appendedMB, (long)memoryMB]];
    } else if (A2ArgvHasMaxHeapOption(jvmArgs)) {
        [notes addObject:@"xmx=沿用 jvmArguments 里的 -Xmx（不重复补）"];
    } else {
        [notes addObject:@"xmx=未给（memoryMB<=0 且 jvmArguments 无 -Xmx）"
                      @"→ JVM 默认堆，iOS 上易被 jetsam 静默杀"];
    }
    [notes addObject:@"cp=唯一一处（-cp）"];
    [notes addObject:[NSString stringWithFormat:@"main=%@", mainClass]];
    [notes addObject:[NSString stringWithFormat:@"program-args=%lu",
                      (unsigned long)progArgs.count]];

    return [[A2PojavArgvPlan alloc] initWithArguments:argv
                                                notes:notes
                                     appendedMemoryMB:appendedMB];
}

+ (nullable A2PojavArgvPlan *)failWithCode:(A2PojavArgvErrorCode)code
                                   message:(NSString *)message
                                     error:(NSError *_Nullable *_Nullable)error {
    if (error) {
        *error = [NSError errorWithDomain:A2PojavArgvErrorDomain
                                     code:code
                                 userInfo:@{ NSLocalizedDescriptionKey : message ?: @"" }];
    }
    return nil;
}

@end
