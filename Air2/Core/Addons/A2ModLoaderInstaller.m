//
//  A2ModLoaderInstaller.m
//  Air2
//
//  把模组加载器真正装进版本目录。
//
//  各家的机制（对照 ZL2 的 download/game/）：
//
//  **Fabric 系**（Fabric / Quilt / LegacyFabric / Babric）
//    meta 服务直接给成品 profile json：
//      取 profile（官方 + BMCLAPI 镜像，逐个降级）
//      → 与原版 json 严格合并
//      → 按 maven 坐标并发下载依赖（带 sha1 校验、整批重试、逐库状态）
//    这一条链是「装完就能启动」的关键，每一步都有可 grep 的 [A2-LOADER] 日志。
//
//  **Forge / NeoForge / Cleanroom**（★方式 A：跑官方 installer★）
//    官方只给 installer jar，而**必须**由它自己算东西：
//      · `libraries/…/forge-<ver>-client.jar` —— maven 上没有（实测 404），
//        是 installer 的 processors 现打出来的；
//      · 版本 json 里的 libraries / arguments 也以它产出的为准。
//    所以流程是：
//      下载 installer jar
//      → 用**包内自带 JRE**执行 `java -jar <installer> --installClient <gameHome>`
//        （完整 stdout/stderr 落盘 + 逐行进日志，带 10 分钟超时与取消）
//      → 校验 installer 生成的 versions/<id>/<id>.json
//      → 与原生 json 严格合并 → 依赖下载 → 收尾校验
//    ★判据行前缀是 [A2-FORGE]★：真机 `grep A2-FORGE` 就能看到「探测了哪些 JRE /
//    完整命令行 / 返回码 / 输出尾部」，不用猜。
//
//  **OptiFine / LiteLoader / Rift / Babric**
//    官方没有稳定接口，ZL2 也标记 autoDownloadable = false。
//    我们同样明确拒绝，不假装支持。
//
//  ── 关于「版本 json 写完之后还要不要 inheritsFrom」──
//  以前写出的 json 既继承了原版（inheritsFrom），又把原版的 arguments
//  整段抄了进来。启动侧 A2LaunchPlan 会沿 inheritsFrom 再合一次 ⇒ 同一个
//  --username / --uuid / --gameDir 在命令行上出现两遍（jopt-simple 对重复
//  选项会抛 OptionException），这是「装完起不来」的隐患。
//  现在改为写【自洽的合并结果】并去掉 inheritsFrom：
//    · 主类 / arguments（game + jvm）/ libraries / assetIndex / downloads /
//      javaVersion / logging 全部来自合并结果，启动侧再合就是空操作；
//    · id 仍是自己的版本名，另写 clientVersion 让版本列表能显示它基于
//      哪个 MC 版本（A2VersionInfo 既有的读取位置）。
//

#import "A2ModLoaderInstaller.h"
#import "A2DownloadEngine.h"
#import "A2VersionIsolation.h"
#import "A2JavaRuntimeCatalog.h"
#import "A2JITHelperBridge.h"
#import "A2Logger.h"
#import "A2Log.h"
#import "A2MirrorResolver.h"

static NSString *const kUserAgent = @"Air-Devs/Air2/0.1.0 (github.com/Air-Devs/Air2)";
static NSString *const kForgeMaven    = @"https://maven.minecraftforge.net";
static NSString *const kNeoForgeMaven = @"https://maven.neoforged.net/releases";
static NSString *const kCleanroomMaven = @"https://repo.cleanroommc.com/releases";
/// Mojang 依赖库根。library 条目没有 url 字段时，规范规定的落点就是这里。
static NSString *const kMojangLibraries = @"https://libraries.minecraft.net";
/// BMCLAPI 的 maven 反向代理：libraries.minecraft.net / maven.fabricmc.net /
/// repo1.maven.org 的同一路径都能按原样取到（实测 fabric-loader / lwjgl / asm
/// 与官方源逐字节一致），是国内「依赖下不下来」的主要解法。
static NSString *const kBMCLAPIMaven = @"https://bmclapi2.bangbang93.com/maven";

/// 依赖整批跑几轮。首轮之外再补一轮 —— 首轮失败多半是镜像切换 / 瞬时抖动。
static const NSInteger kLibraryRounds = 2;
/// 单个依赖「静默」多久算卡死（秒）。引擎自身有 60s 请求超时，
/// 这条看门狗防的是「回调根本没回来」那种彻底卡住：主动放弃 → 记失败 → 进下一轮。
static const NSTimeInterval kLibraryIdleTimeout = 90.0;
/// 「跳过」明细最多打几行，避免一次刷出几十行同样的 natives 说明
static const NSUInteger kSkippedLogLimit = 12;

/// ★官方 installer 的等待上限★（10 分钟）。Forge 26.x 在真机上要下依赖 +
/// 现打 client.jar，实测是分钟级；超过这个量级基本就是卡死（网络或 JVM），
/// 与其一直等，不如杀掉并把已有输出交出来。
static const NSTimeInterval kForgeInstallerTimeout = 600.0;
/// installer 输出整段搬进日志的上限（超出部分只留在落盘文件里，路径已进日志）
static const NSUInteger kForgeInstallerOutputLogLimit = 800;
/// 失败时点名「末 N 行」
static const NSUInteger kForgeInstallerTailLines = 20;
/// ★helper 回传的输出行数上限★（appex 侧截好再回，主 App 逐行进 [A2-FORGE] 日志）。
/// 20 行是「失败取证」，200 行是「能看出 installer 走到哪一步」——两者都要。
static const NSUInteger kForgeInstallerHelperTailLines = 200;
/// installer 返回码的「不知道」哨兵值：进程自己死了（如 System.exit）时就是这个。
static const NSInteger kForgeInstallerRCUnknown = NSIntegerMin;
/// 安装器运行期间的心跳间隔（日志判据行：还在跑，还是已经没了）
static const int64_t kForgeInstallerHeartbeatSeconds = 30;

static void A2Main(dispatch_block_t b) {
    if ([NSThread isMainThread]) b();
    else dispatch_async(dispatch_get_main_queue(), b);
}

/// 拼 URL：两边斜杠去重，避免 `https://host//group/...` 这种多出来的斜杠。
static NSString *A2JoinURL(NSString *base, NSString *relative) {
    if (base.length == 0) return relative ?: @"";
    if (relative.length == 0) return base;
    NSMutableString *b = [base mutableCopy];
    while ([b hasSuffix:@"/"]) [b deleteCharactersInRange:NSMakeRange(b.length - 1, 1)];
    NSMutableString *r = [relative mutableCopy];
    while ([r hasPrefix:@"/"]) [r deleteCharactersInRange:NSMakeRange(0, 1)];
    return [NSString stringWithFormat:@"%@/%@", b, r];
}

/// ★安装链统一日志出口★
/// 全部加载器安装日志都带 [A2-LOADER] 前缀，真机上 `grep A2-LOADER` 就能按序
/// 还原「取 profile → 合并 → 依赖入队 → 逐个完成/失败 → 收尾」的全过程。
static void A2LoaderLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    [A2Log log:@"[A2-LOADER] %@", message];
}

/// ★Forge 系（跑官方 installer）专用出口★ —— 前缀 [A2-FORGE]。
/// 单独一个前缀是为了真机上一条命令就能看到「探测了哪些 JRE / 完整命令行 /
/// 返回码 / installer 输出」，不必在几百行 [A2-LOADER] 里翻。
static void A2ForgeLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    [A2Log log:@"[A2-FORGE] %@", message];
}

/// ★helper 进程生命周期专用出口★ —— 前缀 [A2-APPEX]。
/// 与 A2JITHelperBridge 里那几条 NSLog 同前缀，真机上一条 `grep A2-APPEX` 就能按序看到
/// 「installer 跑在哪个进程 → 杀掉 → 新进程 pid=…」；这里补的是**主 App 视角**的同一串事件
/// （bridge 的 NSLog 也可能被日志系统截流，两条都留才稳）。
static void A2AppexLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    [A2Log log:@"[A2-APPEX] %@", message];
}

#pragma mark - 依赖状态容器

typedef NS_ENUM(NSInteger, A2LoaderLibraryState) {
    A2LoaderLibraryStatePending = 0,     ///< 待下载
    A2LoaderLibraryStateDownloading,     ///< 下载中
    A2LoaderLibraryStateDone,            ///< 完成
    A2LoaderLibraryStateFailed,          ///< 失败
};

/// 一个待下载依赖的完整描述 + 状态（本文件私有，不对外暴露符号）。
///
/// 谁用它：
///   · -libraryItemsFromJSONList:libRoot:filtered:  —— 产出（Pending）
///   · -startLibraryDownload:                      —— Pending → Downloading
///   · -libraryDidFinishLocked:success:error:      —— Downloading → Done/Failed
///   · -libraryWatchdogFiredLocked:idle:           —— Downloading → Failed（无进展）
@interface A2LoaderLibrary : NSObject
/// maven 坐标（日志 / 报错指名用）
@property (nonatomic, copy) NSString *name;
/// libraries/ 下的相对路径（落点与 maven 路径同源）
@property (nonatomic, copy) NSString *relativePath;
/// 候选地址（按优先级；国内镜像优先由调用方决定顺序）
@property (nonatomic, copy) NSArray<NSString *> *urls;
/// 期望 sha1（没有就跳过校验，交给引擎的 zip EOCD 兜底）
@property (nonatomic, copy, nullable) NSString *sha1;
/// 期望大小（0 = 未知）
@property (nonatomic, assign) int64_t size;
/// 目标绝对路径
@property (nonatomic, copy) NSString *destination;
@property (nonatomic, assign) A2LoaderLibraryState state;
/// 已尝试次数（含重试轮）
@property (nonatomic, assign) NSInteger attempts;
/// 最近一次失败原因
@property (nonatomic, copy, nullable) NSString *lastError;
/// 进行中的操作句柄（看门狗超时要 cancel 它）
@property (nonatomic, strong, nullable) A2DownloadOperation *operation;
/// 最近一次有字节进展的时刻（跨线程读，用 atomic）
@property (atomic, assign) NSTimeInterval lastActivity;
@end

@implementation A2LoaderLibrary
@end

@interface A2ModLoaderInstaller ()
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, copy, nullable) void (^progressBlock)(double, NSString *);
@property (nonatomic, copy, nullable) void (^completionBlock)(BOOL, NSError *);
@property (nonatomic, copy) NSString *gameHome;
@property (nonatomic, copy) NSString *versionName;
@property (nonatomic, copy) NSString *mcVersion;
@property (nonatomic, strong, nullable) A2ModLoaderVersion *loader;
/// 只完成一次（成功/失败都可能被多条路径碰到）
@property (nonatomic, assign) BOOL finished;

