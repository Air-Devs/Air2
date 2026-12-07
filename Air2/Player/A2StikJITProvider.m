//
//  A2StikJITProvider.m
//  Air2
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Player —— 【内建 JIT】三个动作的真实现（配对文件 → RSD 端点 → attach 开 JIT）。
//
//  ★为什么不重写隧道★：TLS-PSK + RSD 服务调用在 StikJIT.framework 内部（Rust
//  rppairing），我们只准备「配对文件 + 端点」。本仓自研的 a2_tlspsk_* 是另一条
//  链（缺的正是 RSD service 调用），两条并存、互不替代，见 docs/JIT-BUILTIN-STIKJIT.md §6。
//
//  ★为什么用 NSNetServiceBrowser 而不是 A2RPRSDDiscovery★：后者返回的是
//  `nw_endpoint_t`（Bonjour 服务类型端点，给 pair-verify 直接建连用），拿不到
//  「host + port」这两个 StikJIT.Configuration 需要的值；NSNetService 解析后才给
//  hostName/port。两者都是 `_remotepairing._tcp`，不是第二套协议。
//
//  ★日志前缀★：所有判据行 `[A2-JIT-BUILTIN]`（真机 grep 这一串即可复盘整条链）。
//

#include <sys/socket.h>
#include <errno.h>
#include <dlfcn.h>
#import "A2JITProgressHUD.h"
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>
#import "A2StikJITProvider.h"
#import "A2Log.h"
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <string.h>
#import "A2JITHelperBridge.h"   // ★内建 JIT 走扩展进程（进程不能 attach 自己）

#import <UIKit/UIKit.h>
#import <dlfcn.h>

#import "A2JITPairingFileStore.h"
#import "a2_log.h"
#import "A2StikJITBridge.h"

// 前置声明（定义在下方；C 需要先声明后使用）
static void a2jit_log(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);


/// 端点发现的时间上限（秒）。★上限由这里夹住★：Bonjour 不给结果时不能把
/// A2JITEnabler 的等待预算（120s）全耗在发现上。
static const NSTimeInterval kA2StikJITDiscoveryCap = 8.0;
/// 发现失败时的日志去重标记（同一进程内只打一次「没发现端点」的完整解释）。
static BOOL gA2StikJITLoggedNoEndpoint = NO;

/**
 LocalDevVPN 的本机 IPv4 地址（10.7.0.0/16）。

 不再限制接口名必须叫 `utun`、也不再要求 `IFF_UP`：LocalDevVPN 的新旧版本
 对 device/tunnel 的 10.7.0.0 / 10.7.0.1 标注曾经反过来
 （jkcoxson/LocalDevVPN#24），而且 packet tunnel 的接口名/flag 在不同 iOS
 版本上不完全一致。判据只认「任意接口上存在 10.7/16 的 IPv4 地址」。

 - 返回 nil 且 detail 以 `getifaddrs` 开头：系统调用失败，调用方应 fail-open；
 - 返回 nil 且 detail 是接口清单：确实没找到 10.7/16。
 */
static NSString *_Nullable A2LocalDevVPNADdress(NSString *_Nullable *_Nullable detailOut) {
    if (detailOut) *detailOut = nil;
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) {
        if (detailOut) {
            *detailOut = [NSString stringWithFormat:@"getifaddrs errno=%d", errno];
        }
        return nil;
    }
    NSString *preferredOne = nil;    // 10.7.0.1：LocalDevVPN 默认的 device 地址
    NSString *preferredZero = nil;   // 10.7.0.0：旧版本 device/tunnel 反过来时的地址
    NSString *firstMatch = nil;
    NSMutableString *seen = [NSMutableString string];
    for (struct ifaddrs *p = list; p != NULL; p = p->ifa_next) {
        if (p->ifa_addr == NULL || p->ifa_addr->sa_family != AF_INET) continue;
        uint32_t ip = ntohl(((struct sockaddr_in *)p->ifa_addr)->sin_addr.s_addr);
        char text[INET_ADDRSTRLEN] = {0};
        if (inet_ntop(AF_INET, &((struct sockaddr_in *)p->ifa_addr)->sin_addr,
                      text, sizeof(text)) == NULL) {
            continue;
        }
        const char *name = p->ifa_name ?: "?";
        [seen appendFormat:@"%s=%s ", name, text];
        if ((ip & 0xFFFF0000u) != 0x0A070000u) continue;
        NSString *address = [NSString stringWithUTF8String:text];
        if ([address isEqualToString:@"10.7.0.1"]) {
            preferredOne = address;
        } else if ([address isEqualToString:@"10.7.0.0"]) {
            preferredZero = address;
        } else if (firstMatch == nil) {
            firstMatch = address;
        }
    }
    freeifaddrs(list);
    NSString *found = preferredOne ?: preferredZero ?: firstMatch;
    if (found.length == 0 && detailOut) {
        *detailOut = seen.length > 0 ? seen : @"(no AF_INET interface)";
    }
    return found;
}

