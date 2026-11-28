//
//  A2JITHelperBridge.m
//  Air2
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Bridge —— 主 App 侧拉起内建 JIT helper appex 的实现。
//  结构对照 Henge ios/Henge/JIT/JITBuiltIn.swift:1-186（GPL-2.0-or-later）：
//    · 私有 NSExtension 协议 shim  ← JITBuiltIn.swift:7-23
//    · helper 的 bundle id 从包内 Info.plist 现取 ← JITBuiltIn.swift:61-64
//    · 一个请求一个会话对象、完成后从 running 列表移除 ← JITBuiltIn.swift:101-110 / 173-181
//    · 三个回调块（completion/cancellation/interruption）← JITBuiltIn.swift:130-145
//  与 Henge 的差别只有语言（ObjC vs Swift）与命名；调用序列一一对应。
//

#import "A2JITHelperBridge.h"

#import <TargetConditionals.h>
#import <dlfcn.h>
#import <errno.h>
#import <signal.h>
#import <stdlib.h>
#import <unistd.h>   // getpid() / kill()：日志里对照 helper 进程与主进程，以及重启时杀旧进程

NSString *const A2JITHelperErrorDomain = @"A2JITHelperBridge";
NSString *const A2JITHelperBundleName = @"Air2JITHelper.appex";
NSString *const A2JITHelperRequestItemKey = @"henge-jit-request";
NSString *const A2JITHelperResponseItemKey = @"henge-jit-response";
NSString *const A2JITHelperResponseSuccessKey = @"success";
NSString *const A2JITHelperResponseMessageKey = @"message";
NSString *const A2JITHelperResponseCodeKey = @"code";
NSString *const A2JITHelperResponseTXMPresentKey = @"txmPresent";

static NSError *A2JITHelperError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:A2JITHelperErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"(no reason)"}];
}

// ---------------------------------------------------------------------------
// 私有 NSExtension API（ExtensionFoundation）。
//  ★iOS 26 才有这个类★，所以只能用 NSClassFromString 取、用本地协议描述消息形状；
//  绝不能在头文件里 #import 它（没有公开头）。
//  消息签名与 Henge JITBuiltIn.swift:12-23 的 @objc protocol 逐条一致。
// ---------------------------------------------------------------------------
@protocol A2JITNSExtensionClass <NSObject>
/// `+[NSExtension extensionWithIdentifier:error:]`
+ (nullable id)extensionWithIdentifier:(NSString *)identifier
                                 error:(NSError *_Nullable *_Nullable)error;
@end

@protocol A2JITNSExtension <NSObject>
/// `-beginExtensionRequestWithInputItems:completion:`（completion 收到的 NSUUID 是 request identifier）
- (void)beginExtensionRequestWithInputItems:(NSArray *)items
                                 completion:(void (^)(NSUUID *_Nullable requestIdentifier))completion;
/// `-pidForRequestIdentifier:`（helper 进程的 pid，只用于日志判据）
- (int32_t)pidForRequestIdentifier:(NSUUID *)requestIdentifier;
- (void)setRequestCompletionBlock:(void (^)(NSUUID *_Nullable requestIdentifier,
                                            NSArray *_Nullable returnedItems))block;
- (void)setRequestCancellationBlock:(void (^)(NSUUID *_Nullable requestIdentifier,
                                              NSError *_Nullable error))block;
- (void)setRequestInterruptionBlock:(void (^)(NSUUID *_Nullable requestIdentifier))block;
@end

/// 尽量把 ExtensionFoundation 拉进来 —— 低版本上它不存在，所以判否不报错。
/// 调用点：`+unavailableReason`（唯一）。
static void A2JITHelperLoadExtensionFramework(void) {
    if (NSClassFromString(@"NSExtension") != nil) return;
    dlopen("/System/Library/Frameworks/ExtensionFoundation.framework/ExtensionFoundation", RTLD_NOW);
}

