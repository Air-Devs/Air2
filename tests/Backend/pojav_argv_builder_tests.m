//
//  pojav_argv_builder_tests.m
//  Air2 —— tests/Backend：Pojav argv 组装的纯逻辑单测
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  测什么（★直接链接真实实现★）：
//    Air2/Player/Backends/A2PojavArgvBuilder.m  +  A2BackendRequest.m
//
//  为什么值得测：这一类错误**全部不报错**，只表现为「游戏起不来」或「起得来但行为怪」：
//    · classpath 拼两处 ⇒ HotSpot 静默取后者 ⇒ NoClassDefFoundError，看不出哪来的；
//    · `-Xmx` 拼两处 ⇒ 取后者 ⇒ 设置里改的内存"不生效"；
//    · javaHome 相对路径 ⇒ 摸到 /bin/java ⇒ 报"找不到 JVM"，与真实原因无关；
//    · `-jar` 混进选项区 ⇒ a2_launch 判 jarMode 回退旧链（日志里只有一行 fatal）。
//  这些在真机上排查都要花几小时，而在这里是几行断言。
//
//  运行：python3 tests/Backend/run_backend_tests.py   （需 macOS + clang）
//

#import <Foundation/Foundation.h>

#import "A2PojavArgvBuilder.h"
#import "A2BackendRequest.h"

static int gPass = 0;
static int gFail = 0;

static void ok(BOOL cond, NSString *what) {
    if (cond) {
        gPass++;
        printf("PASS  %s\n", what.UTF8String);
    } else {
        gFail++;
        printf("FAIL  %s\n", what.UTF8String);
    }
}

static void eqStr(NSString *actual, NSString *expected, NSString *what) {
    BOOL same = (actual == nil && expected == nil) ||
                (actual != nil && expected != nil && [actual isEqualToString:expected]);
    if (!same) {
        gFail++;
        printf("FAIL  %s\n        期望：%s\n        实际：%s\n",
               what.UTF8String,
               expected ? expected.UTF8String : "(nil)",
               actual ? actual.UTF8String : "(nil)");
    } else {
        gPass++;
        printf("PASS  %s\n", what.UTF8String);
    }
}

static void eqInt(NSInteger actual, NSInteger expected, NSString *what) {
    if (actual != expected) {
        gFail++;
        printf("FAIL  %s\n        期望：%ld\n        实际：%ld\n",
               what.UTF8String, (long)expected, (long)actual);
    } else {
        gPass++;
        printf("PASS  %s\n", what.UTF8String);
    }
}

/// argv 数组整体比较（逐项），不一致时把两串都打出来 —— 只看第几项不同没法排查。
static void eqArgv(NSArray<NSString *> *actual, NSArray<NSString *> *expected, NSString *what) {
    BOOL same = (actual.count == expected.count);
    if (same) {
        for (NSUInteger i = 0; i < actual.count; i++) {
            if (![actual[i] isEqualToString:expected[i]]) { same = NO; break; }
        }
    }
    if (same) {
        gPass++;
        printf("PASS  %s\n", what.UTF8String);
        return;
    }
    gFail++;
    printf("FAIL  %s\n        期望(%lu)：%s\n        实际(%lu)：%s\n",
           what.UTF8String,
           (unsigned long)expected.count, [expected componentsJoinedByString:@" | "].UTF8String,
           (unsigned long)actual.count, [actual componentsJoinedByString:@" | "].UTF8String);
}

/// 断言「某段文字出现在 notes 里」。
static void notesHave(NSArray<NSString *> *notes, NSString *needle, NSString *what) {
    for (NSString *line in notes) {
        if ([line containsString:needle]) {
            gPass++;
            printf("PASS  %s\n", what.UTF8String);
            return;
        }
    }
    gFail++;
    printf("FAIL  %s\n        期望 notes 含：%s\n        实际：%s\n",
           what.UTF8String, needle.UTF8String,
           [notes componentsJoinedByString:@" / "].UTF8String);
}