// ---- 官方 installer（Forge / NeoForge / Cleanroom）★跑在 helper appex 进程里★----
/// installer 那条请求是否还在飞（-cancel 用它判断「该不该走杀进程」）。
@property (nonatomic, assign) BOOL installerInFlight;
/// 请求发出的时刻（产物 json 的「新于此时」判定用，原来由子进程启动时刻承担）。
@property (nonatomic, copy, nullable) NSDate *installerStartedAt;
/// installer 那条请求是否已经收敛（成功/失败/取消都算一次，只处理一次）。
@property (nonatomic, assign) BOOL installerSettled;
/// 用户按了取消（-cancel 置位；真正收尾仍由请求回执驱动）。
@property (nonatomic, assign) BOOL installerCancelledByUser;
/// 主 App 侧看门狗判的超时（installer 跑在 appex 里，主 App 杀不了它 —— 只能杀 appex 进程）。
@property (nonatomic, assign) BOOL installerTimedOut;
/// installer 回的 JLI 返回码；kForgeInstallerRCUnknown = 没拿到（进程自己死了 / 请求被中断）。
@property (nonatomic, assign) NSInteger installerReportedRC;
/// 拿不到 rc 时给用户的原因（appex 没起来 / 被杀 / 预检失败…）。
@property (nonatomic, copy, nullable) NSString *installerFailureText;
/// 「installer 还在跑」的心跳计时器（只在等回执期间活着）
@property (nonatomic, strong, nullable) dispatch_source_t installerHeartbeat;
/// 超时看门狗：到点就杀 helper 进程（其 JVM 随之销毁），再走「重启」铁律。
@property (nonatomic, strong, nullable) dispatch_source_t installerWatchdog;

// ---- 依赖下载状态机（全部状态只在 stateQueue 上读写）----
@property (nonatomic, strong) dispatch_queue_t stateQueue;
@property (nonatomic, strong) NSMutableArray<A2LoaderLibrary *> *libraryQueue;
@property (nonatomic, strong) NSMutableArray<A2LoaderLibrary *> *libraryFailed;
@property (nonatomic, assign) NSInteger libraryInFlight;
@property (nonatomic, assign) NSInteger libraryTotal;
@property (nonatomic, assign) NSInteger libraryDone;
@property (nonatomic, assign) NSInteger librarySucceeded;
@property (nonatomic, assign) NSInteger libraryConcurrency;
@property (nonatomic, assign) NSInteger libraryRound;
@end

/// 本文件私有的实现方法（提前声明，便于在 block / 前后任意位置调用；
/// ★每个方法都有唯一调用方，见各实现处的注释★）
@interface A2ModLoaderInstaller ()
- (void)runOfficialInstallerInHelperAtPath:(NSString *)installerPath;
- (nullable NSString *)resolveInstallerJavaHome;
- (void)startInstallerHeartbeat;
- (void)stopInstallerHeartbeat;
- (void)startInstallerWatchdog;
- (void)stopInstallerWatchdog;
- (void)installerHelperDidReturnResponse:(nullable NSDictionary<NSString *, id> *)response
                                  error:(nullable NSError *)error;
- (void)scheduleSettledFallbackWithReason:(NSString *)reason;
- (void)recycleHelperThenContinue;
- (void)afterInstallerSettled;
- (void)logInstallerOutput:(NSArray<NSString *> *)lines tailOnly:(BOOL)tailOnly;
- (nullable NSString *)locateInstallerVersionJSONSince:(nullable NSDate *)since;
- (BOOL)isOfficialInstallerFamily;
@end

@implementation A2ModLoaderInstaller

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _session = [NSURLSession sessionWithConfiguration:
                NSURLSessionConfiguration.defaultSessionConfiguration];
    _stateQueue = dispatch_queue_create("dev.airdevs.air2.modloader", DISPATCH_QUEUE_SERIAL);
    _libraryQueue = [NSMutableArray array];
    _libraryFailed = [NSMutableArray array];
    return self;
}

/// 哪些加载器支持自动安装。
/// 与 A2ModLoaderAPI 的 A2ModLoaderSupportsAutoInstall 保持一致 —— 单一事实来源。
+ (BOOL)supportsAutoInstall:(A2ModLoaderType)type {
    return A2ModLoaderSupportsAutoInstall(type);
}

#pragma mark - 入口

- (void)installLoader:(A2ModLoaderVersion *)loader
            mcVersion:(NSString *)mcVersion
          versionName:(NSString *)versionName
             gameHome:(NSString *)gameHome
             progress:(void (^)(double, NSString *))progress
           completion:(void (^)(BOOL, NSError *))completion {

    self.loader = loader;
    self.mcVersion = mcVersion;
    self.versionName = versionName;
    self.gameHome = gameHome;
    self.progressBlock = progress;
    self.completionBlock = completion;
    self.finished = NO;

    A2LoaderLog(@"开始安装 %@ %@（MC %@ → 版本名 %@）",
                [A2ModLoaderAPI displayNameForType:loader.type],
                loader.version, mcVersion, versionName);

    if (![A2ModLoaderInstaller supportsAutoInstall:loader.type]) {
        [self failWithMessage:[NSString stringWithFormat:
            @"%@ 不支持自动安装，请手动下载安装包后放入 versions 目录",
            [A2ModLoaderAPI displayNameForType:loader.type]]];
        return;
    }

    // 加载器是叠在原版之上的，必须先有原版（json 与 jar 都要在）
    A2GamePath *path = [A2GamePath pathWithGameHome:gameHome];
    NSString *baseJSON = [path versionJSONPath:mcVersion];
    NSString *baseJar = [path versionJarPath:mcVersion];
    BOOL baseJSONOK = [NSFileManager.defaultManager fileExistsAtPath:baseJSON];
    BOOL baseJarOK = [NSFileManager.defaultManager fileExistsAtPath:baseJar];
    A2LoaderLog(@"原版基底 %@ json=%d jar=%d", mcVersion, baseJSONOK, baseJarOK);
    if (!baseJSONOK) {
        [self failWithMessage:[NSString stringWithFormat:
            @"需要先安装原版 %@，再叠加加载器", mcVersion]];
        return;
    }
    if (!baseJarOK) {
        [self failWithMessage:[NSString stringWithFormat:
            @"原版 %@ 的客户端 jar 缺失，请先完整安装原版再叠加加载器", mcVersion]];
        return;
    }

    [self report:0.05 message:@"正在获取加载器配置…"];

    switch (loader.type) {
        case A2ModLoaderTypeFabric:
        case A2ModLoaderTypeQuilt:
        case A2ModLoaderTypeLegacyFabric:
        case A2ModLoaderTypeBabric:
            [self installFabricLike];
            break;

        case A2ModLoaderTypeForge:
        case A2ModLoaderTypeNeoForge:
        case A2ModLoaderTypeCleanroom:
            [self installForgeLike];
            break;

        case A2ModLoaderTypeOptiFine:
            // OptiFine 的自动安装要跑它自带的 Patcher（不是纯下载能完成的）：
            //     java -cp installer.jar optifine.Patcher {原版jar} {installer.jar} {输出jar}
            // 机制与 Forge 的官方 installer 完全同类 —— 都要「跑一个 Java 程序」，
            // 且都要用【同一个执行器】（A2Subprocess + 包内 JRE 的 bin/java）。
            // 现在只差接线：Patcher 的入参/产物与 Forge installer 不同，且还要处理
            // 8→17→11→21 的 JRE 回退链（参考 FoldCraftLauncher 的 OptiFineInstallTask.java）。
            // 在那之前如实拒绝，不假装支持。
            [self failWithMessage:
                @"OptiFine 需要运行其自带的 Patcher 程序才能安装，"
                @"当前安装链尚未接入 Patcher，请手动安装"];
            break;

        case A2ModLoaderTypeLiteLoader:
        case A2ModLoaderTypeRift:
            // 这两个官方确实没有稳定的自动化接口
            [self failWithMessage:[NSString stringWithFormat:
                @"%@ 不支持自动安装，请手动下载安装包后放入 versions 目录",
                [A2ModLoaderAPI displayNameForType:loader.type]]];
            break;

        default:
            [self failWithMessage:@"暂不支持此加载器"];
            break;
    }
}

#pragma mark - 取消

/// 取消安装（A2GameInstaller 的 -cancel 会转发到这里）。
/// ★这里只做「置位 + 结束 helper 进程」★：installer 跑在 appex 里，杀进程会让那条请求
/// 以「被中断」结束 ⇒ 收尾（含 kill+重启铁律）统一由 -installerHelperDidReturnResponse:error: 做，
/// 避免两条路径同时回调。
- (void)cancel {
    if (self.finished) return;

    if (self.installerInFlight && !self.installerSettled) {
        self.installerCancelledByUser = YES;
        A2ForgeLog(@"收到取消请求 → 结束 helper 进程（installer 的 JVM 随之销毁）");
        [A2JITHelperBridge killActiveHelperProcessesWithReason:@"用户取消加载器安装"];
        [self scheduleSettledFallbackWithReason:@"取消 kill"];
        return;   // 真正收尾等请求中断回执（5s 兜底见 scheduleSettledFallbackWithReason:）
    }

    [self stopInstallerHeartbeat];
    [self stopInstallerWatchdog];
    A2ForgeLog(@"收到取消请求（当前没有 installer 在跑）");
    [self failWithMessage:@"已取消加载器安装"];
}

#pragma mark - Fabric 系

/// 官方 meta 与它的国内镜像（BMCLAPI）。顺序由网络环境决定：
/// 国内镜像优先、海外官方优先 —— 与 A2LoaderVersionSource 的选择保持一致。
- (NSArray<NSString *> *)profileBaseCandidates {
    NSString *official = nil;
    NSString *mirror = nil;
    switch (self.loader.type) {
        case A2ModLoaderTypeFabric:
            official = @"https://meta.fabricmc.net/v2";
            mirror   = @"https://bmclapi2.bangbang93.com/fabric-meta/v2";
            break;
        case A2ModLoaderTypeQuilt:
            official = @"https://meta.quiltmc.org/v3";
            break;   // Quilt 没有 BMCLAPI 的镜像端点
        case A2ModLoaderTypeLegacyFabric:
            official = @"https://meta.legacyfabric.net/v2";
            // 注：BMCLAPI 的 legacy-fabric-meta 镜像端点实测全 404（2026-11 验证），
            //     不放进候选，免得每次安装先白打一次。
            break;
        case A2ModLoaderTypeBabric:
            official = @"https://meta.babric.gjgfz.cn/v2";
            break;
        default:
            break;
    }

    BOOL china = [A2MirrorResolver isChinaMainland];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    if (mirror.length && china) [out addObject:mirror];
    if (official.length) [out addObject:official];
    if (mirror.length && !china) [out addObject:mirror];
    return out;
}

