//
//  A2LaunchPlan.m
//  Air2
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  启动计划产出实现。规格：D:\CTF\_AIR2_LAUNCH_PATH.md §①/§②；
//  Java 侧消费者：JavaApp/src/launcher/dev/airdevs/air2/launch/A2LaunchPlan.java（schema=1）。
//
//  ★本文件刻意只做「版本 JSON 语义 + 账号取值」这件业务★：
//    · 不解析 .class 文件、不下载、不碰 UI；
//    · 不拼 classpath 字符串（那是 Natives R4 的唯一单点，见 a2_resourcepaths.h）；
//    · 不建 VM、不调 JNI（那是 Natives/Context）。
//

#import "A2LaunchPlan.h"
#import "A2LaunchContract.h"   // 契约常量（入口主类名 / --plan / 类加载器名 / schema）
#import "A2LaunchMemory.h"     // Utils 叶子层 —— ★Java 档位判据的唯一实现★（见 usesG1TuningForJavaMajorVersion:）
#import "A2Log.h"

static NSString *const A2LaunchPlanErrorDomain = @"A2LaunchPlan";

static NSError *A2PlanError(NSString *message) {
    return [NSError errorWithDomain:A2LaunchPlanErrorDomain
                               code:1
                           userInfo:@{ NSLocalizedDescriptionKey: message }];
}

// ---------------------------------------------------------------------------
// MC 版本 JSON 的 rules 求值（子集）
// ---------------------------------------------------------------------------
// 语义与官方 LaunchRules 的【常用子集】一致：**最后一条命中的规则决定结果**；
// 规则表为空 ⇒ 允许。未实现的维度（features 求解器、os.version 正则）一律
// **保守判为不命中**（宁可少加载一个库，也不把不该加载的加载进来）。
static BOOL A2PlanRulesAllow(id rulesObject) {
    if (![rulesObject isKindOfClass:NSArray.class]) return YES;   // 无 rules ⇒ 允许
    NSArray *rules = (NSArray *)rulesObject;
    if (rules.count == 0) return YES;

    BOOL allowed = NO;   // 有规则但一条都没命中 ⇒ 不允许（官方语义）
    for (id item in rules) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *rule = (NSDictionary *)item;

        BOOL matched = YES;
        NSDictionary *os = rule[@"os"];
        if ([os isKindOfClass:NSDictionary.class]) {
            id name = os[@"name"];
            if ([name isKindOfClass:NSString.class]) {
                // iOS 的 os.name 是 Darwin，但 MC 的库规则按 "osx" 描述 macOS 系。
                NSString *n = (NSString *)name;
                if (![n isEqualToString:@"osx"] && ![n isEqualToString:@"darwin"]) matched = NO;
            }
            id arch = os[@"arch"];
            if ([arch isKindOfClass:NSString.class]) {
#if defined(__aarch64__) || defined(__arm64__) || defined(A2_PLAN_ARCH_ARM64)
                NSString *host = @"arm64";
#elif defined(__x86_64__)
                NSString *host = @"x86_64";
#else
                NSString *host = @"arm64";
#endif
                if (![(NSString *)arch isEqualToString:host]) matched = NO;
            }
            // os.version：官方用正则；iOS 上无法保证对齐 ⇒ 保守判为不命中
            if ([os[@"version"] isKindOfClass:NSString.class]) matched = NO;
        }
        if ([rule[@"features"] isKindOfClass:NSDictionary.class]) matched = NO;

        if (matched) {
            id action = rule[@"action"];
            if ([action isKindOfClass:NSString.class]) {
                allowed = [(NSString *)action isEqualToString:@"allow"];
            }
        }
    }
    return allowed;
}

// `${…}` 占位符替换（一次替换全部已知键；未知占位符原样保留，便于真机一眼看出漏了哪个）。
static NSString *A2PlanSubstitute(NSString *text, NSDictionary<NSString *, NSString *> *table) {
    if ([text rangeOfString:@"${"].location == NSNotFound) return text;
    NSMutableString *out = [NSMutableString stringWithString:text];
    for (NSString *key in table) {
        NSString *token = [NSString stringWithFormat:@"${%@}", key];
        [out replaceOccurrencesOfString:token
                             withString:(table[key] ?: @"")
                                options:0
                                  range:NSMakeRange(0, out.length)];
    }
    return out;
}

static NSString *A2PlanString(id value) {
    return [value isKindOfClass:NSString.class] ? (NSString *)value : @"";
}

// `group:artifact:version` ⇒ Maven 相对路径（downloads.artifact.path 缺失时的兜底）。
static NSString *A2PlanMavenRelativePath(NSString *mavenName) {
    NSArray<NSString *> *parts = [mavenName componentsSeparatedByString:@":"];
    if (parts.count < 3) return nil;
    NSArray<NSString *> *groupId = [parts[0] componentsSeparatedByString:@"."];
    NSString *artifact = parts[1];
    NSString *version = parts[2];
    return [NSString stringWithFormat:@"%@/%@/%@/%@-%@.jar",
            [groupId componentsJoinedByString:@"/"], artifact, version, artifact, version];
}

@interface A2LaunchPlan ()

@property (nonatomic, copy, readwrite) NSString *versionID;
@property (nonatomic, copy, readwrite) NSString *mainClass;
@property (nonatomic, copy, readwrite) NSArray<NSString *> *arguments;
@property (nonatomic, copy, readwrite) NSDictionary<NSString *, NSString *> *properties;
@property (nonatomic, copy, readwrite) NSArray<NSString *> *classpath;
@property (nonatomic, copy, readwrite, nullable) NSString *nativeLibrary;
@property (nonatomic, copy, readwrite, nullable) A2LaunchRuntimeFacts *runtimeFacts;