/// 一个「正常」的 Pojav request：字段齐、jvmArguments 里没有 -cp / -Xmx。
static A2BackendRequest *MakeRequest(NSString *javaHome,
                                     NSArray<NSString *> *jvmArgs,
                                     NSString *classpath,
                                     NSString *mainClass,
                                     NSArray<NSString *> *programArgs,
                                     NSInteger memoryMB) {
    NSDictionary *env = @{ @"POJAV_HOME" : @"/var/mobile/pojav",
                           @"POJAV_GAME_DIR" : @"/var/mobile/pojav/instances/default" };
    // backendID 用字面量 `pojav`（= A2BackendIDPojav 的值）：常量定义在
    // A2BackendCapabilities.m，为一个字符串把那条依赖链（facts/matrix/profile）拉进
    // 本测试不划算。★若哪天改了后端 ID，这条会先红★（本测试只关心 argv，不关心选后端）。
    return [[A2BackendRequest alloc] initWithBackendID:@"pojav"
                                             versionID:@"1.16.5"
                                              javaHome:javaHome
                                             javaMajor:21
                                          threadPolicy:A2JvmThreadPolicyDedicated
                                           entryPolicy:A2JvmEntryPolicyJLI
                                              memoryMB:memoryMB
                                             mainClass:mainClass
                                             classpath:classpath
                                          jvmArguments:jvmArgs
                                      programArguments:programArgs
                                               gameDir:@"/var/mobile/pojav/instances/default"
                                              dataHome:@"/var/mobile/pojav"
                                           environment:env
                                     accountProjection:nil];
}

static NSString *const kJH = @"/var/mobile/pojav/java-21";

#pragma mark - 正常路径

static void TestHappyPath(void) {
    A2BackendRequest *req = MakeRequest(kJH,
                                        @[ @"-Dpojav.home=/var/mobile/pojav", @"-Dfile.encoding=UTF-8" ],
                                        @"/var/mobile/pojav/Java/air2-launch.jar:/var/mobile/pojav/Java/air2-pojav-core.jar",
                                        @"net.kdt.pojavlaunch.PojavLauncher",
                                        @[ @"-username", @"Steve" ],
                                        2048);
    NSError *err = nil;
    A2PojavArgvPlan *plan = [A2PojavArgvBuilder planWithRequest:req error:&err];
    ok(plan != nil, @"正常 request ⇒ 能组装");
    ok(err == nil, @"正常 request ⇒ 不带 error");

    eqArgv(plan.arguments, (@[ @"/var/mobile/pojav/java-21/bin/java",
                               @"-Dpojav.home=/var/mobile/pojav",
                               @"-Dfile.encoding=UTF-8",
                               @"-Xmx2048M",
                               @"-cp",
                               @"/var/mobile/pojav/Java/air2-launch.jar:/var/mobile/pojav/Java/air2-pojav-core.jar",
                               @"net.kdt.pojavlaunch.PojavLauncher",
                               @"-username",
                               @"Steve" ]),
           @"顺序：java <jvm-args> -Xmx -cp <cp> <main> <program>");

    eqInt(plan.appendedMemoryMB, 2048, @"appendedMemoryMB = 2048");
    notesHave(plan.notes, @"xmx=补 -Xmx2048M", @"判据行说明 -Xmx 是补的");
    notesHave(plan.notes, @"cp=唯一一处", @"判据行说明 classpath 只有一处");
}

static void TestSimpleMain(void) {
    // 最朴素的形态：无 jvm 参数、无程序参数、无内存 ⇒ 仍然要拼出合法 argv
    A2BackendRequest *req = MakeRequest(kJH, @[], @"/tmp/a.jar", @"A", @[], 0);
    A2PojavArgvPlan *plan = [A2PojavArgvBuilder planWithRequest:req error:NULL];
    eqArgv(plan.arguments, (@[ @"/var/mobile/pojav/java-21/bin/java",
                               @"-cp", @"/tmp/a.jar", @"A" ]),
           @"无 jvm/程序参数 ⇒ argv 只有 java -cp main");
    eqInt(plan.appendedMemoryMB, 0, @"memoryMB=0 ⇒ 不补 -Xmx");
    notesHave(plan.notes, @"xmx=未给", @"判据行明确「没给堆上限」（真机上这是 jetsam 风险）");
}