- (void)installFabricLike {
    // profile json 路径：{base}/versions/loader/{mcVersion}/{loaderVersion}/profile/json
    // （Quilt 的 v3 与 Fabric 的 v2 是同一套端点；以前这里拼成 /versions/{ver}/json 是错的）
    NSArray<NSString *> *bases = [self profileBaseCandidates];
    NSMutableArray<NSString *> *urls = [NSMutableArray array];
    for (NSString *base in bases) {
        [urls addObject:[NSString stringWithFormat:
            @"%@/versions/loader/%@/%@/profile/json",
            base, self.mcVersion, self.loader.version]];
    }

    if (urls.count == 0) {
        [self failWithMessage:@"没有可用的加载器配置源"];
        return;
    }

    A2LoaderLog(@"%@ 取 profile：%lu 个候选源",
                [A2ModLoaderAPI identifierForType:self.loader.type],
                (unsigned long)urls.count);
    for (NSString *u in urls) A2LoaderLog(@"  profile 候选 %@", u);

    __weak typeof(self) weakSelf = self;
    [self fetchJSONFromCandidates:urls completion:^(NSDictionary *profile, NSString *usedURL, NSError *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (error || ![profile isKindOfClass:NSDictionary.class]) {
            A2LoaderLog(@"profile 全部候选失败：%@", error.localizedDescription ?: @"格式异常");
            [self failWithMessage:[NSString stringWithFormat:
                @"获取加载器配置失败（%@）：%@",
                [A2ModLoaderAPI displayNameForType:self.loader.type],
                error.localizedDescription ?: @"返回内容不是 JSON 对象"]];
            return;
        }

        NSArray *libs = [profile[@"libraries"] isKindOfClass:NSArray.class] ? profile[@"libraries"] : @[];
        A2LoaderLog(@"profile 成功 source=%@ id=%@ mainClass=%@ inheritsFrom=%@ libraries=%lu",
                    usedURL,
                    profile[@"id"] ?: @"(无)",
                    profile[@"mainClass"] ?: @"(无)",
                    profile[@"inheritsFrom"] ?: @"(无)",
                    (unsigned long)libs.count);

        [self report:0.2 message:@"正在合并版本信息…"];
        [self mergeProfile:profile fromSource:usedURL ?: @"profile"];
    }];
}

#pragma mark - Forge 系（方式 A：在 helper appex 里跑官方 installer）

/// 官方 installer 的运行流程（★每一步都是判据行★）：
///   ① 下载 installer jar（maven 上有 installer / universal，只有 `-client.jar` 是 404）
///   ② 挑一个**带 libjli** 的包内 JRE（不是找 `bin/java` —— 四份 JRE 都没有它）
///   ③ ★把「跑 installer」这件事交给 Air2JITHelper.appex★（独立进程内 JLI 建 VM）：
///      载荷 = jar / javaHome / gameHome / 主类 / `--installClient <gameHome>`；
///      installer 自己跑 processors，生成 `versions/<id>/<id>.json` 与
///      `libraries/…/forge-<full>-client.jar`
///   ④ 等回执（10 分钟上限、可取消）；★无论成功/失败/取消，收尾都要 kill 掉 appex
///      再拉一个新的供 JIT 用★（appex 同时是 JIT 宿主，installer 的 JVM 留在里面会污染它）
///   ⑤ 校验产物 json 存在 → 交给既有 mergeProfile → 依赖下载 → 收尾校验
///
/// ★为什么不在主 App 里建 VM★：进程内 JVM 只能建一次 ⇒ installer 跑完必须重启整个 App
/// 才能开游戏。appex 是独立进程，杀掉它等于连 JVM 一起销毁，主 App 不受影响。
- (void)installForgeLike {
    NSString *mavenBase = nil;
    NSString *groupPath = nil;

    switch (self.loader.type) {
        case A2ModLoaderTypeForge:
            mavenBase = kForgeMaven;
            groupPath = @"net/minecraftforge/forge";
            break;
        case A2ModLoaderTypeNeoForge:
            mavenBase = kNeoForgeMaven;
            groupPath = @"net/neoforged/neoforge";
            break;
        case A2ModLoaderTypeCleanroom:
            mavenBase = kCleanroomMaven;
            groupPath = @"com/cleanroommc/cleanroom";
            break;
        default:
            break;
    }

    // Forge 的 maven 版本号含 MC 前缀；NeoForge/Cleanroom 的版本号本身就带
    NSString *fullVersion = self.loader.version;
    if (self.loader.type == A2ModLoaderTypeForge) {
        fullVersion = [NSString stringWithFormat:@"%@-%@", self.mcVersion, self.loader.version];
    } else if (self.loader.type == A2ModLoaderTypeCleanroom) {
        fullVersion = [NSString stringWithFormat:@"%@-%@", self.mcVersion, self.loader.version];
    }

    NSString *artifact = groupPath.lastPathComponent;
    NSString *installerURL = [NSString stringWithFormat:@"%@/%@/%@/%@-%@-installer.jar",
                              mavenBase, groupPath, fullVersion, artifact, fullVersion];

    [self report:0.1 message:@"正在下载加载器安装包…"];
    A2ForgeLog(@"installer: %@", installerURL);

    A2GamePath *path = [A2GamePath pathWithGameHome:self.gameHome];
    NSString *tempDir = [path launcherDataPath:self.versionName];
    [NSFileManager.defaultManager createDirectoryAtPath:tempDir
                            withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *installerPath = [tempDir stringByAppendingPathComponent:@"installer.jar"];

    A2DownloadRequest *req = [A2DownloadRequest new];
    req.candidateURLs = @[[NSURL URLWithString:installerURL]];
    req.destinationPath = installerPath;
    req.allowZipFallbackCheck = YES;

    __weak typeof(self) weakSelf = self;
    [[A2DownloadEngine sharedClient] startRequest:req
        progress:nil speed:nil
        completion:^(BOOL success, NSError *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (!success) {
            A2ForgeLog(@"installer 下载失败：%@", error.localizedDescription ?: @"(未知)");
            [self failWithMessage:[NSString stringWithFormat:
                @"下载加载器安装包失败（%@ 可能没有该版本的 installer）",
                [A2ModLoaderAPI displayNameForType:self.loader.type]]];
            return;
        }
        A2ForgeLog(@"installer 已就位 %@", installerPath);
        [self report:0.35 message:@"正在启动官方安装器…"];
        [self runOfficialInstallerInHelperAtPath:installerPath];
    }];
}

/// ②③：挑 JRE → 把 installer 交给 helper appex 跑 → 等回执。
- (void)runOfficialInstallerInHelperAtPath:(NSString *)installerPath {
    NSString *javaHome = [self resolveInstallerJavaHome];
    if (javaHome.length == 0) {
        // ★不假装支持★：没有能建 VM 的 JRE 就装不出 client.jar，硬走「解压 installer
        //   抄 version.json」只会产出一个缺库、起不来的实例 —— 那种假成功比失败更坏。
        A2ForgeLog(@"★没有可用的包内 JRE：候选里没有一份带 libjli★");
        [self failWithMessage:[NSString stringWithFormat:
            @"包内 Java 运行时不可用（找不到 libjli），无法运行 %@ 的官方安装器；"
            @"它的 client.jar 只能由安装器现算。探测明细见日志里的 [A2-FORGE] 行。",
            [A2ModLoaderAPI displayNameForType:self.loader.type]]];
        return;
    }

    NSArray<NSString *> *programArgs = @[ @"--installClient", self.gameHome ];
    A2ForgeLog(@"把安装器交给 helper appex 进程（主类 %@）：", @"net.minecraftforge.installer.ServerInstall");
    A2ForgeLog(@"  javaHome=%@", javaHome);
    A2ForgeLog(@"  classpath=%@", installerPath);
    A2ForgeLog(@"  args=%@", [programArgs componentsJoinedByString:@" "]);

    NSError *requestError = nil;
    NSData *requestData = [A2JITHelperBridge requestDataForInstallerJarPath:installerPath
                                                                  javaHome:javaHome
                                                                  gameHome:self.gameHome
                                                                 mainClass:@"net.minecraftforge.installer.ServerInstall"
                                                               programArgs:programArgs
                                                                 tailLines:kForgeInstallerHelperTailLines
                                                                     error:&requestError];
    if (requestData.length == 0) {
        A2ForgeLog(@"★installer 请求编不出来★ %@", requestError.localizedDescription ?: @"(未知)");
        [self failWithMessage:[NSString stringWithFormat:@"无法构造安装器请求：%@",
                               requestError.localizedDescription ?: @"未知"]];
        return;
    }

    // 收尾状态复位（这套状态由 -installerHelperDidReturnResponse:error: 一次性消费）
    self.installerInFlight = YES;
    self.installerSettled = NO;
    self.installerCancelledByUser = NO;
    self.installerTimedOut = NO;
    self.installerReportedRC = kForgeInstallerRCUnknown;
    self.installerFailureText = nil;
    self.installerStartedAt = [NSDate date];

    [self report:0.45 message:@"正在运行官方安装器（可能需要几分钟）…"];
    [self startInstallerHeartbeat];
    [self startInstallerWatchdog];

    __weak typeof(self) weakSelf = self;
    BOOL accepted = [A2JITHelperBridge startWithRequestData:requestData
        completion:^(NSDictionary<NSString *, id> *_Nullable response, NSError *_Nullable error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        [self installerHelperDidReturnResponse:response error:error];
    }];
    A2ForgeLog(@"installer 请求已交给 helper（accepted=%d；上限 %.0fs，可取消）",
               accepted, kForgeInstallerTimeout);
    if (!accepted) {
        A2ForgeLog(@"★helper 没受理这条请求★（原因见上面的 [A2JITHelper] 行）");
    }
}

/// ★installer 用哪个 javaHome：判据是「里面有没有 libjli」★
/// （与启动链要 libjvm 不同 —— 这里要的是能 `dlopen` 出 `JLI_Launch` 的那份 jli；
///  包内四份 JRE 都**没有 bin/java**，所以绝不能再按可执行文件判。）
/// 探测顺序按本任务定的：java-21 → java-25 → java-17，再补候选表里剩下的档。
/// 每个候选都打一行 [A2-FORGE] 探测行，缺哪个、缺什么一目了然。
- (nullable NSString *)resolveInstallerJavaHome {
    NSString *bundle = NSBundle.mainBundle.bundlePath;
    NSString *runtimesDir = [bundle stringByAppendingPathComponent:
                             [A2JavaRuntimeCatalog javaRuntimesDirectoryName]];

    NSMutableArray<NSString *> *order = [NSMutableArray arrayWithArray:
        @[ @"java-21-openjdk", @"java-25-openjdk", @"java-17-openjdk" ]];
    for (NSString *name in [A2JavaRuntimeCatalog allDirectoryNames]) {
        if (![order containsObject:name]) [order addObject:name];
    }

    A2ForgeLog(@"JRE 探测（installer 要 libjli）：%lu 个候选，根目录 %@",
               (unsigned long)order.count, runtimesDir);
    NSString *chosen = nil;
    for (NSString *dirName in order) {
        NSString *javaHome = [runtimesDir stringByAppendingPathComponent:dirName];
        BOOL homeExists = [NSFileManager.defaultManager fileExistsAtPath:javaHome];
        // 两条布局（Java 8 / 9+）各判一次；★与 Natives/Context/a2_jli_entry.m 同一口径★
        NSArray<NSString *> *jliCandidates = @[
            [javaHome stringByAppendingPathComponent:@"lib/jli/libjli.dylib"],
            [javaHome stringByAppendingPathComponent:@"lib/libjli.dylib"],
        ];
        NSString *foundJLI = nil;
        for (NSString *p in jliCandidates) {
            if ([NSFileManager.defaultManager fileExistsAtPath:p]) { foundJLI = p; break; }
        }
        BOOL hasLibjvm = [A2JavaRuntimeCatalog isUsableJavaHome:javaHome];
        A2ForgeLog(@"  %@ home=%d libjli=%@ libjvm=%d  %@",
                   dirName, homeExists, foundJLI ? @"有" : @"无", hasLibjvm, javaHome);
        if (!chosen && foundJLI) chosen = javaHome;
    }

    if (chosen.length > 0) {
        A2ForgeLog(@"选中 javaHome=%@", chosen);
    } else {
        A2ForgeLog(@"★所有候选都没有 libjli★（包内 JRE 是只给启动链用的运行镜像："
                   @"lib/libjvm.dylib + lib/modules；installer 需要的 jli 必须随包）");
    }
    return chosen;
}

/// installer 运行期间的心跳：每 30 秒一行，用来区分「还在装」与「已经没了」。
- (void)startInstallerHeartbeat {
    [self stopInstallerHeartbeat];
    NSDate *startedAt = [NSDate date];
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(timer,
        dispatch_time(DISPATCH_TIME_NOW, kForgeInstallerHeartbeatSeconds * NSEC_PER_SEC),
        (uint64_t)kForgeInstallerHeartbeatSeconds * NSEC_PER_SEC,
        5ull * NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{
        A2ForgeLog(@"installer 仍在运行 已 %.0fs（上限 %.0fs）",
                   -[startedAt timeIntervalSinceNow], kForgeInstallerTimeout);
    });
    dispatch_resume(timer);
    self.installerHeartbeat = timer;
}

- (void)stopInstallerHeartbeat {
    if (self.installerHeartbeat) {
        dispatch_source_cancel(self.installerHeartbeat);
        self.installerHeartbeat = nil;
    }
}

/// 超时看门狗：installer 跑在 appex 进程里，主 App **没法**直接杀它 ——
/// 唯一的手段是结束那个进程（它自己的 JVM 一起没了），然后照铁律重启一个。
- (void)startInstallerWatchdog {
    [self stopInstallerWatchdog];
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                     dispatch_get_main_queue());
    dispatch_source_set_timer(timer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kForgeInstallerTimeout * NSEC_PER_SEC)),
        DISPATCH_TIME_FOREVER, 5ull * NSEC_PER_SEC);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self.installerSettled) return;
        self.installerTimedOut = YES;
        A2ForgeLog(@"★超时★ %.0f 秒 installer 还没结束 ⇒ 结束 helper 进程（连带它的 JVM）",
                   kForgeInstallerTimeout);
        [A2JITHelperBridge killActiveHelperProcessesWithReason:@"installer 超时"];
        [self scheduleSettledFallbackWithReason:@"超时 kill"];
    });
    dispatch_resume(timer);
    self.installerWatchdog = timer;
}