/// 拉起 LocalDevVPN（主线程 UIKit；后台队列会同步切主线程）。
static BOOL A2OpenLocalDevVPN(void) {
    NSURL *vpn = [NSURL URLWithString:@"localdevvpn://enable?scheme=air2"];
    if (vpn == nil) return NO;
    __block BOOL canOpen = NO;
    void (^open)(void) = ^{
        canOpen = [[UIApplication sharedApplication] canOpenURL:vpn];
        if (canOpen) {
            [[UIApplication sharedApplication] openURL:vpn options:@{} completionHandler:nil];
        }
    };
    if ([NSThread isMainThread]) {
        open();
    } else {
        dispatch_sync(dispatch_get_main_queue(), open);
    }
    return canOpen;
}

#pragma mark - 日志出口（Swift 桥 → a2_log）

/// 桥的进度日志 → 统一判据出口。★C 函数指针，不许捕获上下文★。
static void a2stikjit_bridge_log_sink(const char *line) {
    if (line == NULL) return;
    a2jit_log(@"[A2-JIT-BUILTIN] %s", line);
}

#pragma mark - 框架定位 / 加载

/// 包内框架路径（<App>/Frameworks/StikJIT.framework）。
static NSString *a2stikjit_framework_path(void) {
    NSString *frameworks = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks"];
    return [frameworks stringByAppendingPathComponent:@"StikJIT.framework"];
}

static NSString *a2stikjit_framework_binary(void) {
    return [a2stikjit_framework_path() stringByAppendingPathComponent:@"StikJIT"];
}