// ---------------------------------------------------------------------------
// 一次请求 = 一个会话对象。
// ★为什么必须有个对象撑着★：`enable` 请求要挂到 helper 反向 attach 完并 detach 为止
// （几十秒），期间 NSExtension 实例、三个回调块、调用方的 completion 都不能被释放；
// Henge 用 `running: [HelperRequest]`（JITBuiltIn.swift:42）做同一件事，这里用数组 + 全局表。
// 会话全部在主线程创建 / 结束（Henge 用 @MainActor 表达了同一约束）。
// ---------------------------------------------------------------------------
@interface A2JITHelperSession : NSObject
@property (nonatomic, strong, readonly) id extensionObject;
@property (nonatomic, strong, readonly) id<A2JITNSExtension> extension;
@property (nonatomic, copy, readonly) NSString *identifier;
@property (nonatomic, copy, readonly) NSString *operation;
/// 这条请求所在 helper 进程的 pid（`-pidForRequestIdentifier:` 现取）；0 = 还没起来。
/// ★installer 之后要按它杀进程★，所以必须留着（会话结束出表后，pid 仍在 spawned 表里）。
@property (nonatomic, assign) int32_t pid;
/// 请求 identifier（NSUUID 字符串）。日志里用它区分「installer 会话」与「重启后的会话」。
@property (nonatomic, copy, nullable) NSString *requestID;
@property (nonatomic, copy, nullable) void (^completion)(NSDictionary<NSString *, id> *_Nullable,
                                                         NSError *_Nullable);
- (instancetype)initWithExtension:(id)extensionObject
                       identifier:(NSString *)identifier
                        operation:(NSString *)operation
                       completion:(void (^)(NSDictionary<NSString *, id> *_Nullable,
                                            NSError *_Nullable))completion;
- (void)beginWithRequestData:(NSData *)requestData;
- (void)finishWithResponse:(nullable NSDictionary<NSString *, id> *)response
                     error:(nullable NSError *)error;
@end

/// 活着的会话（保活表）。调用点：`+startWithRequestData:` 加、`finishWithResponse:` 删。
static NSMutableArray<A2JITHelperSession *> *A2JITHelperSessions(void) {
    static NSMutableArray<A2JITHelperSession *> *sessions = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sessions = [NSMutableArray array];
    });
    return sessions;
}

/// 已经拉起过的 helper 进程 pid（★重启时要按它发 SIGKILL★）。
/// 为什么不直接用 sessions：installer 那条请求一结束就从 sessions 出表了，
/// 而此时进程还活着（它的 JVM 还在），必须另外记住 pid 才能杀干净。
/// 维护点：`-beginWithRequestData:` 的 begin 回执里追加；`+recycleHelper…` 与
/// `+killActiveHelperProcessesWithReason:` 杀完即清空。★只在主线程读写★（会话全在主线程建/收）。
static NSMutableArray<NSNumber *> *A2JITHelperSpawnedPIDs(void) {
    static NSMutableArray<NSNumber *> *pids = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        pids = [NSMutableArray array];
    });
    return pids;
}

@implementation A2JITHelperSession

- (instancetype)initWithExtension:(id)extensionObject
                       identifier:(NSString *)identifier
                        operation:(NSString *)operation
                       completion:(void (^)(NSDictionary<NSString *, id> *_Nullable,
                                            NSError *_Nullable))completion {
    self = [super init];
    if (self) {
        _extensionObject = extensionObject;   // ★强引用★：NSExtension 没了，请求就没了
        _extension = (id<A2JITNSExtension>)extensionObject;
        _identifier = [identifier copy];
        _operation = [operation copy];
        _completion = [completion copy];
    }
    return self;
}