- (void)stopInstallerWatchdog {
    if (self.installerWatchdog) {
        dispatch_source_cancel(self.installerWatchdog);
        self.installerWatchdog = nil;
    }
}

/// 兜底：kill 之后若 5 秒内没等到「请求被中断」的回执，就直接按当前状态收尾。
/// 为什么需要：扩展请求还没 begin 完就被杀时，系统可能不给 interruption 回调
/// ⇒ 没有这条兜底，界面会永远停在「正在运行官方安装器」。
/// 调用点：`-cancel`（kill 之后）、`-startInstallerWatchdog` 的事件处理（kill 之后）。
- (void)scheduleSettledFallbackWithReason:(NSString *)reason {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self.installerSettled || !self.installerInFlight) return;
        A2ForgeLog(@"★%@之后 5s 仍没收到 helper 的「请求被中断」回执 ⇒ 直接收尾★", reason);
        self.installerSettled = YES;
        [self stopInstallerHeartbeat];
        [self stopInstallerWatchdog];
        [self recycleHelperThenContinue];
    });
}

/// ④⑤：收执 → 输出入日志 → ★kill 旧 helper 并重启一个干净的★ → 判结果 → 校产物 → 合并。
/// ★这是 installer 唯一的收敛点★：正常回执、被取消、超时被杀、appex 自己崩了，
/// 四条路都归到这里（后三条以「请求被中断」的 error 进来），所以铁律只写一处。
- (void)installerHelperDidReturnResponse:(NSDictionary<NSString *, id> *)response
                                   error:(NSError *)error {
    if (self.installerSettled) return;   // 只收一次（超时看门狗/取消与回执可能同时到）
    self.installerSettled = YES;
    [self stopInstallerHeartbeat];
    [self stopInstallerWatchdog];

    NSArray<NSString *> *tail = [response[@"outputTail"] isKindOfClass:NSArray.class]
        ? response[@"outputTail"] : @[];
    NSNumber *rcValue = [response[@"rc"] isKindOfClass:NSNumber.class] ? response[@"rc"] : nil;
    NSNumber *codeValue = [response[@"code"] isKindOfClass:NSNumber.class] ? response[@"code"] : nil;
    NSNumber *pidValue = [response[@"pid"] isKindOfClass:NSNumber.class] ? response[@"pid"] : nil;

    A2AppexLog(@"installer 回执 code=%@ pid=%@ rc=%@ 输出 %lu 行",
               codeValue ?: @"(无)", pidValue ?: @"(无)", rcValue ?: @"(未知)",
               (unsigned long)tail.count);
    if (response[A2JITHelperResponseMessageKey] != nil) {
        A2ForgeLog(@"helper 说：%@", response[A2JITHelperResponseMessageKey]);
    }
    if (response[@"logPath"] != nil) {
        A2ForgeLog(@"installer 输出全文（appex 容器内）：%@", response[@"logPath"]);
    }
    if (tail.count > 0) {
        A2ForgeLog(@"installer 输出末 %lu 行：", (unsigned long)tail.count);
        [self logInstallerOutput:tail tailOnly:YES];
    }

    if (rcValue != nil) {
        self.installerReportedRC = rcValue.integerValue;
    } else if (self.installerReportedRC == kForgeInstallerRCUnknown) {
        // 没拿到 rc：要么 appex 没起来 / 预检失败，要么 installer 自己把进程结束了
        // （System.exit 在真机上会直接终止 appex ⇒ 请求以「被中断」结束）。
        self.installerFailureText = response[A2JITHelperResponseMessageKey]
            ?: error.localizedDescription
            ?: @"helper 没有回执";
    }
    if (error != nil && self.installerFailureText.length == 0 && rcValue == nil) {
        self.installerFailureText = error.localizedDescription;
    }

    // ★铁律①②：先换进程，再谈结果★（三种结局都走这里，绝不跳过）
    [self recycleHelperThenContinue];
}

/// 铁律：① kill 掉跑 installer 的那个 appex（JVM 随之销毁）
///       ② 拉起一个新的干净进程，等它的回执（③ 拿到回执才允许继续往下走 / 启动游戏）。
- (void)recycleHelperThenContinue {
    NSString *reason = self.installerCancelledByUser ? @"installer 已取消"
                     : (self.installerTimedOut ? @"installer 超时"
                                               : @"installer 已结束");
    A2AppexLog(@"★铁律：installer 结束（%@）⇒ 立即结束 helper 进程并重启一个干净的★", reason);
    A2ForgeLog(@"安装器那条 appex 会话（会话 id 与 pid 见上一条 [A2-APPEX] 行）即将作废——"
               @"它带着 installer 的 JVM");

    __weak typeof(self) weakSelf = self;
    [A2JITHelperBridge recycleHelperWithReason:reason
                                    completion:^(NSNumber *_Nullable oldPID,
                                                 NSNumber *_Nullable newPID,
                                                 NSError *_Nullable recycleError) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;

        if (recycleError == nil && newPID != nil) {
            // ★验收判据行★：旧 pid 与「新进程 pid」必须不同（不同 ⇒ JIT 将来用的是干净进程）
            A2AppexLog(@"已重启：旧进程 pid=%@ → 新进程 pid=%@（JIT 之后用的就是它）",
                       oldPID.stringValue ?: @"(无)", newPID.stringValue);
            if (oldPID != nil && oldPID.intValue == newPID.intValue) {
                A2AppexLog(@"★新旧 pid 相同＝重启没生效★（旧进程没杀掉，installer 的 JVM 还在里面）");
            }
        } else {
            A2AppexLog(@"★重启失败★ %@；后续启动游戏时 JIT 可能不可用（安装结果不受影响）",
                       recycleError.localizedDescription ?: @"(新进程没回执)");
        }
        // ③ 回执到手（成功或失败都算「这一步结束了」）才继续
        [self afterInstallerSettled];
    }];
}