#pragma mark - -Xmx 的两种来源

static void TestXmxNotDuplicated(void) {
    // jvmArguments 已自带 -Xmx2G ⇒ 不再补，且 request.memoryMB 不再生效
    A2BackendRequest *req = MakeRequest(kJH,
                                        @[ @"-Xmx2G" ],
                                        @"/tmp/a.jar", @"A", @[], 4096);
    A2PojavArgvPlan *plan = [A2PojavArgvBuilder planWithRequest:req error:NULL];
    NSInteger xmxCount = 0;
    for (NSString *a in plan.arguments) {
        if ([a hasPrefix:@"-Xmx"]) xmxCount++;
    }
    eqInt(xmxCount, 1, @"jvmArguments 已有 -Xmx ⇒ 只出现一次（不重复拼）");
    eqInt(plan.appendedMemoryMB, 0, @"没有补 ⇒ appendedMemoryMB = 0");
    notesHave(plan.notes, @"沿用 jvmArguments 里的 -Xmx", @"判据行说明是沿用的");
}

static void TestXmxSeparatedForm(void) {
    // `-Xmx 2G`（值在下一个参数）也要认出来，否则会拼出两条 -Xmx
    A2BackendRequest *req = MakeRequest(kJH,
                                        @[ @"-Xmx", @"2G" ],
                                        @"/tmp/a.jar", @"A", @[], 4096);
    A2PojavArgvPlan *plan = [A2PojavArgvBuilder planWithRequest:req error:NULL];
    NSInteger xmxCount = 0;
    for (NSString *a in plan.arguments) {
        if ([a isEqualToString:@"-Xmx"] || [a hasPrefix:@"-Xmx"]) xmxCount++;
    }
    // `-Xmx` 与 `2G` 是两个 token，但只有前一个以 -Xmx 开头 ⇒ 计数应为 1
    eqInt(xmxCount, 1, @"-Xmx 2G 形态被认出 ⇒ 没有追加第三条 -Xmx");
    eqInt(plan.appendedMemoryMB, 0, @"-Xmx 2G 形态 ⇒ 不补");
}

#pragma mark - 逐条拒绝（每一条都对应一个"不报错但错"的输入）

/// ★为什么这些用低层入口★：`A2BackendRequest` 的指定初始化器里有
/// `NSParameterAssert(mainClass.length > 0)`，Debug 下**根本构造不出非法的 request**
/// —— 用它测「mainClass 为空被拒」只会测到 assert 崩溃。而 Release 构建定义了
/// `NS_BLOCK_ASSERTIONS`，assert 被编译掉 ⇒ 这些防御恰恰在最需要它的构建里才生效。
static void TestRejectViaLowLevel(void) {
    NSError *err = nil;

    ok([A2PojavArgvBuilder planWithJavaHome:nil jvmArguments:@[] classpath:@"/a.jar"
                                  mainClass:@"A" programArguments:@[] memoryMB:0
                                      error:&err] == nil,
       @"javaHome 为空 ⇒ 拒绝");
    eqInt(err.code, A2PojavArgvErrorNoJavaHome, @"错误码 = NoJavaHome");

    err = nil;
    ok([A2PojavArgvBuilder planWithJavaHome:@"java-21" jvmArguments:@[] classpath:@"/a.jar"
                                  mainClass:@"A" programArguments:@[] memoryMB:0
                                      error:&err] == nil,
       @"相对 javaHome ⇒ 拒绝");
    eqInt(err.code, A2PojavArgvErrorJavaHomeNotAbsolute, @"错误码 = JavaHomeNotAbsolute");

    err = nil;
    ok([A2PojavArgvBuilder planWithJavaHome:kJH jvmArguments:@[] classpath:@"/a.jar"
                                  mainClass:nil programArguments:@[] memoryMB:0
                                      error:&err] == nil,
       @"mainClass 为空 ⇒ 拒绝");
    eqInt(err.code, A2PojavArgvErrorNoMainClass, @"错误码 = NoMainClass");

    err = nil;
    ok([A2PojavArgvBuilder planWithJavaHome:kJH jvmArguments:@[] classpath:nil
                                  mainClass:@"A" programArguments:@[] memoryMB:0
                                      error:&err] == nil,
       @"classpath 为空 ⇒ 拒绝");
    eqInt(err.code, A2PojavArgvErrorNoClasspath, @"错误码 = NoClasspath");

    err = nil;
    ok([A2PojavArgvBuilder planWithJavaHome:kJH jvmArguments:nil classpath:@"/a.jar"
                                  mainClass:@"A" programArguments:nil memoryMB:0
                                      error:&err] != nil,
       @"nil 的 jvmArguments/programArguments ⇒ 归一成空数组（不拒，也不抛）");
}