- (void)beginWithRequestData:(NSData *)requestData {
    id<A2JITNSExtension> extension = self.extension;
    __weak typeof(self) weakSelf = self;

    // ① 先挂三个块，再 begin（顺序与 Henge JITBuiltIn.swift:130-148 一致）：
    //    块可能在任意队列到达，所以统一转回主线程再动状态。
    [extension setRequestCompletionBlock:^(NSUUID *_Nullable requestIdentifier,
                                           NSArray *_Nullable returnedItems) {
        id first = returnedItems.firstObject;
        NSDictionary *info = [first isKindOfClass:NSExtensionItem.class]
                                 ? ((NSExtensionItem *)first).userInfo
                                 : nil;
        id payload = info[A2JITHelperResponseItemKey];
        NSData *data = [payload isKindOfClass:NSData.class] ? payload : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSError *error = nil;
            NSDictionary<NSString *, id> *response = [A2JITHelperBridge responseFromPayload:data
                                                                                     error:&error];
            [weakSelf finishWithResponse:response error:error];
        });
    }];
    [extension setRequestCancellationBlock:^(NSUUID *_Nullable requestIdentifier,
                                             NSError *_Nullable error) {
        NSString *message = error.localizedDescription ?: @"the request was cancelled";
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf finishWithResponse:nil
                                   error:A2JITHelperError(5, [NSString stringWithFormat:
                                        @"JIT helper 停止了：%@", message])];
        });
    }];
    [extension setRequestInterruptionBlock:^(NSUUID *_Nullable requestIdentifier) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf finishWithResponse:nil
                                   error:A2JITHelperError(6, @"JIT helper 异常退出，请重试")];
        });
    }];

    // ② 请求载荷就是 userInfo 里的一段 JSON（与 appex 的 itemKey 一致）。
    NSExtensionItem *item = [NSExtensionItem new];
    item.userInfo = @{A2JITHelperRequestItemKey: requestData};
    [extension beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *_Nullable uuid) {
        dispatch_async(dispatch_get_main_queue(), ^{
            A2JITHelperSession *strongSelf = weakSelf;
            if (strongSelf == nil) return;
            if (uuid == nil) {
                [strongSelf finishWithResponse:nil
                                         error:A2JITHelperError(7, [NSString stringWithFormat:
                                              @"JIT helper（%@）没有启动起来；重装 Air2 并保留它的 app extensions，"
                                              @"或改用 StikDebug", strongSelf.identifier])];
                return;
            }
            // 这一行是「扩展真的起来了」的唯一现场判据：pid 就是 debugger 那一半的进程。
            int32_t helperPID = [strongSelf.extension pidForRequestIdentifier:uuid];
            strongSelf.pid = helperPID;
            strongSelf.requestID = uuid.UUIDString;
            if (helperPID > 0) {
                [A2JITHelperSpawnedPIDs() addObject:@(helperPID)];
            }
            NSLog(@"[A2JITHelper] %@: started %@ as pid %d (self pid %d)",
                  strongSelf.operation, strongSelf.identifier, (int)helperPID, (int)getpid());
            // ★[A2-APPEX] 判据行★：会话 ID + 进程 pid 一一对应，真机上 grep 这两样就能回答
            //   「installer 跑在哪个进程 / 之后的 JIT 又跑在哪个进程」。
            if ([strongSelf.operation isEqualToString:@"ping"]) {
                NSLog(@"[A2-APPEX] 新进程 pid=%d 会话=%@（kill 旧进程之后重新拉起，供 JIT 使用）",
                      (int)helperPID, strongSelf.requestID ?: @"(无)");
            } else {
                NSLog(@"[A2-APPEX] op=%@ 会话=%@ pid=%d", strongSelf.operation,
                      strongSelf.requestID ?: @"(无)", (int)helperPID);
            }
        });
    }];
}

- (void)finishWithResponse:(NSDictionary<NSString *, id> *)response error:(NSError *)error {
    void (^completion)(NSDictionary<NSString *, id> *, NSError *) = self.completion;
    if (completion == nil) return;   // 第一次结果为准（Henge JITBuiltIn.swift:173-175 同口径）
    self.completion = nil;
    // 先摘掉保活，再回调：回调里可能立刻发第二个请求。
    [A2JITHelperSessions() removeObjectIdenticalTo:self];
    if (response != nil) {
        NSLog(@"[A2JITHelper] %@: finished success=%@ message=%@", self.operation,
              response[A2JITHelperResponseSuccessKey], response[A2JITHelperResponseMessageKey]);
    } else {
        NSLog(@"[A2JITHelper] %@: %@", self.operation, error.localizedDescription ?: @"no answer");
    }
    completion(response, error);
}

@end

// ---------------------------------------------------------------------------
// 公开面
// ---------------------------------------------------------------------------
@implementation A2JITHelperBridge

+ (nullable NSString *)helperIdentifier {
    NSURL *plugins = NSBundle.mainBundle.builtInPlugInsURL;
    if (plugins == nil) return nil;
    NSURL *url = [plugins URLByAppendingPathComponent:A2JITHelperBundleName isDirectory:YES];
    // ★现取 appex 的 bundle id，不写死★：侧载器（SideStore/AltStore/Plume/Impactor）会给
    // 主 App 和 appex 一起加 team 后缀，写死的 id 在真机上必然找不到（Henge 同做法，
    // JITBuiltIn.swift:27-33 的注释写的就是这件事）。
    return [NSBundle bundleWithURL:url].bundleIdentifier;
}