/// 回执 + 重启都结束之后的唯一分支点：取消 / 超时 / rc 非 0 / rc 未知 / 成功。
- (void)afterInstallerSettled {
    self.installerInFlight = NO;
    NSDate *since = self.installerStartedAt;

    if (self.installerCancelledByUser) {
        A2ForgeLog(@"★已取消★ 安装器随 helper 进程一起结束");
        [self failWithMessage:@"已取消加载器安装（官方安装器随 helper 进程结束）"];
        return;
    }
    if (self.installerTimedOut) {
        [self failWithMessage:[NSString stringWithFormat:
            @"加载器安装器运行超过 %.0f 秒未结束，已结束 helper 进程；"
            @"安装器输出末 %lu 行见 [A2-FORGE] 日志",
            kForgeInstallerTimeout, (unsigned long)kForgeInstallerHelperTailLines]];
        return;
    }

    // ★产物是唯一硬判据★：appex 被 System.exit 带走时拿不到 rc，但文件在就是装成了。
    NSString *installedJSONPath = [self locateInstallerVersionJSONSince:since];
    BOOL productOK = (installedJSONPath.length > 0);

    if (self.installerReportedRC != kForgeInstallerRCUnknown && self.installerReportedRC != 0) {
        if (!productOK) {
            A2ForgeLog(@"★installer 失败★ rc=%ld，且没有产物 json", (long)self.installerReportedRC);
            [self failWithMessage:[NSString stringWithFormat:
                @"加载器安装器执行失败（rc=%ld）；末 %lu 行见上方的 [A2-FORGE] 日志",
                (long)self.installerReportedRC, (unsigned long)kForgeInstallerTailLines]];
            return;
        }
        A2ForgeLog(@"★installer 报 rc=%ld，但产物 json 已经生成 ⇒ 按成功继续★（%@）",
                   (long)self.installerReportedRC, installedJSONPath);
    } else if (self.installerReportedRC == kForgeInstallerRCUnknown) {
        if (!productOK) {
            A2ForgeLog(@"★没拿到 installer 返回码，也没有产物 json★ 原因=%@",
                       self.installerFailureText ?: @"(未知)");
            [self failWithMessage:[NSString stringWithFormat:
                @"无法运行加载器安装器：%@", self.installerFailureText ?: @"helper 没有回执"]];
            return;
        }
        // installer 自己 `System.exit` 掉是正常的（它会主动结束 VM）⇒ 判据只能是产物
        A2ForgeLog(@"installer 没回返回码（进程自行结束），但产物 json 在 ⇒ 继续：%@", installedJSONPath);
    }

    if (!productOK) {
        A2ForgeLog(@"★installer 报成功，但没有产出可用的版本 json★（期望 versions/%@/%@.json）",
                   self.versionName, self.versionName);
        [self failWithMessage:[NSString stringWithFormat:
            @"安装器返回成功，但 versions/%@/%@.json 没有生成 —— 实例不完整",
            self.versionName, self.versionName]];
        return;
    }

    NSData *data = [NSData dataWithContentsOfFile:installedJSONPath];
    NSDictionary *profile = data
        ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![profile isKindOfClass:NSDictionary.class]) {
        A2ForgeLog(@"★产物 json 解析失败★ %@", installedJSONPath);
        [self failWithMessage:[NSString stringWithFormat:
            @"安装器产出的版本信息无法解析：%@", installedJSONPath]];
        return;
    }

    A2ForgeLog(@"产物 json 校验通过 mainClass=%@ libraries=%lu",
               profile[@"mainClass"] ?: @"(无)",
               (unsigned long)([profile[@"libraries"] isKindOfClass:NSArray.class]
                               ? [profile[@"libraries"] count] : 0));

    [self report:0.7 message:@"正在合并版本信息…"];
    [self mergeProfile:profile fromSource:@"official-installer"];
}

/// 把 installer 输出逐行搬进日志（前缀 [A2-FORGE]）。
/// @param tailOnly YES ⇒ 只作为「失败取证」打印（不再重复头尾截断说明）
- (void)logInstallerOutput:(NSArray<NSString *> *)lines tailOnly:(BOOL)tailOnly {
    if (lines.count == 0) {
        A2ForgeLog(@"  (安装器没有任何输出)");
        return;
    }
    NSUInteger limit = tailOnly ? lines.count : MIN(lines.count, kForgeInstallerOutputLogLimit);
    for (NSUInteger i = 0; i < limit; i++) {
        A2ForgeLog(@"  | %@", lines[i]);
    }
    if (limit < lines.count) {
        A2ForgeLog(@"  | …另有 %lu 行，仅在落盘文件里", (unsigned long)(lines.count - limit));
    }
}

/// installer 装出来的版本 json 在哪。
/// 官方 installer 自己起的版本 id 与我们给的目标版本名不一定相同：
///   Forge（1.7.10 ~ 1.21.x）：`<mc>-forge-<loaderVersion>`
///   NeoForge（1.20.2+）      ：`neoforge-<loaderVersion>`
///   Cleanroom                ：`<mc>-cleanroom-<loaderVersion>`
/// 所以：先按候选名找，再扫 versions/ 找「安装开始之后新出现且含 forge/cleanroom 的目录」。
- (nullable NSString *)locateInstallerVersionJSONSince:(nullable NSDate *)since {
    A2GamePath *path = [A2GamePath pathWithGameHome:self.gameHome];
    NSString *loaderVersion = self.loader.version;

    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    if (self.versionName.length > 0) [candidates addObject:self.versionName];
    switch (self.loader.type) {
        case A2ModLoaderTypeForge:
            [candidates addObject:[NSString stringWithFormat:@"%@-forge-%@",
                                   self.mcVersion, loaderVersion]];
            break;
        case A2ModLoaderTypeNeoForge:
            [candidates addObject:[NSString stringWithFormat:@"neoforge-%@", loaderVersion]];
            [candidates addObject:[NSString stringWithFormat:@"%@-neoforge-%@",
                                   self.mcVersion, loaderVersion]];
            break;
        case A2ModLoaderTypeCleanroom:
            [candidates addObject:[NSString stringWithFormat:@"%@-cleanroom-%@",
                                   self.mcVersion, loaderVersion]];
            break;
        default:
            break;
    }

    for (NSString *name in candidates) {
        NSString *jsonPath = [path versionJSONPath:name];
        if ([NSFileManager.defaultManager fileExistsAtPath:jsonPath]) {
            A2ForgeLog(@"installer 产出版本 json（按候选名命中 id=%@）：%@", name, jsonPath);
            return jsonPath;
        }
    }

    NSString *versionsHome = [path versionsHome];
    NSArray<NSString *> *entries = [NSFileManager.defaultManager
                                    contentsOfDirectoryAtPath:versionsHome error:nil];
    NSString *bestPath = nil;
    NSDate *bestDate = nil;
    NSDate *floor = since ? [since dateByAddingTimeInterval:-5.0] : nil;
    for (NSString *entry in entries) {
        NSString *lower = entry.lowercaseString;
        if (!([lower containsString:@"forge"] || [lower containsString:@"cleanroom"])) continue;
        NSString *jsonPath = [path versionJSONPath:entry];
        if (![NSFileManager.defaultManager fileExistsAtPath:jsonPath]) continue;
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:jsonPath error:nil];
        NSDate *mtime = [attrs[NSFileModificationDate] isKindOfClass:NSDate.class]
            ? attrs[NSFileModificationDate] : nil;
        if (floor && mtime && [mtime compare:floor] == NSOrderedAscending) continue;
        if (!bestPath || (mtime && (!bestDate || [mtime compare:bestDate] == NSOrderedDescending))) {
            bestPath = jsonPath;
            bestDate = mtime;
        }
    }
    if (bestPath.length > 0) {
        A2ForgeLog(@"installer 产出版本 json（按新目录扫到）：%@", bestPath);
    }
    return bestPath;
}

#pragma mark - 合并与落盘