/// 幂等 dlopen。★为什么要 dlopen 而不是只靠链接★：框架是 weak_framework 链接的
/// （iOS < 17.4 装不上时不至于让主程序起不来），所以「能不能真的用」要在运行时确认；
/// dlopen 失败 ⇒ 一条可读原因，绝不去碰弱符号（碰了就是 0 地址调用）。
static BOOL a2stikjit_ensure_loaded(NSString *_Nullable *_Nullable whyOut) {
    static dispatch_once_t once;
    static BOOL loaded = NO;
    static NSString *loadWhy = nil;
    dispatch_once(&once, ^{
        NSString *binary = a2stikjit_framework_binary();
        if (![NSFileManager.defaultManager fileExistsAtPath:binary]) {
            loadWhy = [NSString stringWithFormat:@"包内没有 Frameworks/StikJIT.framework/StikJIT（%@）", binary];
            return;
        }
        void *h = dlopen(binary.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
        if (h == NULL) {
            const char *e = dlerror();
            loadWhy = [NSString stringWithFormat:@"dlopen 失败：%s（iOS < 17.4？框架 minos=17.4）", e ?: "?"];
            return;
        }
        loaded = YES;
    });
    if (!loaded && whyOut) *whyOut = loadWhy ?: @"StikJIT.framework 未能加载";
    return loaded;
}

#pragma mark - 端点发现

/// `_remotepairing._tcp` 的一个解析结果。
@interface A2StikJITEndpoint : NSObject
@property (nonatomic, copy) NSString *host;
@property (nonatomic, assign) uint16_t port;
@end

// ★a2_log_criterion 不支持 %@★（它是 C 变参，只走 printf 家族）——
//   真机证据：enableBuiltInJIT 里带 %@ 的那几行直接把进程格式化崩在 CFStringAppendFormat。
//   这里包一层 ObjC 格式化，再以 %s 交给 C 日志；所有调用点统一走它。
static void a2jit_log(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void a2jit_log(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    a2_log_criterion(@"%s", msg.UTF8String ?: "");   // 前缀已由调用点自带，避免重复
}

@implementation A2StikJITEndpoint
@end

/// 在**当前线程**跑一小段 runloop，等 Bonjour 解析出 host/port。
/// ★必须在后台线程调用★（会阻塞到 deadline 或解析成功）。
@interface A2StikJITDiscovery : NSObject <NSNetServiceBrowserDelegate, NSNetServiceDelegate>
@property (nonatomic, strong) NSNetServiceBrowser *browser;
@property (nonatomic, strong) NSMutableArray<NSNetService *> *services;
@property (nonatomic, strong) A2StikJITEndpoint *resolved;
@property (nonatomic, copy) NSString *lastError;
@end

@implementation A2StikJITDiscovery

- (instancetype)init {
    self = [super init];
    if (self) {
        _services = [NSMutableArray array];
    }
    return self;
}

- (nullable A2StikJITEndpoint *)waitForEndpointWithTimeout:(NSTimeInterval)budget {
    self.browser = [[NSNetServiceBrowser alloc] init];
    self.browser.delegate = self;
    [self.browser searchForServicesOfType:@"_remotepairing._tcp." inDomain:@""];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:budget];
    while (self.resolved == nil && [deadline timeIntervalSinceNow] > 0) {
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode
                               beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    }
    [self.browser stop];
    self.browser = nil;
    return self.resolved;
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)browser
            didFindService:(NSNetService *)service
                moreComing:(BOOL)moreComing {
    (void)browser; (void)moreComing;
    service.delegate = self;
    [self.services addObject:service];
    [service resolveWithTimeout:2.0];
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)browser
          didNotFindService:(NSNetService *)service
                moreComing:(BOOL)moreComing {
    (void)browser; (void)service; (void)moreComing;
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)browser didNotSearch:(NSDictionary<NSString *, NSNumber *> *)errorDict {
    (void)browser;
    self.lastError = [NSString stringWithFormat:@"Bonjour 搜索被拒（%@）—— Info.plist 的 NSBonjourServices 是否含 _remotepairing._tcp？",
                      errorDict];
}

- (void)netServiceDidResolveAddress:(NSNetService *)sender {
    NSString *host = sender.hostName;
    NSInteger port = sender.port;
    if (host.length == 0 || port <= 0 || port > 65535) return;
    // ★Bonjour 的 hostName 常带结尾点★（"localhost." / "Mac.local."），去掉再交给框架。
    if ([host hasSuffix:@"."]) host = [host substringToIndex:host.length - 1];
    A2StikJITEndpoint *ep = [A2StikJITEndpoint new];
    ep.host = host;
    ep.port = (uint16_t)port;
    if (self.resolved == nil) self.resolved = ep;
}

- (void)netService:(NSNetService *)sender didNotResolve:(NSDictionary<NSString *, NSNumber *> *)errorDict {
    (void)sender; (void)errorDict;
}

@end

#pragma mark - A2StikJITProvider


// ★2026-11-13★ DDI 下载搬到主进程：appex 里下载时主 App 拿不到进度（真机：等 75 秒后重试）。
//   框架里已经加了 C 入口 a2_ddi_download_start（带 progress 回调），这里直接调它，
//   进度通过 A2JITProgressHUD 显示给用户。
typedef void (*A2DDIProgressFn)(double, const char *);
typedef void (*A2DDIDoneFn)(int32_t);
typedef void (*A2DDIStartFn)(const char *, A2DDIProgressFn, A2DDIDoneFn);
typedef int64_t (*A2DDIBytesFn)(const char *);

static dispatch_semaphore_t gA2DDISem = nil;
static int32_t gA2DDIResult = -99;

static void a2_ddi_progress_cb(double fraction, const char *msg) {
    NSString *detail = (msg != NULL) ? [NSString stringWithUTF8String:msg] : nil;
    [[A2JITProgressHUD shared] updateProgress:fraction detail:detail];
    [A2Log criterion:@"[A2-DDI] %.0f%% %s", fraction * 100, msg ?: ""];
}

static void a2_ddi_done_cb(int32_t code) {
    gA2DDIResult = code;
    if (gA2DDISem != nil) dispatch_semaphore_signal(gA2DDISem);
}

/// 在主进程内确保 DDI 已下载。返回 0=成功，其它=失败/跳过。
static int a2_ensure_ddi_inprocess(NSString *rootDir) {
    // ★2026-11-15★ 用户要求：DDI 下载可以不成功，但目录必须先存在，
    //   好让他把 StikDebug 下好的 DDI 手动放进去。
    //   框架真实路径（日志实证）：<root>/StikJIT/DDI/Image.dmg
    if (rootDir.length) {
        NSString *ddiDir = [rootDir stringByAppendingPathComponent:@"StikJIT/DDI"];
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:ddiDir withIntermediateDirectories:YES attributes:nil error:NULL];
        NSString *img = [ddiDir stringByAppendingPathComponent:@"Image.dmg"];
        NSLog(@"[A2-DDI] 目录=%s 已存在=%d 路径: %s", ddiDir.UTF8String,
              (int)[fm fileExistsAtPath:img], img.UTF8String);
    }
    NSString *fw = [[[NSBundle mainBundle] privateFrameworksPath]
                    stringByAppendingPathComponent:@"StikJIT.framework/StikJIT"];
    void *h = dlopen(fw.UTF8String, RTLD_NOW);
    if (h == NULL) {
        [A2Log criterion:@"[A2-DDI] 框架加载失败：%s", dlerror()];
        return -1;
    }
    A2DDIStartFn start = (A2DDIStartFn)dlsym(h, "a2_ddi_download_start");
    A2DDIBytesFn bytesFn = (A2DDIBytesFn)dlsym(h, "a2_ddi_cache_bytes");
    if (start == NULL) {
        [A2Log criterion:@"[A2-DDI] 框架里没有 a2_ddi_download_start"];
        return -2;
    }
    NSString *root = [rootDir stringByAppendingPathComponent:@"StikJIT"];
    [NSFileManager.defaultManager createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:nil];
    if (bytesFn != NULL) {
        int64_t have = bytesFn(root.UTF8String);
        [A2Log criterion:@"[A2-DDI] 现有缓存 %lld 字节（%@）", (long long)have, root];
        if (have > 50LL * 1024 * 1024) {
            [A2Log criterion:@"[A2-DDI] 缓存够大，跳过下载"];
            return 0;
        }
    }
    gA2DDISem = dispatch_semaphore_create(0);
    gA2DDIResult = -99;
    [[A2JITProgressHUD shared] showWithTitle:@"正在准备开发者镜像"];
    start(root.UTF8String, a2_ddi_progress_cb, a2_ddi_done_cb);
    long waited = dispatch_semaphore_wait(gA2DDISem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(600 * NSEC_PER_SEC)));
    if (waited != 0) {
        [A2Log criterion:@"[A2-DDI] 等待超时（600 秒）"];
        [[A2JITProgressHUD shared] hide];
        return -3;
    }
    [A2Log criterion:@"[A2-DDI] 下载结束 code=%d", (int)gA2DDIResult];
    [[A2JITProgressHUD shared] hide];
    return (int)gA2DDIResult;
}