+ (nullable NSString *)unavailableReason {
#if TARGET_OS_SIMULATOR
    return @"内建 JIT 只能在真机上用（模拟器没有 RemotePairing / DDI）";
#else
    if (@available(iOS 26.0, *)) {
        // 继续往下判
    } else {
        return @"内建 JIT 需要 iOS 26 或更高；更低版本请用 StikDebug";
    }
    // LiveContainer 里扩展起不来（Henge 同一判据，JITBuiltIn.swift:51-53）。
    if (getenv("LC_HOME_PATH") != NULL) {
        return @"内建 JIT 在 LiveContainer 里不可用；请用 StikDebug";
    }
    A2JITHelperLoadExtensionFramework();
    if (NSClassFromString(@"NSExtension") == nil) {
        return @"iOS 没有提供本扩展所需的 NSExtension API（iOS 26+ 才有）";
    }
    return nil;
#endif
}

+ (nullable NSData *)requestDataWithOperation:(A2JITHelperOperation)operation
                                   targetPID:(int32_t)targetPID
                                 pairingData:(NSData *)pairingData
                                scriptBase64:(NSString *)scriptBase64
                                     rsdPort:(NSNumber *)rsdPort
                                deviceAddress:(NSString *)deviceAddress
                                       error:(NSError *_Nullable *_Nullable)error {
    if (error) *error = nil;
    // operation 的 rawValue 就是 appex 那边 Codable 的 raw value，逐字一致（A2JITHelperMessages.swift）。
    NSString *name = nil;
    switch (operation) {
        case A2JITHelperOperationPrepare:
            name = @"prepare";
            if (pairingData.length == 0) {
                if (error) *error = A2JITHelperError(4, @"prepare 需要配对文件（pairingData 为空）");
                return nil;
            }
            break;
        case A2JITHelperOperationEnable:
            name = @"enable";
            if (targetPID <= 0) {
                if (error) *error = A2JITHelperError(4, @"enable 需要目标进程 pid");
                return nil;
            }
            if (pairingData.length == 0) {
                if (error) *error = A2JITHelperError(4, @"enable 需要配对文件（pairingData 为空）");
                return nil;
            }
            if (scriptBase64.length == 0) {
                if (error) *error = A2JITHelperError(4, @"enable 需要 JIT 脚本（scriptBase64 为空）");
                return nil;
            }
            break;
        case A2JITHelperOperationResetDDI:
            name = @"resetDDI";
            break;
        case A2JITHelperOperationPing:
            name = @"ping";     // 无参数：只用它「拉起一个干净进程」并取 pid
            break;
        case A2JITHelperOperationRunInstaller:
            // installer 的载荷字段多（jar/javaHome/gameHome/主类/程序参数/行数），
            // 由专用构造器 `+requestDataForInstallerJarPath:…` 负责；走错门就当场报错，
            // 不要在这里悄悄拼一个半截请求（那会让 appex 报「载荷不全」而不是这里报）。
            if (error) {
                *error = A2JITHelperError(4, @"runInstaller 请用 +requestDataForInstallerJarPath:… 构造");
            }
            return nil;
    }
    NSMutableDictionary *json = [NSMutableDictionary dictionary];
    json[@"operation"] = name;
    // 可选字段缺省就不写：Swift 侧是 `Int32?`/`Data?`/`String?`/`UInt16?`，缺键即 nil。
    if (operation == A2JITHelperOperationEnable) json[@"targetPID"] = @(targetPID);
    // ★Data → base64 字符串★：Swift 的 JSONEncoder 默认 dataEncodingStrategy = .base64，
    // 所以 ObjC 侧必须给同一个形状（原文 base64，无换行）。
    if (pairingData.length > 0) json[@"pairingData"] = [pairingData base64EncodedStringWithOptions:0];
    if (scriptBase64.length > 0) json[@"scriptBase64"] = scriptBase64;
    if (rsdPort != nil) json[@"rsdPort"] = rsdPort;
    // ★LocalDevVPN 回环地址★（默认 127.0.0.1）：Henge 也走这条，Bonjour 名字在 appex 里连不上。
    if (deviceAddress.length > 0) json[@"deviceAddress"] = deviceAddress;

    NSError *jsonError = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:json options:0 error:&jsonError];
    if (data == nil && error) {
        *error = A2JITHelperError(4, [NSString stringWithFormat:@"请求编不成 JSON：%@",
                                     jsonError.localizedDescription ?: @"未知"]);
    }
    return data;
}