/// 加载器 profile 与原版 json 的严格合并。
///
/// 合并规则（每一处都对应一个曾经踩过的坑）：
///   · 标量：原版打底、加载器覆盖 —— 但下面单列的键不在这里抄
///   · mainClass：加载器的必须覆盖（Fabric 是 KnotClient，Forge 是 ModLauncher）
///   · libraries：加载器的在前（classpath 顺序上先命中），同身份 artifact 由加载器
///     覆盖原版，原版其余库追加在后
///   · arguments：game 与 jvm 两段都合（父在前、子在后，与启动侧的合并顺序一致）
///   · assetIndex / assets / javaVersion / logging / complianceLevel：
///     加载器自带就用加载器的，否则沿用原版
///   · downloads：原版的 client/client_mappings 必须保留（我们启动的是硬链过来的
///     原版 jar），加载器声明的其余条目合并进来
///   · id 用目标版本名，并去掉 inheritsFrom（见文件头注释）
- (void)mergeProfile:(NSDictionary *)profile fromSource:(NSString *)source {
    A2GamePath *path = [A2GamePath pathWithGameHome:self.gameHome];

    NSString *baseJSONPath = [path versionJSONPath:self.mcVersion];
    NSData *baseData = [NSData dataWithContentsOfFile:baseJSONPath];
    NSDictionary *baseJSON = baseData
        ? [NSJSONSerialization JSONObjectWithData:baseData options:0 error:nil] : nil;
    if (![baseJSON isKindOfClass:NSDictionary.class]) {
        [self failWithMessage:@"原版版本信息读取失败"];
        return;
    }

    static NSArray<NSString *> *handledKeys = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        handledKeys = @[@"libraries", @"arguments", @"minecraftArguments",
                        @"id", @"inheritsFrom",
                        @"assetIndex", @"assets", @"downloads",
                        @"javaVersion", @"logging", @"complianceLevel"];
    });

    NSMutableDictionary *merged = [baseJSON mutableCopy];

    // ---- 1. 标量：加载器覆盖原版（上面单列的键除外）----
    for (NSString *key in profile) {
        if ([handledKeys containsObject:key]) continue;
        id value = profile[key];
        if (value && value != NSNull.null) merged[key] = value;
    }

    // ---- 2. downloads：原版 client 保留，加载器其余条目合并 ----
    NSMutableDictionary *downloads = [baseJSON[@"downloads"] isKindOfClass:NSDictionary.class]
        ? [baseJSON[@"downloads"] mutableCopy] : [NSMutableDictionary dictionary];
    NSDictionary *loaderDownloads = [profile[@"downloads"] isKindOfClass:NSDictionary.class]
        ? profile[@"downloads"] : nil;
    for (NSString *key in loaderDownloads) {
        // 客户端 jar 一定用原版那一份（我们是硬链过来的）
        if ([key isEqualToString:@"client"] || [key isEqualToString:@"client_mappings"]) continue;
        if (!downloads[key]) downloads[key] = loaderDownloads[key];
    }
    if (downloads.count > 0) merged[@"downloads"] = downloads;
    else [merged removeObjectForKey:@"downloads"];

    // ---- 3. 资源索引 / Java 版本 / 日志配置：加载器自带优先 ----
    for (NSString *key in @[@"assetIndex", @"assets", @"javaVersion",
                            @"logging", @"complianceLevel"]) {
        id value = profile[key];
        if (value && value != NSNull.null) merged[key] = value;
    }

    // ---- 4. libraries：加载器优先，同身份 artifact 去重 ----
    NSMutableArray *libs = [NSMutableArray array];
    NSMutableSet<NSString *> *loaderKeys = [NSMutableSet set];
    NSArray *loaderLibs = [profile[@"libraries"] isKindOfClass:NSArray.class]
        ? profile[@"libraries"] : @[];
    for (id lib in loaderLibs) {
        if (![lib isKindOfClass:NSDictionary.class]) continue;
        NSString *key = [self libraryKeyForEntry:lib];
        if (key.length) [loaderKeys addObject:key];
        [libs addObject:lib];
    }

    NSUInteger baseLibCount = 0, overridden = 0;
    NSArray *baseLibs = [baseJSON[@"libraries"] isKindOfClass:NSArray.class]
        ? baseJSON[@"libraries"] : @[];
    for (id lib in baseLibs) {
        if (![lib isKindOfClass:NSDictionary.class]) continue;
        baseLibCount++;
        NSString *key = [self libraryKeyForEntry:lib];
        if (key.length && [loaderKeys containsObject:key]) {
            overridden++;   // 加载器带了同一 artifact（多半是更新的版本）⇒ 用加载器的
            continue;
        }
        [libs addObject:lib];
    }
    merged[@"libraries"] = libs;

    // ---- 5. arguments：game / jvm 两段都合（原版在前，加载器在后）----
    NSMutableArray *gameArgs = [NSMutableArray array];
    NSMutableArray *jvmArgs = [NSMutableArray array];
    NSDictionary *baseArgs = [baseJSON[@"arguments"] isKindOfClass:NSDictionary.class]
        ? baseJSON[@"arguments"] : nil;
    id loaderArgsRaw = profile[@"arguments"];
    NSDictionary *loaderArgs = [loaderArgsRaw isKindOfClass:NSDictionary.class]
        ? loaderArgsRaw : nil;

    if ([baseArgs[@"game"] isKindOfClass:NSArray.class])
        [gameArgs addObjectsFromArray:baseArgs[@"game"]];
    if ([loaderArgs[@"game"] isKindOfClass:NSArray.class])
        [gameArgs addObjectsFromArray:loaderArgs[@"game"]];
    if ([baseArgs[@"jvm"] isKindOfClass:NSArray.class])
        [jvmArgs addObjectsFromArray:baseArgs[@"jvm"]];
    if ([loaderArgs[@"jvm"] isKindOfClass:NSArray.class])
        [jvmArgs addObjectsFromArray:loaderArgs[@"jvm"]];
    // 极老格式：arguments 直接是数组，等价于 game 段
    if ([loaderArgsRaw isKindOfClass:NSArray.class])
        [gameArgs addObjectsFromArray:loaderArgsRaw];

    if (gameArgs.count > 0 || jvmArgs.count > 0) {
        NSMutableDictionary *arguments = [NSMutableDictionary dictionary];
        if (jvmArgs.count > 0) arguments[@"jvm"] = jvmArgs;
        if (gameArgs.count > 0) arguments[@"game"] = gameArgs;
        merged[@"arguments"] = arguments;
    } else {
        // 空的 arguments 会盖掉 minecraftArguments 的 legacy 分支（启动侧先看 arguments）
        [merged removeObjectForKey:@"arguments"];
    }

    // legacy 单串参数：加载器给了就用加载器的（子覆盖父）
    if ([profile[@"minecraftArguments"] isKindOfClass:NSString.class]) {
        merged[@"minecraftArguments"] = profile[@"minecraftArguments"];
    }

    // ---- 6. 身份：自己的版本名 + 基于哪个 MC 版本 ----
    merged[@"id"] = self.versionName;
    [merged removeObjectForKey:@"inheritsFrom"];   // 见文件头：避免启动侧二次合并出重复参数
    // ★必须显式指定原版 jar★ 去掉 inheritsFrom 后，Fabric 的 GameProvider/启动侧
    //   没有别的线索找到 versions/<mcVersion>/<mcVersion>.jar，会报
    //   "Minecraft game provider couldn't locate the game!"。
    //   对照老 Air（DownloadViewController.m:4251）：它同时写 inheritsFrom 和 jar。
    if (merged[@"jar"] == nil || ![merged[@"jar"] isKindOfClass:NSString.class]) {
        merged[@"jar"] = self.mcVersion;
    }
    if (![merged[@"clientVersion"] isKindOfClass:NSString.class]) {
        merged[@"clientVersion"] = self.mcVersion;
    }

    NSString *mainClass = [merged[@"mainClass"] isKindOfClass:NSString.class]
        ? merged[@"mainClass"] : @"";
    if (mainClass.length == 0) {
        A2LoaderLog(@"合并结果缺 mainClass：source=%@", source);
        [self failWithMessage:@"加载器配置缺少 mainClass，无法生成可启动的版本"];
        return;
    }

    // ---- 7. 落盘 ----
    NSString *versionDir = [path versionPath:self.versionName];
    [NSFileManager.defaultManager createDirectoryAtPath:versionDir
                            withIntermediateDirectories:YES attributes:nil error:nil];

    NSString *outPath = [path versionJSONPath:self.versionName];
    NSData *outData = [NSJSONSerialization dataWithJSONObject:merged
                                                      options:NSJSONWritingPrettyPrinted
                                                        error:nil];
    if (![outData writeToFile:outPath atomically:YES]) {
        [self failWithMessage:@"写入版本信息失败"];
        return;
    }

    A2LoaderLog(@"合并完成 source=%@ mainClass=%@ libraries=%lu"
                @"（加载器 %lu + 原版 %lu，被加载器覆盖 %lu）"
                @" gameArgs=%lu jvmArgs=%lu assetIndex=%@ json=%@",
                source, mainClass, (unsigned long)libs.count,
                (unsigned long)loaderLibs.count, (unsigned long)baseLibCount,
                (unsigned long)overridden,
                (unsigned long)gameArgs.count, (unsigned long)jvmArgs.count,
                merged[@"assetIndex"] ?: @"(无)", outPath);

    // ---- 8. 复用原版 jar（加载器是叠加，不替换客户端）----
    //    优先硬链接省磁盘，失败则复制
    NSString *baseJar = [path versionJarPath:self.mcVersion];
    NSString *newJar = [path versionJarPath:self.versionName];
    if (![NSFileManager.defaultManager fileExistsAtPath:newJar]) {
        NSError *linkErr = nil;
        if (![[NSFileManager defaultManager] linkItemAtPath:baseJar toPath:newJar error:&linkErr]) {
            if (![[NSFileManager defaultManager] copyItemAtPath:baseJar toPath:newJar error:nil]) {
                [self failWithMessage:@"复用原版客户端 jar 失败（硬链接与复制都没成功）"];
                return;
            }
        }
        A2LoaderLog(@"客户端 jar 已就位 %@", newJar);
    }

    // ---- 9. 依赖 ----
    [self report:0.3 message:@"正在准备加载器依赖…"];
    [self downloadLibrariesInJSON:merged];
}

/// libraries 去重键：group:artifact[:classifier]。
/// 用「身份」而不是完整坐标去重，才能让加载器带来的新版本覆盖原版的旧版本
/// （同一个 artifact 的两个版本同时上 classpath，是 Fabric 崩启动的经典原因）。
- (nullable NSString *)libraryKeyForEntry:(NSDictionary *)lib {
    NSString *name = [lib[@"name"] isKindOfClass:NSString.class] ? lib[@"name"] : nil;
    if (name.length > 0) {
        NSArray<NSString *> *parts = [name componentsSeparatedByString:@":"];
        if (parts.count >= 2) {
            NSString *key = [NSString stringWithFormat:@"%@:%@", parts[0], parts[1]];
            if (parts.count >= 4 && parts[3].length > 0) {
                key = [key stringByAppendingFormat:@":%@", parts[3]];
            }
            return key;
        }
    }
    NSDictionary *downloads = [lib[@"downloads"] isKindOfClass:NSDictionary.class]
        ? lib[@"downloads"] : nil;
    NSDictionary *artifact = [downloads[@"artifact"] isKindOfClass:NSDictionary.class]
        ? downloads[@"artifact"] : nil;
    NSString *path = [artifact[@"path"] isKindOfClass:NSString.class] ? artifact[@"path"] : nil;
    return path.length > 0 ? path : nil;
}

#pragma mark - 依赖下载

- (void)downloadLibrariesInJSON:(NSDictionary *)json {
    A2GamePath *path = [A2GamePath pathWithGameHome:self.gameHome];
    NSArray *libraries = [json[@"libraries"] isKindOfClass:NSArray.class] ? json[@"libraries"] : @[];
    NSMutableArray<NSString *> *filtered = [NSMutableArray array];

    NSArray<A2LoaderLibrary *> *items =
        [self libraryItemsFromJSONList:libraries
                               libRoot:[path librariesHome]
                              filtered:filtered];

    A2LoaderLog(@"依赖清单：json 里 %lu 条 → 待处理 %lu 个，跳过 %lu 条",
                (unsigned long)libraries.count,
                (unsigned long)items.count,
                (unsigned long)filtered.count);
    NSUInteger shown = 0;
    for (NSString *line in filtered) {
        if (shown >= kSkippedLogLimit) break;
        A2LoaderLog(@"  跳过 %@", line);
        shown++;
    }
    if (filtered.count > shown) {
        A2LoaderLog(@"  …另有 %lu 条同类跳过", (unsigned long)(filtered.count - shown));
    }

    [self downloadLibraries:items];
}