@end

@implementation A2LaunchPlan

#pragma mark - 合并 inheritsFrom

+ (nullable NSDictionary *)mergedVersionJSONFromDirectory:(NSString *)versionDir
                                                versionID:(NSString *)versionID
                                                    error:(NSError *_Nullable *_Nullable)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSDictionary *> *chain = [NSMutableArray array];   // 父在前
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSString *current = versionID;

    for (NSInteger depth = 0; depth < 8 && current.length > 0; depth++) {
        if ([seen containsObject:current]) {
            if (error) *error = A2PlanError([NSString stringWithFormat:@"版本继承成环：%@", current]);
            return nil;
        }
        [seen addObject:current];

        NSString *path = [versionDir stringByAppendingPathComponent:
                          [current stringByAppendingPathExtension:@"json"]];
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (data.length == 0) {
            if (error) *error = A2PlanError([NSString stringWithFormat:@"版本 json 不存在：%@", path]);
            return nil;
        }
        NSError *parseError = nil;
        id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:&parseError];
        if (![object isKindOfClass:NSDictionary.class]) {
            if (error) *error = A2PlanError([NSString stringWithFormat:@"版本 json 解析失败：%@（%@）",
                                             path, parseError.localizedDescription ?: @"非对象"]);
            return nil;
        }
        [chain insertObject:(NSDictionary *)object atIndex:0];

        id parent = ((NSDictionary *)object)[@"inheritsFrom"];
        current = [parent isKindOfClass:NSString.class] ? (NSString *)parent : nil;
    }

    if (chain.count == 0) {
        if (error) *error = A2PlanError(@"版本继承链为空");
        return nil;
    }

    NSMutableDictionary *merged = [NSMutableDictionary dictionary];
    NSMutableArray *libraries = [NSMutableArray array];
    NSMutableArray *gameArgs = [NSMutableArray array];
    NSMutableArray *jvmArgs = [NSMutableArray array];

    for (NSDictionary *node in chain) {
        for (NSString *key in node) {
            if ([key isEqualToString:@"libraries"] ||
                [key isEqualToString:@"arguments"] ||
                [key isEqualToString:@"minecraftArguments"]) {
                continue;   // 三者单独合并（追加语义）
            }
            merged[key] = node[key];
        }
        if ([node[@"libraries"] isKindOfClass:NSArray.class]) {
            [libraries addObjectsFromArray:(NSArray *)node[@"libraries"]];
        }
        id args = node[@"arguments"];
        if ([args isKindOfClass:NSDictionary.class]) {
            id game = ((NSDictionary *)args)[@"game"];
            if ([game isKindOfClass:NSArray.class]) [gameArgs addObjectsFromArray:(NSArray *)game];
            id jvm = ((NSDictionary *)args)[@"jvm"];
            if ([jvm isKindOfClass:NSArray.class]) [jvmArgs addObjectsFromArray:(NSArray *)jvm];
        } else if ([args isKindOfClass:NSArray.class]) {
            [gameArgs addObjectsFromArray:(NSArray *)args];   // 极老格式
        }
        // legacy：minecraftArguments 是空格分隔的单串（子节点覆盖父节点）
        if ([node[@"minecraftArguments"] isKindOfClass:NSString.class]) {
            merged[@"minecraftArguments"] = node[@"minecraftArguments"];
        }
    }

    if (libraries.count > 0) merged[@"libraries"] = libraries;
    NSMutableDictionary *arguments = [NSMutableDictionary dictionary];
    if (jvmArgs.count > 0)  arguments[@"jvm"]  = jvmArgs;
    if (gameArgs.count > 0) arguments[@"game"] = gameArgs;
    if (arguments.count > 0) merged[@"arguments"] = arguments;

    return merged;
}

#pragma mark - 产出计划

+ (nullable instancetype)planForVersionDirectory:(NSString *)versionDir
                                       versionID:(NSString *)versionID
                                     accountDict:(NSDictionary<NSString *, NSString *> *)account
                                         gameDir:(NSString *)gameDir
                                       assetsDir:(NSString *)assetsDir
                                    librariesDir:(NSString *)librariesDir
                                  versionJarPath:(nullable NSString *)versionJarPath
                                    runtimeFacts:(nullable A2LaunchRuntimeFacts *)runtimeFacts
                                           error:(NSError *_Nullable *_Nullable)error {
    NSDictionary *json = [self mergedVersionJSONFromDirectory:versionDir
                                                   versionID:versionID
                                                       error:error];
    if (!json) return nil;
    return [self planFromVersionJSON:json
                           versionID:versionID
                         accountDict:account
                             gameDir:gameDir
                           assetsDir:assetsDir
                        librariesDir:librariesDir
                      versionJarPath:versionJarPath
                        runtimeFacts:runtimeFacts
                               error:error];
}