#pragma mark - installer 请求 / 杀进程 / 重启

+ (nullable NSData *)requestDataForInstallerJarPath:(NSString *)installerJarPath
                                           javaHome:(NSString *)javaHome
                                           gameHome:(NSString *)gameHome
                                          mainClass:(NSString *)mainClass
                                        programArgs:(NSArray<NSString *> *)programArgs
                                          tailLines:(NSUInteger)tailLines
                                              error:(NSError *_Nullable *_Nullable)error {
    if (error) *error = nil;
    if (installerJarPath.length == 0 || javaHome.length == 0 ||
        gameHome.length == 0 || mainClass.length == 0) {
        if (error) {
            *error = A2JITHelperError(4, @"runInstaller 需要 installer jar / javaHome / gameHome / 主类");
        }
        return nil;
    }
    NSMutableDictionary *json = [NSMutableDictionary dictionary];
    json[@"operation"] = @"runInstaller";
    json[@"installerJarPath"] = installerJarPath;   // ★同时是 classpath★
    json[@"javaHome"] = javaHome;                   // appex 的 mainBundle 不是 Air2.app ⇒ 必须给绝对路径
    json[@"gameHome"] = gameHome;
    json[@"mainClass"] = mainClass;
    json[@"programArgs"] = programArgs ?: @[];      // 主类之后的参数（Forge：--installClient <gameHome>）
    json[@"tailLines"] = @(tailLines > 0 ? tailLines : 200);

    NSError *jsonError = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:json options:0 error:&jsonError];
    if (data == nil && error) {
        *error = A2JITHelperError(4, [NSString stringWithFormat:@"installer 请求编不成 JSON：%@",
                                     jsonError.localizedDescription ?: @"未知"]);
    }
    return data;
}

/// 对一个 helper pid 发 SIGKILL 并等它真死。返回「杀它之前它还活着吗」。
/// ★为什么要在主线程同步等★：后面的 ping 必须落在「旧进程确实没了」之后，
/// 否则新请求可能被同一个旧进程接走 ⇒ 日志里两个 pid 相同 = 铁律没做到。
/// 实测一次 kill 到进程消失是几十毫秒量级，`timeout` 只防极端情况。
static BOOL A2KillHelperPIDAndWait(int32_t pid, NSString *reason, NSTimeInterval timeout) {
    if (pid <= 0) return NO;
    if (kill((pid_t)pid, 0) != 0) {
        NSLog(@"[A2-APPEX] 旧进程 pid=%d 已不在（无需 kill）原因=%@", (int)pid, reason);
        return NO;
    }
    int rc = kill((pid_t)pid, SIGKILL);
    NSLog(@"[A2-APPEX] 结束旧进程 pid=%d kill=%d errno=%d 原因=%@",
          (int)pid, rc, rc == 0 ? 0 : errno, reason);

    NSDate *startedAt = [NSDate date];
    while (kill((pid_t)pid, 0) == 0 && -[startedAt timeIntervalSinceNow] < timeout) {
        usleep(20 * 1000);
    }
    NSTimeInterval spent = -[startedAt timeIntervalSinceNow] * 1000.0;
    if (kill((pid_t)pid, 0) == 0) {
        NSLog(@"[A2-APPEX] ★旧进程仍在 pid=%d（%.0fms 内没退出）★后续 ping 可能落在同一个进程上",
              (int)pid, spent);
    } else {
        NSLog(@"[A2-APPEX] 旧进程已退出 pid=%d 用时=%.0fms", (int)pid, spent);
    }
    return YES;
}