/// 把 libraries 条目解析成「地址 + 落点 + 校验值 + 状态」的队列项。
///
/// 地址推导（顺序即优先级）：
///   1. downloads.artifact.url 有就用它（原版 json 的主流形态）
///   2. 否则取条目的 url 字段（Fabric 系是 https://maven.fabricmc.net/）拼 maven 相对路径
///   3. 都没有 ⇒ 规范默认落到 libraries.minecraft.net
/// 镜像：同一条 maven 相对路径在 BMCLAPI 的 maven 代理上都有一份，
///   国内优先镜像、海外官方优先 —— 这是「依赖下不下来」的主要解法。
- (NSArray<A2LoaderLibrary *> *)libraryItemsFromJSONList:(NSArray *)libraries
                                                 libRoot:(NSString *)libRoot
                                                filtered:(NSMutableArray<NSString *> *)filtered {
    NSMutableArray<A2LoaderLibrary *> *items = [NSMutableArray array];
    NSMutableSet<NSString *> *seenPaths = [NSMutableSet set];

    for (id raw in libraries) {
        if (![raw isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *lib = raw;

        NSString *name = [lib[@"name"] isKindOfClass:NSString.class] ? lib[@"name"] : nil;
        if (name.length == 0) continue;

        if (![self isLibraryAllowed:lib]) {
            [filtered addObject:[NSString stringWithFormat:@"%@（rules 不适用 iOS）", name]];
            continue;
        }

        NSDictionary *downloads = [lib[@"downloads"] isKindOfClass:NSDictionary.class]
            ? lib[@"downloads"] : nil;
        NSDictionary *artifact = [downloads[@"artifact"] isKindOfClass:NSDictionary.class]
            ? downloads[@"artifact"] : nil;

        // 有 downloads 却没有 artifact ⇒ natives / classifier 专用条目，
        // 原版安装阶段已按平台处理过；这里硬拼 maven 地址只会拿到 404。
        if (!artifact && downloads) {
            [filtered addObject:[NSString stringWithFormat:@"%@（无 artifact，natives 条目）", name]];
            continue;
        }

        NSString *relPath = [artifact[@"path"] isKindOfClass:NSString.class]
            ? artifact[@"path"] : nil;
        if (relPath.length == 0) relPath = [self mavenPathFromName:name];
        if (relPath.length == 0) {
            [filtered addObject:[NSString stringWithFormat:@"%@（坐标解析不出 maven 路径）", name]];
            continue;
        }
        if ([seenPaths containsObject:relPath]) continue;   // 同一文件只下一次
        [seenPaths addObject:relPath];

        // 期望校验值：downloads.artifact 优先；Fabric 系把 sha1/size 平铺在条目上
        NSString *sha1 = [artifact[@"sha1"] isKindOfClass:NSString.class]
            ? artifact[@"sha1"] : nil;
        if (sha1.length == 0 && [lib[@"sha1"] isKindOfClass:NSString.class]) {
            sha1 = lib[@"sha1"];
        }
        int64_t size = 0;
        id sizeValue = [artifact[@"size"] isKindOfClass:NSNumber.class]
            ? artifact[@"size"] : lib[@"size"];
        if ([sizeValue isKindOfClass:NSNumber.class]) size = [sizeValue longLongValue];

        // ★Forge 系：安装器自产的 jar 不再走网络★
        //   `forge-<ver>-client.jar` / `client-extra` / mapped 产物是官方 installer
        //   当场打出来的，maven 上根本没有（`-client.jar` 实测 404）。已落盘就直接放行，
        //   否则刚装好的实例会被自己的依赖下载判成失败。
        //   判据用「大小对得上」：防半截文件被当成品（size 未知时只要求非空）。
        if ([self isOfficialInstallerFamily]) {
            NSString *existing = [libRoot stringByAppendingPathComponent:relPath];
            NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:existing
                                                                                 error:nil];
            unsigned long long actual = [attrs[NSFileSize] unsignedLongLongValue];
            BOOL sizeMatches = (size == 0 || (int64_t)actual == size);
            if (actual > 0 && sizeMatches) {
                [filtered addObject:[NSString stringWithFormat:@"%@（安装器产物已就位）", name]];
                continue;
            }
        }

        // 主地址
        NSString *primary = nil;
        if ([artifact[@"url"] isKindOfClass:NSString.class] && [artifact[@"url"] length] > 0) {
            primary = artifact[@"url"];
        } else {
            NSString *base = nil;
            id repo = lib[@"url"];
            if ([repo isKindOfClass:NSString.class]) base = repo;
            else if ([repo isKindOfClass:NSArray.class] &&
                     [((NSArray *)repo).firstObject isKindOfClass:NSString.class]) {
                base = ((NSArray *)repo).firstObject;
            }
            if (base.length == 0) base = kMojangLibraries;
            primary = A2JoinURL(base, relPath);
        }

        A2LoaderLibrary *item = [A2LoaderLibrary new];
        item.name = name;
        item.relativePath = relPath;
        item.urls = [self candidateURLsForPrimary:primary relativePath:relPath];
        item.sha1 = sha1;
        item.size = size;
        item.destination = [libRoot stringByAppendingPathComponent:relPath];
        item.state = A2LoaderLibraryStatePending;
        [items addObject:item];
    }
    return items;
}

/// 主地址 + 镜像候选（去重、按网络环境定序）。
- (NSArray<NSString *> *)candidateURLsForPrimary:(NSString *)primary
                                    relativePath:(NSString *)relativePath {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSString *mirror = relativePath.length > 0
        ? A2JoinURL(kBMCLAPIMaven, relativePath) : nil;

    BOOL china = [A2MirrorResolver isChinaMainland];
    NSArray<NSString *> *ordered = china
        ? @[mirror ?: @"", primary ?: @""]
        : @[primary ?: @"", mirror ?: @""];
    for (NSString *u in ordered) {
        if (u.length == 0) continue;
        if (![out containsObject:u]) [out addObject:u];
    }
    return out;
}

/// group:artifact:version[:classifier] → group/path/artifact/version/artifact-version[-classifier].jar
- (nullable NSString *)mavenPathFromName:(NSString *)name {
    NSArray<NSString *> *parts = [name componentsSeparatedByString:@":"];
    if (parts.count < 3) return nil;

    NSString *group = parts[0];
    NSString *artifact = parts[1];
    NSString *version = parts[2];
    NSString *classifier = (parts.count >= 4 && parts[3].length) ? parts[3] : nil;
    if (group.length == 0 || artifact.length == 0 || version.length == 0) return nil;

    NSString *groupPath = [group stringByReplacingOccurrencesOfString:@"." withString:@"/"];
    NSString *fileName = classifier
        ? [NSString stringWithFormat:@"%@-%@-%@.jar", artifact, version, classifier]
        : [NSString stringWithFormat:@"%@-%@.jar", artifact, version];

    return [NSString stringWithFormat:@"%@/%@/%@/%@",
            groupPath, artifact, version, fileName];
}

/// 这条链是不是「跑官方 installer」的那三家（Forge / NeoForge / Cleanroom）。
/// 唯一调用方：-libraryItemsFromJSONList:libRoot:filtered: —— 它们的 libraries 里混着
/// 安装器自产文件，不能一律当 maven 依赖去下载（会 404）。
- (BOOL)isOfficialInstallerFamily {
    return self.loader.type == A2ModLoaderTypeForge ||
           self.loader.type == A2ModLoaderTypeNeoForge ||
           self.loader.type == A2ModLoaderTypeCleanroom;
}

- (BOOL)isLibraryAllowed:(NSDictionary *)lib {
    NSArray *rules = lib[@"rules"];
    if (![rules isKindOfClass:NSArray.class] || rules.count == 0) return YES;

    // iOS 上按「非 Windows / 非 Linux」判定：osx 类规则（LWJGL 的 macos 原生等）
    // 与原版安装阶段的口径一致。
    BOOL allowed = NO;
    for (NSDictionary *rule in rules) {
        if (![rule isKindOfClass:NSDictionary.class]) continue;
        NSString *action = rule[@"action"];
        NSDictionary *os = rule[@"os"];
        BOOL matches = YES;

        if ([os isKindOfClass:NSDictionary.class]) {
            NSString *osName = os[@"name"];
            matches = !([osName isEqualToString:@"windows"] ||
                        [osName isEqualToString:@"linux"]);
        }
        if (matches) allowed = [action isEqualToString:@"allow"];
    }
    return allowed;
}

/// 启动依赖下载状态机。
- (void)downloadLibraries:(NSArray<A2LoaderLibrary *> *)items {
    NSInteger limit = [NSUserDefaults.standardUserDefaults integerForKey:@"A2DownloadConcurrency"];
    if (limit <= 0) limit = 32;
    limit = MAX(2, MIN(32, limit));

    self.libraryQueue = [items mutableCopy];
    self.libraryFailed = [NSMutableArray array];
    self.libraryTotal = (NSInteger)items.count;
    self.libraryDone = 0;
    self.librarySucceeded = 0;
    self.libraryInFlight = 0;
    self.libraryRound = 0;
    self.libraryConcurrency = limit;

    if (items.count == 0) {
        A2LoaderLog(@"没有需要下载的依赖，直接收尾");
        [self verifyInstanceAndFinish];
        return;
    }

    A2LoaderLog(@"依赖入队：共 %ld 个，并发=%ld，最多 %ld 轮",
                (long)items.count, (long)limit, (long)kLibraryRounds);
    [self report:0.35 message:[NSString stringWithFormat:@"正在下载加载器依赖（0/%ld）",
                               (long)items.count]];
    [self pumpLibraries];
}

- (void)pumpLibraries {
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.stateQueue, ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self.finished) return;
        [self pumpLibrariesLocked];
    });
}

/// 只在 stateQueue 上调用：补满并发窗口，空了就推进轮次 / 收尾。
- (void)pumpLibrariesLocked {
    while (self.libraryInFlight < self.libraryConcurrency && self.libraryQueue.count > 0) {
        A2LoaderLibrary *item = self.libraryQueue.firstObject;
        [self.libraryQueue removeObjectAtIndex:0];
        [self startLibraryDownload:item];
    }

    if (self.libraryInFlight == 0 && self.libraryQueue.count == 0) {
        [self libraryRoundDidFinishLocked];
    }
}

/// 只在 stateQueue 上调用：发起一个依赖的下载。
- (void)startLibraryDownload:(A2LoaderLibrary *)item {
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    for (NSString *string in item.urls) {
        NSURL *url = string.length > 0 ? [NSURL URLWithString:string] : nil;
        if (url) [urls addObject:url];
    }
    if (urls.count == 0) {
        // 地址都构造不出来：直接记失败，不占并发窗口
        item.state = A2LoaderLibraryStateFailed;
        item.lastError = @"没有可用的下载地址";
        [self.libraryFailed addObject:item];
        A2LoaderLog(@"依赖无可用地址 name=%@", item.name);
        return;
    }

    item.state = A2LoaderLibraryStateDownloading;
    item.attempts += 1;
    item.lastActivity = [NSDate.date timeIntervalSince1970];
    self.libraryInFlight += 1;

    A2DownloadRequest *req = [A2DownloadRequest new];
    req.candidateURLs = urls;
    req.destinationPath = item.destination;
    req.expectedSHA1 = item.sha1;       // 有就校验（原版库都有；Fabric 系多数也有）
    req.expectedSize = item.size;
    req.allowZipFallbackCheck = YES;    // 没有 sha1 时按 jar 结构兜底

    A2LoaderLog(@"开始下载 name=%@ 第%ld次 url=%@", item.name, (long)item.attempts,
                urls.firstObject.absoluteString);

    __weak typeof(self) weakSelf = self;
    item.operation = [[A2DownloadEngine sharedClient] startRequest:req
        progress:^(int64_t deltaBytes, int64_t totalExpectedBytes) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            item.lastActivity = [NSDate.date timeIntervalSince1970];
        }
        speed:nil
        completion:^(BOOL success, NSError *error) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            dispatch_async(strongSelf.stateQueue, ^{
                [strongSelf libraryDidFinishLocked:item success:success error:error];
            });
        }];

    [self scheduleWatchdogForItem:item attempt:item.attempts];
}