+ (nullable instancetype)planFromVersionJSON:(NSDictionary *)json
                                   versionID:(NSString *)versionID
                                 accountDict:(NSDictionary<NSString *, NSString *> *)account
                                     gameDir:(NSString *)gameDir
                                   assetsDir:(NSString *)assetsDir
                                librariesDir:(NSString *)librariesDir
                              versionJarPath:(nullable NSString *)versionJarPath
                                runtimeFacts:(nullable A2LaunchRuntimeFacts *)runtimeFacts
                                       error:(NSError *_Nullable *_Nullable)error {
    NSString *mainClass = A2PlanString(json[@"mainClass"]);
    if (mainClass.length == 0) {
        if (error) *error = A2PlanError(@"版本 JSON 缺 mainClass（无法产出启动计划）");
        return nil;
    }

    // ---- classpath：版本客户端 jar + 允许加载的 libraries（显式路径，无通配）----
    NSMutableArray<NSString *> *classpath = [NSMutableArray array];
    if (versionJarPath.length > 0) [classpath addObject:versionJarPath];

    NSArray *libraries = [json[@"libraries"] isKindOfClass:NSArray.class] ? (NSArray *)json[@"libraries"] : @[];
    for (id item in libraries) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *library = (NSDictionary *)item;
        if (!A2PlanRulesAllow(library[@"rules"])) continue;

        NSString *relative = nil;
        NSDictionary *downloads = library[@"downloads"];
        if ([downloads isKindOfClass:NSDictionary.class]) {
            NSDictionary *artifact = ((NSDictionary *)downloads)[@"artifact"];
            if ([artifact isKindOfClass:NSDictionary.class]) {
                NSString *path = A2PlanString(((NSDictionary *)artifact)[@"path"]);
                if (path.length > 0) relative = path;
            }
        }
        if (relative.length == 0) {
            NSString *name = A2PlanString(library[@"name"]);
            if (name.length > 0) relative = A2PlanMavenRelativePath(name);
        }
        if (relative.length > 0) {
            [classpath addObject:[librariesDir stringByAppendingPathComponent:relative]];
        }
    }

    // ---- arguments：替换占位符（账号 / 目录 / 版本）----
    NSString *assetsIndexName = A2PlanString(json[@"assetIndex"]);
    if (assetsIndexName.length == 0) assetsIndexName = A2PlanString(json[@"assets"]);

    NSDictionary<NSString *, NSString *> *table = @{
        @"auth_player_name"  : (account[@"username"]    ?: @""),
        @"auth_uuid"         : (account[@"uuid"]        ?: @""),
        @"auth_access_token" : (account[@"accessToken"] ?: @""),
        @"auth_session"      : (account[@"accessToken"] ?: @""),
        @"user_type"         : (account[@"userType"]    ?: @"legacy"),
        @"version_name"      : (versionID ?: @""),
        @"version_type"      : A2PlanString(json[@"type"]).length ? A2PlanString(json[@"type"]) : @"release",
        @"game_directory"    : (gameDir ?: @""),
        @"assets_root"       : (assetsDir ?: @""),
        @"assets_index_name" : assetsIndexName,
        @"game_assets"       : (assetsDir ?: @""),
        @"resolution_width"  : @"1280",
        @"resolution_height" : @"720",
        @"clientid"          : @"air2",
        @"auth_xuid"         : @"",
        // ★必须给合法 JSON★(真机 1.7.10/1.12.2 崩溃根因)：MC 把 --userProperties 的值当 JSON 解析，
        //   漏替换时会拿到字面量 "${user_properties}" ⇒ gson 抛
        //   "Expected BEGIN_OBJECT but was STRING at line 1 column 1" ⇒ Main.main 直接崩。
        @"user_properties"   : @"{}",
    };

    NSMutableArray<NSString *> *arguments = [NSMutableArray array];
    NSMutableArray *gameList = nil;
    id args = json[@"arguments"];
    if ([args isKindOfClass:NSDictionary.class]) {
        id game = ((NSDictionary *)args)[@"game"];
        if ([game isKindOfClass:NSArray.class]) gameList = (NSMutableArray *)game;
    } else if ([args isKindOfClass:NSArray.class]) {
        gameList = (NSMutableArray *)args;
    } else if ([json[@"minecraftArguments"] isKindOfClass:NSString.class]) {
        // legacy：单串按空白切分
        NSString *legacy = (NSString *)json[@"minecraftArguments"];
        gameList = [NSMutableArray arrayWithArray:[legacy componentsSeparatedByString:@" "]];
    }
    for (id item in (gameList ?: @[])) {
        if ([item isKindOfClass:NSString.class]) {
            [arguments addObject:A2PlanSubstitute((NSString *)item, table)];
        } else if ([item isKindOfClass:NSDictionary.class]) {
            NSDictionary *entry = (NSDictionary *)item;
            if (!A2PlanRulesAllow(entry[@"rules"])) continue;
            id value = entry[@"value"];
            if ([value isKindOfClass:NSString.class]) {
                [arguments addObject:A2PlanSubstitute((NSString *)value, table)];
            } else if ([value isKindOfClass:NSArray.class]) {
                for (id v in (NSArray *)value) {
                    if ([v isKindOfClass:NSString.class]) {
                        [arguments addObject:A2PlanSubstitute((NSString *)v, table)];
                    }
                }
            }
        }
    }

    // ---- properties：需要「在 MC / LWJGL 任何类加载之前」落下的系统属性 ----
    // ★只放能给出真值的条目★：渲染器/后端相关的属性取值依赖 Core/Renderer 的选择，
    //   本单未接线 ⇒ 这里保持空表，宁可让 Java 侧什么都不设，也不写一个猜的值。
    //   ★注意：屏幕相关的两项（glfw.windowSize / UIScreen.maximumFramesPerSecond）不走这里★ ——
    //   它们读起来是**类装载时**的静态块（GLFW.java:538/557），必须早于 A2Entry 落属性，
    //   所以由 VM 级 `-D` 下发（见 runtimeFacts 与 jvmOptionsWithMemoryMB:）。
    NSDictionary<NSString *, NSString *> *properties = @{};

    A2LaunchPlan *plan = [[A2LaunchPlan alloc] init];
    plan.versionID = versionID ?: @"";
    plan.mainClass = mainClass;
    plan.arguments = arguments;
    plan.properties = properties;
    plan.classpath = classpath;
    plan.nativeLibrary = NSBundle.mainBundle.executablePath;
    plan.runtimeFacts = runtimeFacts;   // ★原样持有；nil 就在 -D 那步什么都不下发★
    return plan;
}