+ (void)killActiveHelperProcessesWithReason:(NSString *)reason {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self killActiveHelperProcessesWithReason:reason];
        });
        return;
    }
    NSArray<NSNumber *> *pids = [A2JITHelperSpawnedPIDs() copy];
    [A2JITHelperSpawnedPIDs() removeAllObjects];
    if (pids.count == 0) {
        NSLog(@"[A2-APPEX] 没有活着的 helper 进程可杀（原因=%@）", reason);
        return;
    }
    NSLog(@"[A2-APPEX] 开始结束 %lu 个 helper 进程（原因=%@）",
          (unsigned long)pids.count, reason);
    for (NSNumber *n in pids) {
        (void)A2KillHelperPIDAndWait(n.intValue, reason, 2.0);
    }
}

+ (void)recycleHelperWithReason:(NSString *)reason
                     completion:(void (^)(NSNumber *_Nullable, NSNumber *_Nullable,
                                          NSError *_Nullable))completion {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self recycleHelperWithReason:reason completion:completion];
        });
        return;
    }

    // ① 杀旧进程：installer 的 JVM 随进程一起销毁（★铁律第一句★）
    NSArray<NSNumber *> *oldPIDs = [A2JITHelperSpawnedPIDs() copy];
    [A2JITHelperSpawnedPIDs() removeAllObjects];
    NSNumber *oldPID = oldPIDs.lastObject;
    NSLog(@"[A2-APPEX] 重启 helper（原因=%@）旧进程=%@", reason,
          oldPIDs.count ? [oldPIDs componentsJoinedByString:@","] : @"(无)");
    for (NSNumber *n in oldPIDs) {
        (void)A2KillHelperPIDAndWait(n.intValue, reason, 2.0);
    }

    // ② 起一个干净进程：`ping` 只回 pid，不碰 JIT/DDI，能最快证明「新进程活着」（★铁律第二句★）
    NSError *buildError = nil;
    NSData *pingData = [self requestDataWithOperation:A2JITHelperOperationPing
                                            targetPID:0
                                          pairingData:nil
                                         scriptBase64:nil
                                              rsdPort:nil
                                        deviceAddress:nil
                                                error:&buildError];
    if (pingData.length == 0) {
        NSLog(@"[A2-APPEX] ★重启失败★ ping 请求编不出来：%@",
              buildError.localizedDescription ?: @"(未知)");
        if (completion) completion(oldPID, nil, buildError ?: A2JITHelperError(4, @"ping 请求编不出来"));
        return;
    }
    [self startWithRequestData:pingData
                    completion:^(NSDictionary<NSString *, id> *_Nullable response,
                                 NSError *_Nullable error) {
        NSNumber *newPID = [response[@"pid"] isKindOfClass:NSNumber.class] ? response[@"pid"] : nil;
        if (error != nil || response == nil) {
            NSLog(@"[A2-APPEX] ★重启失败★ 新进程没起来：%@",
                  error.localizedDescription ?: @"(无应答)");
        } else if (oldPID != nil && newPID != nil && oldPID.intValue == newPID.intValue) {
            // ★这条是「重启其实没生效」的显式警报★：两个会话落到同一个 pid 上。
            NSLog(@"[A2-APPEX] ★重启未生效★ 新旧 pid 相同=%d（旧进程没杀掉）", (int)newPID.intValue);
        } else {
            NSLog(@"[A2-APPEX] 重启完成 old=%@ new=%@（JIT 将来用的就是这个进程）",
                  oldPID.stringValue ?: @"(无)", newPID.stringValue ?: @"(未回 pid)");
        }
        if (completion) completion(oldPID, newPID, error);
    }];
}