@implementation A2StikJITProvider

+ (BOOL)isAvailable {
    return [self unavailableReason] == nil;
}

+ (NSString *)unavailableReason {
    if (@available(iOS 17.4, *)) {
        // 继续
    } else {
        return @"内建 JIT 需要 iOS 17.4+（StikJIT.framework 的最低系统版本）";
    }
    if (![NSFileManager.defaultManager fileExistsAtPath:a2stikjit_framework_binary()]) {
        return @"包内缺少 Frameworks/StikJIT.framework（打包时未嵌入：见 docs/JIT-BUILTIN-STIKJIT.md §4）";
    }
    NSString *why = nil;
    if (!a2stikjit_ensure_loaded(&why)) {
        return why;
    }
    return nil;
}

+ (NSString *)frameworkVersion {
    NSString *plistPath = [a2stikjit_framework_path() stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plistPath];
    NSString *v = info[@"CFBundleShortVersionString"];
    return v.length > 0 ? v : nil;
}

+ (nullable NSString *)localDevVPNADdress {
    return A2LocalDevVPNADdress(NULL);
}

+ (NSString *)pairingFilePath {
    A2JITPairingFileStore *store = [A2JITPairingFileStore defaultStore];
    NSString *path = [store importedFilePath];
    if (path.length > 0 && [NSFileManager.defaultManager fileExistsAtPath:path]) {
        return path;
    }
    // 兜底：约定目录下的候选名（与 A2JITLocalFactsSource.candidatePairingFilePaths 同口径，
    // 但不新造第三套路径规则——只查 A2JITPairingFileStore 自己声明的候选名）。
    NSString *dir = [A2JITPairingFileStore defaultDirectory];
    for (NSString *name in [A2JITPairingFileStore candidateFileNames]) {
        NSString *candidate = [dir stringByAppendingPathComponent:name];
        if ([NSFileManager.defaultManager fileExistsAtPath:candidate]) {
            return candidate;
        }
    }
    return nil;
}