#pragma mark - 输出

- (NSDictionary *)JSONObject {
    NSMutableDictionary *object = [NSMutableDictionary dictionary];
    object[@"schema"] = @(A2LaunchPlanSchema);
    object[@"mainClass"] = self.mainClass;
    object[@"arguments"] = self.arguments;
    object[@"properties"] = self.properties;
    object[@"classpath"] = self.classpath;
    if (self.nativeLibrary.length > 0) object[@"nativeLibrary"] = self.nativeLibrary;
    return object;
}

- (BOOL)writeToFile:(NSString *)path error:(NSError *_Nullable *_Nullable)error {
    NSError *serializeError = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:[self JSONObject]
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:&serializeError];
    if (data.length == 0) {
        if (error) *error = serializeError ?: A2PlanError(@"启动计划序列化失败");
        return NO;
    }
    BOOL ok = [data writeToFile:path options:NSDataWritingAtomic error:error];
    if (ok) {
        [A2Log log:@"[A2-PLAN] 启动计划写盘 %@（主类=%@，参数=%lu 条，库=%lu 条）",
         path.lastPathComponent, self.mainClass,
         (unsigned long)self.arguments.count, (unsigned long)self.classpath.count];
    }
    return ok;
}

- (NSArray<NSString *> *)jvmOptionsWithMemoryMB:(NSInteger)memoryMB
                                javaMajorVersion:(NSInteger)javaMajorVersion {
    NSMutableArray<NSString *> *options = [NSMutableArray array];

    // ---- ① 堆：初始堆小、上限由调用方按设备预算给出（见 A2LaunchMemory + Player 的 [MEM] 判据行）----
    //   · -Xms128M：出处老线 JavaLauncher.m:1958。初始堆压小 ⇒ 启动/常驻 footprint 低；
    //     与「-Xms≈-Xmx 减少伸缩抖动」相斥，老线选了前者（低内存设备上常驻更重要）。
    //   · memoryMB<=0 ⇒ 两条都不下发（既有语义：没有堆指令就交给 JVM 默认）。
    if (memoryMB > 0) {
        // ★2026-10-18★ 允许用偏好键覆盖堆上限（排查「系统杀进程」用）：
        //   真机日志显示 MC 跑到 60s 时进程被系统杀掉（无信号栈 ⇒ SIGKILL/jetsam），
        //   先把 Xmx 调小验证是不是内存问题。键 A2XmxMB（0/未设 = 用自动预算）。
        NSInteger overrideMB = [NSUserDefaults.standardUserDefaults integerForKey:@"A2XmxMB"];
        if (overrideMB > 0 && overrideMB < memoryMB) {
            memoryMB = overrideMB;
            [A2Log criterion:@"[A2-MEM] ★Xmx 被偏好键覆盖★ 自动预算已改用 %ldM（键 A2XmxMB）", (long)memoryMB];
        }
        [options addObject:@"-Xms128M"];
        [options addObject:[NSString stringWithFormat:@"-Xmx%ldM", (long)memoryMB]];
    }

    // ---- ② 非堆上限：★这一组按真机崩溃报告改过✗★ ----
    //   【证据】iPhone 17 Pro / iOS 27.2 崩溃报告(SIGABRT)：
    //     JNI_CreateJavaVM → Threads::create_vm → universe_init → Metaspace::global_initialize →
    //     CompressedKlassPointers::initialize(...) → report_fatal → abort
    //   ⇒ 本平台(受限地址空间/JIT 区)★建不出压缩类指针区✗★；老线早已因此显式关闭它：
    //     runtime_native/Natives/JavaLauncher.m:2563 与 :3469 ⇒ `-XX:-UseCompressedClassPointers`
    //   ⇒ 因此：①不再下发 CompressedClassSpaceSize（那是"要求开启压缩类指针"的参数，与上面相冲）
    //            ②显式下发 -XX:-UseCompressedClassPointers（照老线已验证行为）
    //   其余封顶项(MaxMetaspace/CodeCache/DirectMemory)老线都没设 ⇒ 本轮先★只保留老线验证过的那套✗★，
    //   需要时再逐项加回并用真机数据标定。
    [options addObject:@"-XX:-UseCompressedClassPointers"];

    // ---- ③ 线程栈 + 软引用宽限（出处：老线 JavaLauncher.m:2429-2430）----
    //   · -Xss1m：JVM 在本平台每线程 commit 2MB，而 MC 线程多、栈深用不到 ⇒ 压到桌面 Linux 默认 1MB。
    //   · SoftRefLRUPolicyMSPerMB=250：软引用（材质/模型缓存）宽限从每 MB 空闲堆 1s 降到 250ms，
    //     压力下及时释放而不是 GC 空转。两项与 GC 选择无关，Java 8/17+ 通用。
    [options addObject:@"-Xss1m"];
    [options addObject:@"-XX:SoftRefLRUPolicyMSPerMB=250"];

    // ---- ④ GC：★按 Java 档位分参数集★（档位判据的唯一实现 = A2LaunchMemory）----
    //   Java 17+ ⇒ G1 调优；Java 8（及未知档）⇒ 一条 GC 参数都不加，保持 JVM 默认 GC。
    //   出处：老线 JavaLauncher.m:2407+ —— 「仅对 Java 17+ 启用 G1GC 调优；Java 8 的 G1GC 不够成熟，
    //   保持默认」。★未知档按 8 处理★是安全侧选择：给 Java 8 加 G1 参数会让 JVM 直接起不来。
    //   · UseStringDeduplication 是实验特性 ⇒ 需先 UnlockExperimentalVMOptions（老线同款）。
    // ★诊断开关(2026-10-17)★ A2XintMode=YES(默认) ⇒ 加 -Xint：纯解释器、不生成任何 JIT 代码。
    //   目的：区分「卡在 JIT/code cache」与「卡在 VM 其它初始化」。定位完必须关掉。
    //   结论(真机 2026-10-17):-Xint 下★依然卡在同一处✗★ ⇒ 卡点与 JIT 无关 ⇒ 默认关。
    id a2xintVal = [NSUserDefaults.standardUserDefaults objectForKey:@"A2XintMode"];
    BOOL a2xint = (a2xintVal == nil) ? NO : [NSUserDefaults.standardUserDefaults boolForKey:@"A2XintMode"];
    if (a2xint) {
        [options addObject:@"-Xint"];
    }

    if ([A2LaunchMemory usesG1TuningForJavaMajorVersion:javaMajorVersion]) {
        [options addObject:@"-XX:+UnlockExperimentalVMOptions"];
        [options addObject:@"-XX:+UseG1GC"];
        [options addObject:@"-XX:MaxGCPauseMillis=50"];       // 目标停顿 50ms（默认 200ms）；软目标，不强制
        [options addObject:@"-XX:+UseStringDeduplication"];   // MC 大量重复字符串；G1 特性，仅 G1 下有
    }

    // ---- ③″ JIT / CodeCache（★出处：老线 Natives/JavaLauncher.m:2327-2384，真机跑通过的参数集★）----
    //   真机症状对照：只带 -XX:-UseCompressedClassPointers 时，「阶段6 创建 JVM」之后
    //   进程无声停住（日志停在 OpenJDK 的 deprecation 警告）。老线同一台机器能起，
    //   差的就是下面这组 —— 它们决定 JIT 代码缓存如何在 iOS 上取得可执行内存：
    //     · DisablePrimordialThreadGuardPages：避开随机栈保护页分配崩溃（老线 :2329）
    //     · Reserved/Initial/Expansion：CodeCache 满会导致 SIGILL（老线 :2365-2367，附实测注释）
    //     · MirrorMappedCodeCache：iOS 26+ 把 JIT 代码映射进调试器分配的 RX 区（老线 :2380）
    //       ★仅 Java 17+/21/25★：Java 8 的 libjvm 不识别该参数（老线 ISSUE-FIX #70）
    if (![options containsObject:@"-XX:+UnlockExperimentalVMOptions"]) {
        [options addObject:@"-XX:+UnlockExperimentalVMOptions"];   // 上面三条属于实验/诊断选项
    }
    [options addObject:@"-XX:+DisablePrimordialThreadGuardPages"];
    // ★真机请求洪水(2026-10-17)★：MirrorMappedCodeCache 是★按 16KB 页★向调试器要
    //   “祝福”(cmd 4：读+m 写+M 两条命令/页)的 —— 64MB 代码缓存 = 4096 页 ≈ 8000 条请求，
    //   这就是 StikDebug 里 6300+ 请求的来源。
    // ★JIT 区大小跟随 code cache★：真机 lastlog-63 里 libjvm 打的是
    //   「[JIT26] Requesting 16 MB for JIT mapping」——16m 就来自当时的 code cache 值。
    //   10-24 曾据此恢复 64m（与老 Air 同档），但 12-12 证明 64m 在 java-8 上会把
    //   `Chunk::new` 的 64MB 需求顶到进程上限（见下面 a2ccMB 注释）⇒ 现在按 JRE 分档。
    NSInteger a2ccMB = [NSUserDefaults.standardUserDefaults integerForKey:@"A2CodeCacheMB"];
    if (a2ccMB <= 0) {
        // ★默认值按 JRE 分档★（真机 2026-10-25 / 2026-12-12 两次同款 OOM）
        //   报错原文（两次逐字相同）：
        //     # Native memory allocation (malloc) failed to allocate 67108912 bytes for Chunk::new
        //   即 java-8 的 C2 编译器要一次性拿 64MB 连续内存；进程给不出 ⇒ JVM fatal ⇒ 表现为「闪退」。
        //   · 10-25 用 `78b6391`（java-8 64m→16m）修好过；
        //   · 12-05 为把 JIT 区恢复成 64m（老 Air 同档）又改回 64m，把 OOM 带了回来
        //     （12-12 真机：1.12.2 + java-8 + -Xmx2152，崩在 GL 初始化）。
        //   ⇒ 折中 32m：JIT 区随 code cache 走，32MB 对 1.12.2 够用；
        //     要 64m 用 A2CodeCacheMB=64，要 16m（10-25 验证过的值）用 A2CodeCacheMB=16。
        //   17/21/25 保持 64MB：它们的 C2 是分块分配，不会一次要 64MB（26.2 从未报过）。
        a2ccMB = (javaMajorVersion == 8) ? 32 : 64;
    }
    if (a2ccMB > 64) a2ccMB = 64;
    [options addObject:[NSString stringWithFormat:@"-XX:ReservedCodeCacheSize=%ldm", (long)a2ccMB]];
    if (javaMajorVersion == 8) {
        // ★老 Air 同款★ Initial=16m、扩容步长 4m（默认 64K 太小，小步扩容会撞"没有连续空间"）
        //   ★初始值不得大于 Reserved★（A2CodeCacheMB 可低到 8m）：否则 JVM 的
        //   InitialCodeCacheSize 会与 Reserved 打架，启动即报参数非法。
        NSInteger initMB = MIN((NSInteger)16, a2ccMB);
        [options addObject:[NSString stringWithFormat:@"-XX:InitialCodeCacheSize=%ldm", (long)initMB]];
        [options addObject:@"-XX:CodeCacheExpansionSize=4m"];
        // ★判据行用实际值★（原先把 "Reserved=64m" 写死，设了 A2CodeCacheMB 也照打 64m —— 假判据）
        [A2Log criterion:@"[A2-JIT] java-8 代码缓存：Reserved=%ldm Initial=%ldm Expansion=4m（32m 为默认；"
                         "hs_err 见 Chunk::new ⇒ 设 A2CodeCacheMB=16 或降 A2MemMB）",
                        (long)a2ccMB, (long)initMB];
    } else {
        [options addObject:[NSString stringWithFormat:@"-XX:InitialCodeCacheSize=%ldm", (long)MIN(a2ccMB, (NSInteger)2)]];
        [options addObject:@"-XX:CodeCacheExpansionSize=1m"];
    }
    // ★开关(真机证据 2026-10-17)★:我们请求 64MB 的 JIT 区,但调试器只交付了
    //   ★16384 字节✗★(见 [A2JIT] region … size=16384) ⇒ MirrorMappedCodeCache 要把 64MB
    //   code cache 映射进 16KB 区里,VM 在初始化期跑 JIT 代码时卡住。
    //   ⇒ 默认★不开镜像映射★(让 JVM 走自己的 code cache 分配),需要时置偏好键
    //     A2UseMirrorCodeCache=YES 开回。
    // ★对齐原版★：Air 原版在 iOS26+ 上默认就带 -XX:+MirrorMappedCodeCache（老线
    //   JavaLauncher.m:2377-2384）。之前我把它默认关了是为了排查，现在恢复默认开；
    //   要关就显式把偏好键 A2UseMirrorCodeCache 置 NO。
    // ★单变量实验(2026-10-17 夜)★ 真机证据：MirrorMappedCodeCache=true 时 JVM 把 16MB
    //   code cache 镜射进我们那 16KB 的 JIT 区，随后★卡在第一条 Java 代码 java.lang.String.<clinit>✗★
    //   （call_class_initializer ← initialize_java_lang_classes ← create_vm）。
    //   ⇒ 默认改成★关✗★，让 JVM 用自己的 code cache 分配（进程在调试器下可执行内存本就可申请）。
    //   要恢复镜射：偏好键 A2UseMirrorCodeCache = YES。
    id a2mirrorVal = [NSUserDefaults.standardUserDefaults objectForKey:@"A2UseMirrorCodeCache"];
    // ★2026-11-08 默认关闭 Mirror★
    //   MirrorMappedCodeCache 是按 16KB 页向调试器要祝福：64MB ≈ 4096 页 × 2 条 ≈ 8000 条请求。
    //   老 Air 从不传它（[ISSUE-FIX] #70: Java 8 -> skip），全程只有 1 发 brk #0x69 要整块 JIT 区。
    //   要回退做对照：偏好键 A2UseMirrorCodeCache = YES。
    // ★2026-11-08 回到 o 的默认★ fmt165o 实测：Mirror=1（java-17）、[JIT26] 只发 1 发 64MB、
    //   没有任何刷屏 ⇒ Mirror 不是洪水源。设 A2UseMirrorCodeCache=NO 可关掉做对照。
    BOOL a2useMirror = (a2mirrorVal == nil) ? YES : [NSUserDefaults.standardUserDefaults boolForKey:@"A2UseMirrorCodeCache"];
    [A2Log criterion:@"[A2JIT] MirrorMappedCodeCache=%d（键 A2UseMirrorCodeCache 未设 ⇒ 默认开；设 NO 可关）",
          (int)a2useMirror];
    // ★2026-12-05 真机结论（lastlog-64）★
    //   java-8 的 Corretto 8u472 同样必须走 MirrorMappedCodeCache：
    //   · 缺 flag / 缺 XNU_HAS_TXM ⇒ 退回普通 mmap，call_stub 卡在 code cache +0xc0；
    //   · 默认下发 + XNU_HAS_TXM=1 ⇒ [JIT26] Requesting 64MB → Got JIT mapping → VM 通过。
    //   因此 java-8 也默认加；要回退做对照，设偏好键 A2UseMirrorCodeCache=NO。
    //   注意：Pojav 1.8.0 的 libjvm 不认识该 flag；本包固定 Corretto 8u472。
    if (a2useMirror && (javaMajorVersion == 8 || javaMajorVersion >= 17)) {
        [options addObject:@"-XX:+MirrorMappedCodeCache"];
        [A2Log criterion:@"[A2-JIT] 下发 -XX:+MirrorMappedCodeCache（java-%ld；默认开）", (long)javaMajorVersion];
    } else if (javaMajorVersion == 8) {
        [A2Log criterion:@"[A2-JIT] java-8 跳过 -XX:+MirrorMappedCodeCache（A2UseMirrorCodeCache=NO）"];
    }

    // ---- ③‴ 建 VM 卡死诊断（★临时★）----
    //   真机现象：阶段6「创建 JVM」之后只剩 OpenJDK 的 deprecation 警告，再无输出。
    //   VM 自己的统一日志能把这中间的初始化阶段逐条打出来（输出量很小），
    //   卡住的最后一行即是断点。定位到原因后这行随即删除。
    //   ★必须按 JRE 门控★：`-Xlog:` 是 Java 9+ 的统一日志选项，Java 8 的 VM 会
    //   直接报 `Unrecognized option: -Xlog:init=debug:stderr` ⇒ `JNI_CreateJavaVM`
    //   失败（整条 java-8 路线一行代码废掉，矩阵 §4-③）。Java 8 走静默（老线的
    //   `-Xloggc:` 那套也不再追加：本链已无需要它定位的问题）。
    // ★2026-11-08 真机证据★ 这 5 条 -Xlog 在设备上写出 38,000 行 stderr，
    //   首帧被拖到 109 秒（lastlog-276：VM 计时到 108.985s 才崩）。
    //   ⇒ 默认全部关闭；要诊断时置 A2VMDiagAll=YES 再开。
    if (javaMajorVersion >= 9 && [[NSUserDefaults.standardUserDefaults objectForKey:@"A2VMDiagInit"] boolValue]) {
        [options addObject:@"-Xlog:init=debug:stderr"];   // ★必须指定 stderr★：App 里 stdout 无处可去
    } else {
        [A2Log criterion:@"[A2-JRE] java-%ld 不认 -Xlog（Java 9+ 才有）⇒ 本条诊断选项不下发（否则建 VM 必失败）",
              (long)javaMajorVersion];
    }

    // ★追加类路径的唯一可行方式（Java 9+）：必须带，否则 A2Entry 追加 MC 库时被模块系统挡下。
    // ★实验开关(2026-10-17)★ 真机探针:卡在 JavaCalls::call_helper(VM 初始化期就在执行 Java 代码),
    //  头号嫌疑 = VM 在 initPhase 里构造自定义系统类加载器 ⇒ 默认★不下发★;
    //  需要时把偏好键 A2UseSystemClassLoader 置 YES 恢复(A2Entry 会退回反射 addURL,功能等价)。
    // ★全量探针(2026-10-17)★ A2VMDiagAll(默认 YES) ⇒ 让 JVM 自己把初始化过程打出来：
    //   · class+load/class+init：卡住时最后加载/初始化的类一目了然
    //   · safepoint/gc：区分“卡在等锁”与“卡在 JIT/GC”
    //   · PrintFlagsFinal：核对哪些参数真的生效了（例如 MirrorMappedCodeCache 是否存在）
    //   定位完默认关。
    {
        id diagVal = [NSUserDefaults.standardUserDefaults objectForKey:@"A2VMDiagAll"];
        BOOL diagAll = (diagVal == nil) ? NO : [NSUserDefaults.standardUserDefaults boolForKey:@"A2VMDiagAll"];
        // ★同样按 JRE 门控★：这 4 条 `-Xlog:*` 也是 Java 9+ 语法，Java 8 上
        //   `-Xlog:class+load=…` 一样是 `Unrecognized option` ⇒ 建 VM 失败。
        if (diagAll && javaMajorVersion >= 9) {
            [options addObject:@"-Xlog:class+load=info:stderr"];
            [options addObject:@"-Xlog:class+init=debug:stderr"];
            [options addObject:@"-Xlog:safepoint=info:stderr"];
            [options addObject:@"-Xlog:gc=info:stderr"];
            [options addObject:@"-XX:+UnlockDiagnosticVMOptions"];
            [options addObject:@"-XX:+PrintFlagsFinal"];
        } else if (diagAll) {
            [A2Log criterion:@"[A2-JRE] java-%ld ⇒ 全量 -Xlog 探针整组不下发（Java 9+ 语法）", (long)javaMajorVersion];
        }
    }

    // ★2026-10-18 真机证据★ 必须下发系统类加载器：
    //   真机日志 A2Entry 抛 “无法向系统类加载器追加类路径。请让 margv 带
    //   -Djava.system.class.loader=…A2GameClassLoader”，并附 InaccessibleObjectException
    //   （module java.base does not "opens java.net"）——Java 9+ 用反射 addURL 已不可行。
    //   ⇒ 默认开；要退回反射路径可置 A2UseSystemClassLoader = NO。
    {
        // ★Java 8 默认不用自定义系统类加载器★：A2GameClassLoader 在 JLI/JNI 的
        //   Threads::create_vm 阶段会参与 System/ClassLoader 的早期初始化，真机
        //   lastlog-59 的 JavaMain 栈停在 InstanceKlass::call_class_initializer_impl。
        //   A2Entry 对 Java 8 有「反射 URLClassLoader.addURL」兜底；1.12.2 原版
        //   不需要自定义加载器。Java 9+ 仍默认开（模块系统下反射 addURL 不可行）。
        BOOL java8 = (javaMajorVersion == 8);
        id sclVal = [NSUserDefaults.standardUserDefaults objectForKey:@"A2UseSystemClassLoader"];
        BOOL useScl = (sclVal == nil) ? !java8
                                      : [NSUserDefaults.standardUserDefaults boolForKey:@"A2UseSystemClassLoader"];
        if (useScl) {
            [options addObject:[NSString stringWithFormat:@"-Djava.system.class.loader=%@", A2LaunchGameClassLoaderName]];
        } else {
            [A2Log criterion:@"[A2-JRE] java-8 跳过 -Djava.system.class.loader（A2Entry 走反射 addURL 兜底）"];
        }
    }

    // ★Java 8 类初始化卡死诊断★：-verbose:class 是 Java 8 支持的语法；
    //   输出走 stdout，由 a2_jli_launch_raw 在第二次 JLI 前把 stdout dup 到 stderr。
    if (javaMajorVersion == 8) {
        [options addObject:@"-verbose:class"];
        // ★2026-12-05★ TraceClassInitialization 是 develop-only 旗标，product VM 会直接
        //   报 "develop and is available only in debug version of VM" 并拒绝建 VM；
        //   PrintCompilation 也没必要常驻。保留 -verbose:class 即可。
    }

    // ---- ★模块开放（Java 17+ 必需）★ ----
    //   真机证据（2026-10-18 lastlog-44）：
    //     [MetallumAgent] defineMetallumClasses failed: InaccessibleObjectException:
    //     Unable to make protected final ClassLoader.defineClass(...) accessible
    //   ⇒ metallum 一个类都没定义上 ⇒ 没有 Metal 后端 ⇒ 有声音没画面。
    //   出处：老线 JavaLauncher.m [FIX262] 同款注释（agent 用反射 defineClass）。
    //   ★这些参数对 Java 8 无效（Java 8 无模块系统），故只在 Java 9+ 下发。
    if (javaMajorVersion >= 9) {
        for (NSString *opt in @[
                 @"--add-opens=java.base/java.lang=ALL-UNNAMED",
                 @"--add-opens=java.base/java.lang.invoke=ALL-UNNAMED",
                 @"--add-opens=java.base/java.util=ALL-UNNAMED",
                 @"--add-opens=java.base/java.net=ALL-UNNAMED",
                 @"--add-opens=java.base/java.nio=ALL-UNNAMED",
                 @"--add-opens=java.base/java.io=ALL-UNNAMED",
                 @"--add-opens=java.base/sun.nio.ch=ALL-UNNAMED",
             ]) {
            [options addObject:opt];
        }
    }

    // ---- ★LWJGL 平台库选择（照老 Air 的已验证参数）★ ----
    //   真机证据：不加这些，MC 的 GL.create() 会去拿 macOS 的 com.apple.opengl
    //   ⇒ UnsatisfiedLinkError: Failed to retrieve bundle with identifier: com.apple.opengl。
    //   老 Air 的做法是把 GL 实现指到自带的库（它用 mobileglues；我们包内是 libgl4es_114.dylib，
    //   实测导出 glGetString/glGetError/eglGetDisplay）。
    [options addObject:@"-Dorg.lwjgl.opengl.libname=gl4es_114"];
    [options addObject:@"-Dorg.lwjgl.system.allocator=system"];
    [options addObject:@"-Dorg.lwjgl.glfw.checkThread0=false"];
    // Vulkan 后端：iOS 上没有系统 Vulkan，MC 26 走 MoltenVK（包内 Frameworks/libMoltenVK.dylib）。
    //   真机证据：不加这条会报 UnsatisfiedLinkError: Failed to locate library: libvulkan.1.dylib。
    [options addObject:@"-Dorg.lwjgl.vulkan.libname=MoltenVK"];

    // ---- ★运行时事实 ⇒ VM 级 -D★（Bridge 的 A2LaunchRunner 会把本数组原样注入 argv）----
    // 为什么是 `-D` 而不是 plan.properties：
    //   复用线覆盖层 `GLFW.java:538/557` 读这两个属性的地方是**静态块** —— 装载 GLFW 类
    //   的那一刻就跑；`-D` 在 VM 初始化时生效，早于任何类加载，是唯一可靠的落点。
    // ★不写猜的值★：拿不到真值就一条都不下发 —— 让 Java 侧如实抛错（GLFW.<clinit> 的 NPE），
    //   而不是填个默认值把问题盖住（同本文件 properties 的「只放能给出真值的条目」原则）。
    A2LaunchRuntimeFacts *facts = self.runtimeFacts;
    NSString *windowSizeValue = facts.glfwWindowSizeValue;   // "WxH"（像素）；格式的唯一实现处
    if (windowSizeValue.length > 0) {
        [options addObject:[NSString stringWithFormat:@"-D%@=%@",
                            A2LaunchSysPropGLFWWindowSize, windowSizeValue]];
    }
    if (facts.hasMaximumFramesPerSecond) {
        [options addObject:[NSString stringWithFormat:@"-D%@=%ld",
                            A2LaunchSysPropMaximumFramesPerSecond,
                            (long)facts.maximumFramesPerSecond]];
    }
    // ★MC 版本号必须下发给 agent★（2026-11-08 真机证据）
    //   A2IosCompatAgent.java:95 读 -Da2.mc.version 决定 13..16 是否把 RenderSystem.fog 置空；
    //   全仓此前没有任何地方设置它 ⇒ minor=0 ⇒ 规则恒不生效 ⇒ 1.16.5 调 GL11.glFogfv
    //   时 LWJGL 抛 NPE（Checks.check → glFogfv）崩在 "Rendering screen"。
    if (self.versionID.length > 0) {
        [options addObject:[NSString stringWithFormat:@"-Da2.mc.version=%@", self.versionID]];
    }
    return options;
}

- (NSArray<NSString *> *)programArgumentsWithPlanPath:(NSString *)planPath {
    if (planPath.length == 0) return @[];
    return @[ A2LaunchPlanFlag, planPath ];
}

- (instancetype)planByAppendingProgramArguments:(NSArray<NSString *> *)arguments {
    if (arguments.count == 0) return self;
    A2LaunchPlan *copy = [[A2LaunchPlan alloc] init];
    copy.versionID = self.versionID;
    copy.mainClass = self.mainClass;
    copy.arguments = [self.arguments arrayByAddingObjectsFromArray:arguments];
    copy.properties = self.properties;
    copy.classpath = self.classpath;
    copy.nativeLibrary = self.nativeLibrary;
    copy.runtimeFacts = self.runtimeFacts;
    return copy;
}

@end