+ (BOOL)startWithRequestData:(NSData *)requestData
                  completion:(void (^)(NSDictionary<NSString *, id> *_Nullable response,
                                       NSError *_Nullable error))completion {
    if (requestData.length == 0 || completion == nil) return NO;
    // 拉起 / 挂块 / begin 都在主线程做（Henge 用 @MainActor 表达；块回来也统一回主线程）。
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            (void)[self startWithRequestData:requestData completion:completion];
        });
        return YES;   // 已受理；失败原因一律走 completion
    }

    // 请求先自检：既拦住垃圾载荷，也拿到 operation 当日志标签（与 appex 的 operation 字段同名）。
    NSString *operation = nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:requestData options:0 error:NULL];
    if ([parsed isKindOfClass:NSDictionary.class]) {
        id op = ((NSDictionary *)parsed)[@"operation"];
        if ([op isKindOfClass:NSString.class]) operation = op;
    }
    if (operation.length == 0) {
        completion(nil, A2JITHelperError(4, @"请求不是带 operation 的 JSON"));
        return NO;
    }

    NSString *why = [self unavailableReason];
    if (why.length > 0) {
        completion(nil, A2JITHelperError(1, why));
        return NO;
    }
    NSString *identifier = [self helperIdentifier];
    if (identifier.length == 0) {
        completion(nil, A2JITHelperError(2, @"包内缺少 JIT helper（PlugIns/Air2JITHelper.appex）；"
                                            @"重装 Air2 并保留它的 app extensions"));
        return NO;
    }
    Class extensionClass = NSClassFromString(@"NSExtension");
    if (extensionClass == Nil) {
        completion(nil, A2JITHelperError(3, @"iOS 没有提供 JIT helper 所需的扩展 API"));
        return NO;
    }
    NSError *lookupError = nil;
    id found = [(id<A2JITNSExtensionClass>)extensionClass extensionWithIdentifier:identifier
                                                                          error:&lookupError];
    if (found == nil) {
        completion(nil, A2JITHelperError(2, [NSString stringWithFormat:
            @"找不到 JIT helper（%@）：%@；重装 Air2", identifier,
            lookupError.localizedDescription ?: @"无原因"]));
        return NO;
    }

    A2JITHelperSession *session =
        [[A2JITHelperSession alloc] initWithExtension:found
                                          identifier:identifier
                                           operation:operation
                                          completion:completion];
    [A2JITHelperSessions() addObject:session];
    [session beginWithRequestData:requestData];
    return YES;
}

+ (nullable NSDictionary<NSString *, id> *)responseFromPayload:(NSData *)payload
                                                         error:(NSError *_Nullable *_Nullable)error {
    if (error) *error = nil;
    if (payload.length == 0) {
        if (error) *error = A2JITHelperError(8, @"JIT helper 结束了但没有带回应答");
        return nil;
    }
    id parsed = [NSJSONSerialization JSONObjectWithData:payload options:0 error:NULL];
    if (![parsed isKindOfClass:NSDictionary.class]) {
        if (error) *error = A2JITHelperError(8, @"JIT helper 的应答不是 JSON 对象");
        return nil;
    }
    NSDictionary<NSString *, id> *json = parsed;
    // success/message 是协议里必有的两个字段（A2JITHelperMessages.swift 的 Response），
    // 缺了就是版本不匹配 / 截断 ⇒ 当失败，不要静默当成成功。
    if (![json[A2JITHelperResponseSuccessKey] isKindOfClass:NSNumber.class] ||
        ![json[A2JITHelperResponseCodeKey] isKindOfClass:NSNumber.class]) {
        if (error) *error = A2JITHelperError(8, @"JIT helper 的应答缺 success/code 字段");
        return nil;
    }
    // ★码 → 文本★（appex 不再回任意字符串：真机 ips 显示编码错误链里的 String 会崩）
    NSInteger code = [json[A2JITHelperResponseCodeKey] integerValue];
    NSString *text = nil;
    switch (code) {
        case 0:  text = @"开发者镜像缓存已重置"; break;
        case 1:  text = @"扩展没收到请求（IPC 版本不匹配）"; break;
        case 10: text = @"LocalDevVPN 可达，开发者镜像已就绪"; break;
        case 11: text = @"LocalDevVPN 不可达（请确认已连接）"; break;
        case 12: text = @"开发者镜像准备失败"; break;
        case 13: text = @"引擎返回未知的准备状态"; break;
        case 20: text = @"JIT 已开启（调试器已脱离）"; break;
        case 30: text = @"扩展执行失败（见 appex 日志）"; break;
        // ---- 40~49：runInstaller ----
        case 40: text = @"安装器已在 helper 进程内跑完（返回码见 rc）"; break;
        case 41: text = @"helper 预检失败（安装包读不到 / 游戏目录不可写 / 载荷不全）"; break;
        case 42: text = @"helper 进程里 JLI 不可用（libjli 缺失或打不开）"; break;
        // ---- 50：重启探针 ----
        case 50: text = @"新的 helper 进程已就绪"; break;
        default: text = [NSString stringWithFormat:@"未知结果码 %ld", (long)code]; break;
    }
    NSMutableDictionary *out = [json mutableCopy];
    out[A2JITHelperResponseMessageKey] = text;
    return out;
}

@end