/// 看门狗：单个依赖长时间没有任何字节进展 ⇒ 主动取消并记失败，
/// 免得一个卡死的请求把整条安装链（和后面排队的库）一起拖住。
- (void)scheduleWatchdogForItem:(A2LoaderLibrary *)item attempt:(NSInteger)attempt {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(kLibraryIdleTimeout * NSEC_PER_SEC)),
                   self.stateQueue, ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self.finished) return;
        // 已经换了尝试 / 已经结束 ⇒ 这条看门狗作废
        if (item.state != A2LoaderLibraryStateDownloading || item.attempts != attempt) return;

        NSTimeInterval idle = [NSDate.date timeIntervalSince1970] - item.lastActivity;
        if (idle < kLibraryIdleTimeout) {
            [self scheduleWatchdogForItem:item attempt:attempt];   // 有进展，续命
            return;
        }
        [self libraryWatchdogFiredLocked:item idle:idle];
    });
}

/// 只在 stateQueue 上调用：看门狗判定卡死后的收尾。
- (void)libraryWatchdogFiredLocked:(A2LoaderLibrary *)item idle:(NSTimeInterval)idle {
    if (item.state != A2LoaderLibraryStateDownloading) return;
    item.state = A2LoaderLibraryStateFailed;
    item.lastError = [NSString stringWithFormat:@"%.0f 秒没有字节进展", idle];
    A2LoaderLog(@"依赖卡死，主动放弃 name=%@ url=%@ 静默=%.0fs",
                item.name, item.urls.firstObject ?: @"(无)", idle);

    A2DownloadOperation *op = item.operation;
    item.operation = nil;
    if (op) [[A2DownloadEngine sharedClient] cancelOperation:op];

    [self.libraryFailed addObject:item];
    if (self.libraryInFlight > 0) self.libraryInFlight -= 1;
    self.libraryDone += 1;
    [self pumpLibrariesLocked];
}

/// 只在 stateQueue 上调用：单个依赖的完成回调。
- (void)libraryDidFinishLocked:(A2LoaderLibrary *)item
                       success:(BOOL)success
                         error:(NSError * _Nullable)error {
    // 看门狗可能已经把它判死并收过账：这里只做忽略
    if (item.state != A2LoaderLibraryStateDownloading) return;

    item.operation = nil;
    if (self.libraryInFlight > 0) self.libraryInFlight -= 1;
    self.libraryDone += 1;

    if (success) {
        item.state = A2LoaderLibraryStateDone;
        self.librarySucceeded += 1;
        A2LoaderLog(@"依赖完成 name=%@ (%ld/%ld)",
                    item.name, (long)self.libraryDone, (long)self.libraryTotal);
    } else {
        item.state = A2LoaderLibraryStateFailed;
        item.lastError = error.localizedDescription ?: @"下载失败";
        [self.libraryFailed addObject:item];
        // ★指名道姓★：失败必须能在日志里看到是哪个库、哪个地址、什么原因
        A2LoaderLog(@"依赖失败 name=%@ 第%ld次 url=%@ 原因=%@",
                    item.name, (long)item.attempts,
                    item.urls.firstObject ?: @"(无)", item.lastError);
    }

    double total = (double)MAX(self.libraryTotal, 1);
    double done = (double)MIN(self.libraryDone, MAX(self.libraryTotal, 1));
    [self report:0.35 + 0.55 * (done / total)
         message:[NSString stringWithFormat:@"正在下载加载器依赖（%ld/%ld）",
                  (long)MIN(self.libraryDone, MAX(self.libraryTotal, 1)),
                  (long)self.libraryTotal]];

    [self pumpLibrariesLocked];
}

/// 只在 stateQueue 上调用：这一轮跑完了 —— 要么整批重试，要么出结论。
- (void)libraryRoundDidFinishLocked {
    if (self.libraryFailed.count > 0 && self.libraryRound + 1 < kLibraryRounds) {
        NSMutableArray<A2LoaderLibrary *> *retry = [self.libraryFailed mutableCopy];
        [self.libraryFailed removeAllObjects];
        A2LoaderLog(@"第 %ld 轮结束：失败 %lu 个，整批重试（第 %ld 轮）",
                    (long)self.libraryRound + 1, (unsigned long)retry.count,
                    (long)self.libraryRound + 2);
        self.libraryRound += 1;
        for (A2LoaderLibrary *item in retry) item.state = A2LoaderLibraryStatePending;
        self.libraryQueue = retry;
        [self pumpLibrariesLocked];
        return;
    }

    NSUInteger failedCount = self.libraryFailed.count;
    A2LoaderLog(@"依赖汇总：处理 %ld 个，成功 %ld 个，失败 %lu 个",
                (long)self.libraryTotal, (long)self.librarySucceeded,
                (unsigned long)failedCount);

    if (failedCount > 0) {
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        NSUInteger limit = MIN(failedCount, (NSUInteger)5);
        for (NSUInteger i = 0; i < limit; i++) {
            A2LoaderLibrary *item = self.libraryFailed[i];
            [names addObject:item.name];
            A2LoaderLog(@"   失败明细 name=%@ path=%@ url=%@ 原因=%@",
                        item.name, item.relativePath,
                        item.urls.firstObject ?: @"(无)",
                        item.lastError ?: @"(未知)");
        }
        NSString *detail = [names componentsJoinedByString:@"、"];
        [self failWithError:[self err:[NSString stringWithFormat:
            @"加载器依赖下载失败 %lu 个（%@%@），实例无法启动；请检查网络后重新安装",
            (unsigned long)failedCount, detail,
            failedCount > limit ? @" 等" : @""]]];
        return;
    }

    [self verifyInstanceAndFinish];
}

#pragma mark - 收尾

- (void)verifyInstanceAndFinish {
    A2GamePath *path = [A2GamePath pathWithGameHome:self.gameHome];
    NSString *jsonPath = [path versionJSONPath:self.versionName];
    NSString *jarPath = [path versionJarPath:self.versionName];
    BOOL jsonOK = [NSFileManager.defaultManager fileExistsAtPath:jsonPath];
    BOOL jarOK = [NSFileManager.defaultManager fileExistsAtPath:jarPath];
    A2LoaderLog(@"实例校验 id=%@ json=%d jar=%d", self.versionName, jsonOK, jarOK);

    if (!jsonOK || !jarOK) {
        [self failWithMessage:[NSString stringWithFormat:
            @"加载器安装收尾校验未通过：versions/%@ 缺 json 或 jar（json=%d jar=%d）",
            self.versionName, jsonOK, jarOK]];
        return;
    }
    [self finish];
}

- (void)finish {
    if (self.finished) return;
    self.finished = YES;
    [self report:1.0 message:@"加载器安装完成"];
    A2LoaderLog(@"%@ 安装完成 id=%@", self.loader.displayName, self.versionName);
    __weak typeof(self) weakSelf = self;
    A2Main(^{
        __strong typeof(weakSelf) self = weakSelf;
        if (self.completionBlock) self.completionBlock(YES, nil);
    });
}

#pragma mark - 工具

/// 按顺序尝试多个候选地址取 JSON：先走一遍列表，整轮失败后隔 1.5s 再来一遍。
/// 镜像降级的核心（官方超时、镜像 404 都要能落到另一个源）。
- (void)fetchJSONFromCandidates:(NSArray<NSString *> *)candidates
                     completion:(void (^)(NSDictionary *, NSString *, NSError *))completion {
    if (candidates.count == 0) {
        A2Main(^{ if (completion) completion(nil, nil, [self err:@"没有可用的配置地址"]); });
        return;
    }

    __block NSUInteger index = 0;
    __block NSInteger round = 0;
    __block void (^tryNext)(void) = nil;
    __weak typeof(self) weakSelf = self;

    tryNext = ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;

        if (index >= candidates.count) {
            if (round >= 1) {
                if (completion) {
                    completion(nil, nil, [self err:@"所有候选源都不可用（已重试一轮）"]);
                }
                tryNext = nil;
                return;
            }
            round += 1;
            index = 0;
            A2LoaderLog(@"全部候选失败，1.5s 后整轮重试");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ if (tryNext) tryNext(); });
            return;
        }

        NSString *url = candidates[index];
        index += 1;
        A2LoaderLog(@"请求 profile (%lu/%lu) %@",
                    (unsigned long)index, (unsigned long)candidates.count, url);

        [self fetchJSON:url completion:^(id json, NSError *error) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (!error && [json isKindOfClass:NSDictionary.class]) {
                if (completion) completion((NSDictionary *)json, url, nil);
                tryNext = nil;
                return;
            }
            if (!error && json) A2LoaderLog(@"profile 内容不是对象：%@", url);
            if (tryNext) tryNext();
        }];
    };
    tryNext();
}

- (void)fetchJSON:(NSString *)urlString completion:(void (^)(id, NSError *))completion {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        A2Main(^{ if (completion) completion(nil, [self err:@"配置地址无效"]); });
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 20;
    [req setValue:kUserAgent forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];

    NSURLSessionDataTask *t = [_session dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *error) {
        NSHTTPURLResponse *http = [resp isKindOfClass:NSHTTPURLResponse.class]
            ? (NSHTTPURLResponse *)resp : nil;
        if (error || http.statusCode >= 400 || data.length == 0) {
            NSString *reason = error.localizedDescription
                ?: (http ? [NSString stringWithFormat:@"HTTP %ld", (long)http.statusCode]
                         : @"响应为空");
            A2Main(^{
                if (completion) {
                    completion(nil, [self err:[NSString stringWithFormat:
                        @"获取加载器配置失败：%@", reason]]);
                }
            });
            return;
        }
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        A2Main(^{ if (completion) completion(json, nil); });
    }];
    [t resume];
}

- (void)report:(double)progress message:(NSString *)message {
    A2Main(^{
        if (self.progressBlock) {
            self.progressBlock(MAX(0, MIN(1, progress)), message);
        }
    });
}

- (void)failWithMessage:(NSString *)msg {
    [self failWithError:[self err:msg]];
}

- (void)failWithError:(NSError *)error {
    if (self.finished) return;
    self.finished = YES;
    A2LoaderLog(@"安装失败 id=%@ 原因=%@", self.versionName,
                error.localizedDescription ?: @"(未知)");
    [A2Logger error:@"A2ModLoaderInstaller" message:error.localizedDescription];
    __weak typeof(self) weakSelf = self;
    A2Main(^{
        __strong typeof(weakSelf) self = weakSelf;
        if (self.completionBlock) self.completionBlock(NO, error);
    });
}

- (NSError *)err:(NSString *)msg {
    return [NSError errorWithDomain:@"A2ModLoaderInstaller" code:1
                           userInfo:@{NSLocalizedDescriptionKey: msg ?: @"安装失败"}];
}

@end