+ (BOOL)enableBuiltInJITWithBudget:(NSTimeInterval)budget
                            reason:(NSString *_Nullable *_Nullable)whyOut {
    if (whyOut) *whyOut = nil;

    NSString *unavailable = [self unavailableReason];
    if (unavailable != nil) {
        if (whyOut) *whyOut = unavailable;
        a2jit_log(@"[A2-JIT-BUILTIN] 不可用：%s", unavailable.UTF8String ?: "(nil)");
        return NO;
    }

    // ---- ① 配对文件 ----
    NSString *pairing = [self pairingFilePath];
    if (pairing.length == 0) {
        NSString *why = @"没有可用的配对文件（先在「运行环境 › JIT」导入 pairingFile.plist / .mobiledevicepairing）";
        if (whyOut) *whyOut = why;
        a2jit_log(@"[A2-JIT-BUILTIN] 步骤1/3 配对文件：%s", why.UTF8String ?: "(nil)");
        return NO;
    }
    a2jit_log(@"[A2-JIT-BUILTIN] 步骤1/3 配对文件就绪");

    // ---- ①b LocalDevVPN 必须先连上（Henge JITSetup.swift:496-504 同口径）----
    //   判据：任意接口上出现 10.7.0.0/16 的 IPv4。不要绑 utun 名字 / IFF_UP：
    //   LocalDevVPN 不同版本对 10.7.0.0/10.7.0.1 的 device/tunnel 标注会反过来，
    //   接口名/flag 也不稳定；绑名字会把「VPN 已开」误判成未连接。
    NSString *vpnProbeDetail = nil;
    NSString *vpnAddress = A2LocalDevVPNADdress(&vpnProbeDetail);
    BOOL vpnProbeFailed = [vpnProbeDetail hasPrefix:@"getifaddrs"];
    if (vpnAddress.length > 0) {
        [A2Log criterion:@"[A2-JIT-BUILTIN] 步骤1b LocalDevVPN=已连接（%@）",
         vpnAddress];
    } else if (vpnProbeFailed) {
        // 系统调用失败不能当成「VPN 未连接」：继续走 appex，让真实 TCP 连接决定。
        [A2Log criterion:@"[A2-JIT-BUILTIN] 步骤1b LocalDevVPN 探测失败（%@）⇒ 继续尝试",
         vpnProbeDetail ?: @"unknown"];
    } else {
        // ★不在这里拦死★：接口探测在 iOS 上可能因为接口名/flag/子网差异看不到
        //   VPN（用户已开 VPN 却提示未就绪，就是这一类）。继续让 appex 用真实
        //   TCP 连接判定；只有它明确回报 unreachable 时才拉起 LocalDevVPN。
        [A2Log criterion:@"[A2-JIT-BUILTIN] 步骤1b 接口探测未命中（%@）⇒ 继续交给 appex 实连判定",
         vpnProbeDetail ?: @"(none)"];
    }

    // ---- ② RSD 端点 ----
    NSTimeInterval findBudget = MIN(MAX(budget, 2.0), kA2StikJITDiscoveryCap);
    A2StikJITDiscovery *discovery = [A2StikJITDiscovery new];
    A2StikJITEndpoint *ep = [discovery waitForEndpointWithTimeout:findBudget];
    if (ep == nil) {
        // ★2026-11-08 用户口径★ Bonjour 名字（Zhous-iPhone.local）在 appex 里连不上，
        //   改走 LocalDevVPN 的回环地址；端口退回 iOS 默认的 49152。
        if (!gA2StikJITLoggedNoEndpoint) {
            gA2StikJITLoggedNoEndpoint = YES;
            a2jit_log(@"[A2-JIT-BUILTIN] 步骤2/3 Bonjour 未发现端点 ⇒ 用 LocalDevVPN 地址 + 默认端口 49152");
        }
    }
    // ★LocalDevVPN 隧道里的"本机"地址 = 10.7.0.1★（Henge JITSetup.swift:496-504：
    //   网段 10.7.0.0/16、VPN 自身 10.7.1.1、被访问设备 10.7.0.1 = StikJIT 默认 device address）。
    // ★主机恒用 LocalDevVPN 的设备地址 10.7.0.1★（用户实测：device 10.7.0.1/32、tunnel 10.7.1.1/32）。
    //   Bonjour 给出的 Zhous-iPhone.local 在 appex 里解析不了，只能借它的**端口**。
    // ★优先用本机实际探测到的 LocalDevVPN 地址★：LocalDevVPN 不同版本会把
    //   device/tunnel 的 10.7.0.0 / 10.7.0.1 标注反过来，硬编码会连错端。
    //   探测不到（或 getifaddrs 失败）才退回历史默认 10.7.0.1。
    // ★固定 10.7.0.1★：StikJIT 的 device address 是协议常量，不是「本机任意
    //   10.7/16 地址」。fab179 光影包就是写死这个值；合并版改成 vpnAddress 后，
    //   若探测到 tunnel 端 10.7.0.0 / 10.7.1.1，appex 的 prepare 会把 DDI/RSD
    //   发到错误地址 ⇒ 返回 code=12（开发者镜像未就绪）。
    //   vpnAddress 只用于 liveness 日志，不参与 deviceAddress。
    NSString *rsdHost = @"10.7.0.1";
    NSNumber *rsdPort = @((ep != nil) ? ep.port : 49152);
    a2jit_log(@"[A2-JIT-BUILTIN] 步骤2/3 目标端点已确定（LocalDevVPN %@）", rsdHost);

    // ★主进程内先把 DDI 下好并显示进度★（appex 里下的话主 App 拿不到进度）
    {
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        int rc = a2_ensure_ddi_inprocess(docs ?: NSTemporaryDirectory());
        a2jit_log(@"[A2-JIT-BUILTIN] 主进程 DDI 预下载 rc=%d", rc);
    }

    // ---- ②b 先让扩展 prepare：下载/挂载 DDI（Henge JITSetup.swift:315-330 同口径）----
    //   DDI 不准备好，enable 只会 attach 失败。
    {
        NSError *prepErr = nil;
        NSData *prepReq = [A2JITHelperBridge requestDataWithOperation:A2JITHelperOperationPrepare
                                                            targetPID:0
                                                          pairingData:[NSData dataWithContentsOfFile:pairing]
                                                         scriptBase64:nil
                                                              rsdPort:rsdPort
                                                         deviceAddress:rsdHost
                                                                error:&prepErr];
        if (prepReq != nil) {
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block NSInteger prepCode = -1;
            __block NSString *prepMsg = nil;
            [A2JITHelperBridge startWithRequestData:prepReq completion:^(NSDictionary<NSString *, id> *resp, NSError *err) {
                prepCode = resp ? [resp[A2JITHelperResponseCodeKey] integerValue] : -1;
                prepMsg = resp ? resp[A2JITHelperResponseMessageKey] : err.localizedDescription;
                dispatch_semaphore_signal(sem);
            }];
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_SEC)));
            [A2Log criterion:@"[A2-JIT-BUILTIN] 步骤2b DDI 准备：code=%ld", (long)prepCode];
            if (prepMsg.length > 0) {
                [A2Log criterion:@"[A2-JIT-BUILTIN] 步骤2b 详情见上一条 appex 日志"];
            }
            if (prepCode == 11) {
                // appex 的真实 TCP 连接已经确认不可达：这时才拉起 VPN，
                // 避免「接口探测误判」把已经连上的用户又拦一次。
                BOOL opened = A2OpenLocalDevVPN();
                if (whyOut) {
                    *whyOut = opened
                        ? @"LocalDevVPN 不可达：已帮你打开它，连上后回来再试"
                        : @"LocalDevVPN 不可达（请确认已连接）";
                }
                return NO;
            }
            if (prepCode != 10) {
                if (whyOut) *whyOut = [NSString stringWithFormat:@"开发者镜像未就绪：%@", prepMsg ?: @"超时"];
                return NO;
            }
        }
    }

    // ---- ③ 交给扩展进程去 attach（进程不能 attach 自己）----
    //   ★2026-11-08★ 原先在这里直接调 a2_stikjit_enable_jit(getpid()) ⇒ 自己 attach 自己，
    //   必然失败。改走 Air2JITHelper.appex：把 pid + 配对文件 + 脚本交给它，
    //   由它在独立进程里 attach 我们并服务 brk。参考 Henge JITBuiltIn.swift。
    NSString *helperWhy = [A2JITHelperBridge unavailableReason];
    if (helperWhy.length > 0) {
        if (whyOut) *whyOut = helperWhy;
        a2jit_log(@"[A2-JIT-BUILTIN] 步骤3/3 扩展不可用：%s", helperWhy.UTF8String ?: "(nil)");
        return NO;
    }
    NSData *pairingData = [NSData dataWithContentsOfFile:pairing];
    if (pairingData.length == 0) {
        if (whyOut) *whyOut = @"读不到配对文件内容";
        return NO;
    }
    NSString *scriptPath = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Air2JIT69.js"];
    NSString *scriptText = [NSString stringWithContentsOfFile:scriptPath encoding:NSUTF8StringEncoding error:NULL];
    NSString *scriptB64 = [[scriptText dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0];

    NSError *reqErr = nil;
    NSData *req = [A2JITHelperBridge requestDataWithOperation:A2JITHelperOperationEnable
                                                   targetPID:(int32_t)getpid()
                                                 pairingData:pairingData
                                                scriptBase64:scriptB64
                                                     rsdPort:rsdPort
                                                deviceAddress:rsdHost
                                                       error:&reqErr];
    if (req == nil) {
        NSString *why = [NSString stringWithFormat:@"构造请求失败：%@", reqErr.localizedDescription ?: @"—"];
        if (whyOut) *whyOut = why;
        a2jit_log(@"[A2-JIT-BUILTIN] 步骤3/3 %s", why.UTF8String ?: "(nil)");
        return NO;
    }
    a2jit_log(@"[A2-JIT-BUILTIN] 步骤3/3 交给扩展（pid/端口见上一条）");

    __block BOOL helperOK = NO;
    __block NSInteger helperCode = -1;
    __block NSString *helperMsg = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    BOOL started = [A2JITHelperBridge startWithRequestData:req
                                                completion:^(NSDictionary<NSString *, id> *resp, NSError *err) {
        if (resp != nil) {
            helperOK = [resp[A2JITHelperResponseSuccessKey] boolValue];
            helperCode = [resp[A2JITHelperResponseCodeKey] integerValue];
            helperMsg = resp[A2JITHelperResponseMessageKey];
        } else {
            helperMsg = err.localizedDescription;
        }
        dispatch_semaphore_signal(sem);
    }];
    if (!started) {
        if (whyOut) *whyOut = @"扩展请求未被受理（appex 缺失或系统拒绝）";
        a2jit_log(@"[A2-JIT-BUILTIN] 步骤3/3 扩展请求未被受理（start=NO，系统拒绝拉起 appex）");
        return NO;
    }
    long waited = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(MAX(budget, 5.0) * NSEC_PER_SEC)));
    if (waited != 0) {
        if (whyOut) *whyOut = [NSString stringWithFormat:@"扩展 %.0f 秒内没有应答", MAX(budget, 5.0)];
        a2jit_log(@"[A2-JIT-BUILTIN] 步骤3/3 超时：扩展没应答（等待了 %.0f 秒）", MAX(budget, 5.0));
        return NO;
    }
    if (!helperOK) {
        // ★把扩展回的原因打成 ASCII 可读★（日志文件对中文会二次编码成乱码，代码/十六进制不会）
        NSData *msgData = [(helperMsg ?: @"") dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
        NSMutableString *hex = [NSMutableString string];
        const unsigned char *bp = msgData.bytes;
        NSUInteger hn = MIN((NSUInteger)48, msgData.length);
        for (NSUInteger i = 0; i < hn; i++) [hex appendFormat:@"%02x", bp[i]];
        a2jit_log(@"[A2-JIT-BUILTIN] 步骤3/3 扩展报告失败 code=%ld len=%lu hex=%s",
                  (long)helperCode, (unsigned long)msgData.length, hex.UTF8String ?: "");
        NSString *why = [NSString stringWithFormat:@"扩展失败：%@", helperMsg ?: @"(无原因)"];
        if (whyOut) *whyOut = why;
        return NO;
    }
    a2jit_log(@"[A2-JIT-BUILTIN] 步骤3/3 扩展报告成功");
    return YES;
}