/// 四种 classpath 写法都要被认出来：漏一种就会拼出两条 -cp，而 HotSpot 不报错。
static void TestRejectClasspathDuplicated(void) {
    NSArray<NSArray<NSString *> *> *forms = @[ @[ @"-cp", @"/x.jar" ],
                                               @[ @"-classpath", @"/x.jar" ],
                                               @[ @"-classpath=/x.jar" ],
                                               @[ @"--class-path", @"/x.jar" ] ];
    for (NSArray<NSString *> *form in forms) {
        NSError *err = nil;
        BOOL rejected = ([A2PojavArgvBuilder planWithJavaHome:kJH jvmArguments:form
                                                    classpath:@"/tmp/a.jar" mainClass:@"A"
                                             programArguments:@[] memoryMB:0
                                                         error:&err] == nil);
        ok(rejected && err.code == A2PojavArgvErrorClasspathDuplicated,
           [NSString stringWithFormat:@"jvmArguments 含 %@ ⇒ 拒绝（ClasspathDuplicated）",
            form.firstObject]);
    }
}

static void TestRejectJarMode(void) {
    NSError *err = nil;
    ok([A2PojavArgvBuilder planWithJavaHome:kJH jvmArguments:@[ @"-jar", @"/x.jar" ]
                                  classpath:@"/tmp/a.jar" mainClass:@"A"
                           programArguments:@[] memoryMB:0 error:&err] == nil,
       @"-jar 进选项区 ⇒ 拒绝");
    eqInt(err.code, A2PojavArgvErrorJarMode, @"错误码 = JarMode");
}

static void TestRejectEmptyJvmArg(void) {
    NSError *err = nil;
    ok([A2PojavArgvBuilder planWithJavaHome:kJH jvmArguments:@[ @"-Dx=1", @"" ]
                                  classpath:@"/tmp/a.jar" mainClass:@"A"
                           programArguments:@[] memoryMB:0 error:&err] == nil,
       @"VM 选项区有空串 ⇒ 拒绝");
    eqInt(err.code, A2PojavArgvErrorEmptyJvmArgument, @"错误码 = EmptyJvmArgument");
}

static void TestRejectAbsurdMemory(void) {
    // 8 GiB 传成字节：8589934592 MB ⇒ 若不挡，会拼出 -Xmx8589934592M
    NSError *err = nil;
    ok([A2PojavArgvBuilder planWithJavaHome:kJH jvmArguments:@[] classpath:@"/tmp/a.jar"
                                  mainClass:@"A" programArguments:@[] memoryMB:8589934592
                                      error:&err] == nil,
       @"memoryMB 量级离谱 ⇒ 拒绝");
    eqInt(err.code, A2PojavArgvErrorMemoryOutOfRange, @"错误码 = MemoryOutOfRange");
}