+ (BOOL)prepareDDIWithBudget:(NSTimeInterval)budget
                      reason:(NSString *_Nullable *_Nullable)whyOut {
    if (whyOut) *whyOut = nil;
    NSString *unavailable = [A2JITHelperBridge unavailableReason];
    if (unavailable.length > 0) { if (whyOut) *whyOut = unavailable; return NO; }

    NSString *pairing = [self pairingFilePath];
    if (pairing.length == 0) {
        if (whyOut) *whyOut = @"没有配对文件（先在上一行导入）";
        return NO;
    }
    NSData *pairingData = [NSData dataWithContentsOfFile:pairing];
    if (pairingData.length == 0) {
        if (whyOut) *whyOut = @"读不到配对文件内容";
        return NO;
    }
    // ★2026-11-13★ 真正被调用的是 prepareDDIWithBudget（不是 enableBuiltInJITWithBudget）。
    //   DDI 下载必须在主进程做，否则主 App 拿不到进度，用户只看到"一个…就没了"。
    {
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        int rc = a2_ensure_ddi_inprocess(docs ?: NSTemporaryDirectory());
        a2jit_log(@"[A2-JIT-BUILTIN] 主进程 DDI 预下载(2) rc=%d", rc);
        if (rc != 0 && rc != -1 && rc != -2) {
            if (whyOut) *whyOut = [NSString stringWithFormat:@"开发者镜像下载失败（rc=%d）", rc];
            return NO;
        }
    }

    // 仅用于 liveness 日志：deviceAddress 固定 10.7.0.1（fab179 同口径）。
    NSString *vpnAddress = A2LocalDevVPNADdress(NULL);
    if (vpnAddress.length > 0) {
        a2jit_log(@"[A2-JIT-BUILTIN] prepare 固定 deviceAddress=10.7.0.1（接口探测=%s，仅 liveness）",
                  vpnAddress.UTF8String);
    }
    NSError *reqErr = nil;
    NSData *req = [A2JITHelperBridge requestDataWithOperation:A2JITHelperOperationPrepare
                                                   targetPID:0
                                                 pairingData:pairingData
                                                scriptBase64:nil
                                                     rsdPort:nil
                                                deviceAddress:@"10.7.0.1"
                                                       error:&reqErr];
    if (req == nil) {
        if (whyOut) *whyOut = [NSString stringWithFormat:@"构造请求失败：%@", reqErr.localizedDescription ?: @"—"];
        return NO;
    }
    __block BOOL ok = NO;
    __block NSInteger code = -1;
    __block NSString *msg = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    BOOL started = [A2JITHelperBridge startWithRequestData:req
                                               completion:^(NSDictionary<NSString *, id> *resp, NSError *err) {
        if (resp != nil) {
            ok = [resp[A2JITHelperResponseSuccessKey] boolValue];
            code = [resp[A2JITHelperResponseCodeKey] integerValue];
            msg = resp[A2JITHelperResponseMessageKey];
        } else {
            msg = err.localizedDescription;
        }
        dispatch_semaphore_signal(sem);
    }];
    if (!started) { if (whyOut) *whyOut = @"扩展请求未被受理"; return NO; }
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(MAX(budget, 20.0) * NSEC_PER_SEC))) != 0) {
        if (whyOut) *whyOut = @"扩展 20 秒内没应答（下载 DDI 可能更久，稍后重试）";
        return NO;
    }
    if (!ok) {
        if (code == 11) {
            BOOL opened = A2OpenLocalDevVPN();
            if (whyOut) {
                *whyOut = opened
                    ? @"LocalDevVPN 不可达：已帮你打开它，连上后回来再试"
                    : @"LocalDevVPN 不可达（请确认已连接）";
            }
            return NO;
        }
        if (whyOut) *whyOut = msg ?: @"扩展返回失败";
        return NO;
    }
    a2jit_log(@"[A2-JIT-BUILTIN] DDI 就绪");
    return YES;
}

@end