/// `request` 为 nil：★专用错误码★，不许借用 NoJavaHome。
///
/// 借用过的后果：日志写「javaHome 为空」，而实际是"根本没传 request" —— 排查方向
/// 从第一行就错了。这类错误码错位不会让任何测试变红，只会让真机排障多花一轮。
static void TestRejectNilRequest(void) {
    NSError *err = nil;
    ok([A2PojavArgvBuilder planWithRequest:nil error:&err] == nil, @"request 为 nil ⇒ 组不出 argv");
    eqInt(err.code, A2PojavArgvErrorNoRequest, @"错误码 = NoRequest(9)（不是 NoJavaHome）");
    ok([err.localizedDescription containsString:@"request"],
       @"原因文本说的是 request（不是 javaHome）");
}

/// 经 `A2BackendRequest` 的那条路也要有一条：证明「门面入口」与低层入口结论一致。
static void TestRequestPathAgrees(void) {    A2BackendRequest *req = MakeRequest(kJH, @[], @"/tmp/a.jar", @"A", @[], 512);
    NSError *lowErr = nil, *reqErr = nil;
    A2PojavArgvPlan *low = [A2PojavArgvBuilder planWithJavaHome:kJH jvmArguments:@[]
                                                      classpath:@"/tmp/a.jar" mainClass:@"A"
                                               programArguments:@[] memoryMB:512 error:&lowErr];
    A2PojavArgvPlan *viaReq = [A2PojavArgvBuilder planWithRequest:req error:&reqErr];
    eqArgv(viaReq.arguments, low.arguments, @"两条入口组出的 argv 逐字一致");
}

#pragma mark - 边界与幂等

static void TestEmptyProgramArgs(void) {
    // 程序参数里的空串是**合法**的（java 会把 "" 原样传给 main）⇒ 不许拒
    A2BackendRequest *req = MakeRequest(kJH, @[], @"/tmp/a.jar", @"A", @[ @"" ], 0);
    A2PojavArgvPlan *plan = [A2PojavArgvBuilder planWithRequest:req error:NULL];
    ok(plan != nil, @"程序参数里的空串是合法的（不该被当成 VM 参数空串拒掉）");
    eqStr(plan.arguments.lastObject, @"", @"空串程序参数原样保留在末尾");
}

static void TestDeterministic(void) {
    A2BackendRequest *req = MakeRequest(kJH, @[ @"-Dx=1" ], @"/tmp/a.jar", @"A", @[ @"p" ], 1024);
    A2PojavArgvPlan *a = [A2PojavArgvBuilder planWithRequest:req error:NULL];
    A2PojavArgvPlan *b = [A2PojavArgvBuilder planWithRequest:req error:NULL];
    eqArgv(a.arguments, b.arguments, @"同一 request 两次组装结果逐字一致");
    eqArgv(a.notes, b.notes, @"判据行也一致（不含时间戳/地址）");
}

static void TestArgv0IsJavaBinary(void) {
    A2BackendRequest *req = MakeRequest(kJH, @[], @"/tmp/a.jar", @"A", @[], 0);
    A2PojavArgvPlan *plan = [A2PojavArgvBuilder planWithRequest:req error:NULL];
    eqStr(plan.arguments.firstObject, @"/var/mobile/pojav/java-21/bin/java",
          @"argv[0] = <javaHome>/bin/java");
}

int main(void) {
    @autoreleasepool {
        printf("== A2PojavArgvBuilder 单测 ==\n");

        printf("== 正常路径 ==\n");
        TestHappyPath();
        TestSimpleMain();
        printf("== -Xmx 来源 ==\n");
        TestXmxNotDuplicated();
        TestXmxSeparatedForm();
        printf("== 逐条拒绝 ==\n");
        TestRejectViaLowLevel();
        TestRejectClasspathDuplicated();
        TestRejectJarMode();
        TestRejectEmptyJvmArg();
        TestRejectAbsurdMemory();
        TestRejectNilRequest();
        TestRequestPathAgrees();
        printf("== 边界与幂等 ==\n");
        TestEmptyProgramArgs();
        TestDeterministic();
        TestArgv0IsJavaBinary();

        printf("\n合计：PASS %d / FAIL %d\n", gPass, gFail);
        return gFail == 0 ? 0 : 1;
    }
}
