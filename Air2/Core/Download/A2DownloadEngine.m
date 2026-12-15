//
//  A2DownloadEngine.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  This program is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
//  This program is distributed in the hope that it will be useful,
//  but WITHOUT ANY WARRANTY; without even the implied warranty of
//  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
//  GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License
//  along with this program. If not, see <https://www.gnu.org/licenses/gpl-3.0.txt>.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//
//  统一下载客户端。
//
//  设计同时参考两家 iOS/Android 上的成熟实现：
//    · Amethyst-iOS 的 PLDownloadClient（Air 1，iOS 落地经验）
//    · ZalithLauncher2 的 Fetcher / DownloadStats / FileDownloader
//
//  关键机制（来自 ZL2 的 Fetcher.ResumeContext）：
//    断点续传必须严格校验，接受「看起来差不多」会静默损坏文件：
//      · 必须 206（200 说明服务端忽略了 Range）
//      · Content-Encoding 必须是 identity（压缩传输时 Range 语义错乱）
//      · 长度要对得上：contentLength == bodyLength + 已收字节
//      · 优先用 strong ETag（W/ 开头的弱 ETag 不可靠），否则校验 URL + Last-Modified
//      · Content-Range 的 start/end/total 逐字段精确匹配
//      · 请求带 If-Range，服务端不匹配就返回 200 全量，我们据此回退重下
//
//  测速（来自 ZL2 的 DownloadStats）：
//    逐秒采样、不平滑不外推 —— 报出来的数字永远对应真实的落盘流量。
//    平滑会让数字好看但不真实，这是取舍。
//

#import "A2DownloadEngine.h"
#import "A2Logger.h"
#import "A2Log.h"
#import <CommonCrypto/CommonDigest.h>
#import <zlib.h>

NSString *const A2DownloadErrorDomain = @"A2DownloadError";
NSString *const A2DownloadUnderlyingErrorsKey = @"A2DownloadUnderlyingErrors";

/// 单候选的重试退避（秒）
static const NSTimeInterval kBackoffSeconds[] = {1.0, 2.0, 4.0};
static const NSInteger kBackoffCount = 3;
/// 缓冲写盘阈值：攒够这么多字节写一次，减少磁盘操作
static const NSUInteger kWriteBufferSize = 256 * 1024;
/// 半成品文件后缀
static NSString *const kPartSuffix = @".part";
/// Retry-After 封顶：服务端可能给 3600，装包不能干等一小时（超了就按封顶值重试）
static const NSTimeInterval kMaxRetryAfterSeconds = 30.0;
/// 限流降并发后，连续多少次成功把上限 +1（逐步恢复，不一次弹回）
static const NSInteger kGateRecoverAfterSuccesses = 4;

@class A2FileFetcher;

#pragma mark - 引擎私有接口（fetcher 用）

/// fetcher 只持 task，session 归引擎。这些方法定义在引擎实现里。
@interface A2DownloadEngine (Private)
- (NSURLSession *)sharedSession;
- (void)attachFetcher:(A2FileFetcher *)fetcher toTask:(NSURLSessionDataTask *)task;
- (void)detachTask:(nullable NSURLSessionTask *)task;
- (void)fetcherDidFinish:(A2FileFetcher *)fetcher;
@end

#pragma mark - 全局并发闸门

/// 进程级并发闸门。
///
/// 会话复用之后每个文件不再各建一条 NSURLSession，连接池/TLS 会话只建一次；
/// 但服务端限流是「按 IP / 按账号」的进程级事实，所以还需要一个进程级闸门：
///   · 收到 429 / 503 ⇒ 立刻把并发上限砍半（已在飞的不动，新请求排队）
///   · 之后每连续 4 次成功 ⇒ 上限 +1，逐步恢复到基线
/// 基线取偏好键 A2DownloadConcurrency（与 installer 的批量窗口同一个键，缺省 32）。
@interface A2DownloadGate : NSObject
+ (instancetype)sharedGate;
/// 取一个并发槽位：有空位立即回调，否则 FIFO 排队（回调在闸门串行队列上）
- (void)acquireSlot:(dispatch_block_t)ready;
/// 归还槽位（与 acquireSlot 严格成对；调用方自己保证不重复归还）
- (void)releaseSlot;
/// 429/503：降并发 + 记录冷却时间（秒，0 表示按退避重试）
- (void)throttledFor:(NSTimeInterval)retryAfter reason:(NSString *)reason;
/// 一次成功：累计成功数，够数就恢复一档并发
- (void)noteSuccess;
- (NSInteger)currentLimit;
- (void)reloadBaseLimit;
@end

@implementation A2DownloadGate {
    dispatch_queue_t _q;
    NSInteger _limit;       ///< 当前允许并发
    NSInteger _baseLimit;   ///< 基线（恢复目标）
    NSInteger _inFlight;
    NSInteger _successStreak;
    NSMutableArray<dispatch_block_t> *_waiters;
    BOOL _loggedQueueing;
    NSTimeInterval _lastThrottleTime;
}

void A2DownloadConcurrencyMigrateDefaults(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *flag = @"A2DownloadConcurrencyLanes20261214";
    if ([d boolForKey:flag]) return;
    [d setInteger:32 forKey:@"A2DownloadConcurrency"];
    [d setBool:YES forKey:flag];
    [A2Log log:@"[A2-DL] 并发默认迁移：旧值 -> 32（≥256KB 文件仍限 8 条，小文件吃延迟）"];
}

/// 基线并发：与 installer 的 A2DownloadConcurrency 同键，避免两处各说一套
static NSInteger A2DownloadBaseLimit(void) {
    A2DownloadConcurrencyMigrateDefaults();
    NSInteger v = [NSUserDefaults.standardUserDefaults integerForKey:@"A2DownloadConcurrency"];
    if (v <= 0) v = 32;
    return MAX(1, MIN(64, v));
}

+ (instancetype)sharedGate {
    static A2DownloadGate *shared = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[A2DownloadGate alloc] init]; });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _q = dispatch_queue_create("dev.airdevs.air2.download.gate", DISPATCH_QUEUE_SERIAL);
    _baseLimit = _limit = A2DownloadBaseLimit();
    _waiters = [NSMutableArray array];
    return self;
}

- (void)acquireSlot:(dispatch_block_t)ready {
    if (!ready) return;
    dispatch_async(_q, ^{
        if (self->_inFlight < self->_limit) {
            self->_inFlight++;
            ready();
            return;
        }
        [self->_waiters addObject:[ready copy]];
        if (!self->_loggedQueueing) {
            self->_loggedQueueing = YES;
            [A2Log log:@"[A2-DL] 并发闸门排队：limit=%ld inFlight=%ld 等待=%lu（429/503 后降并发生效）",
                  (long)self->_limit, (long)self->_inFlight, (unsigned long)self->_waiters.count];
        }
    });
}

- (void)releaseSlot {
    dispatch_async(_q, ^{
        if (self->_inFlight > 0) self->_inFlight--;
        [self pumpLocked];
    });
}

/// 只在 _q 上调用
- (void)pumpLocked {
    while (self->_waiters.count > 0 && self->_inFlight < self->_limit) {
        dispatch_block_t blk = self->_waiters.firstObject;
        [self->_waiters removeObjectAtIndex:0];
        self->_inFlight++;
        blk();
    }
    if (self->_waiters.count == 0) self->_loggedQueueing = NO;
}

- (void)throttledFor:(NSTimeInterval)retryAfter reason:(NSString *)reason {
    dispatch_async(_q, ^{
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        // 一波并发请求会同时收到很多 429；只在冷却窗口里处理一次，
        // 否则 64 -> 32 -> 16 -> 8 -> 4 -> 2 -> 1 会在毫秒内把所有下载掐死。
        if (now - self->_lastThrottleTime < 8.0) return;
        self->_lastThrottleTime = now;

        NSInteger previous = self->_limit;
        NSInteger next = MAX(8, previous / 2);
        if (next >= previous) return;   // 已经到下限，不再继续降
        self->_limit = next;
        self->_successStreak = 0;
        [A2Log log:@"[A2-DL] 限流降并发 %ld -> %ld retryAfter=%.0fs reason=%@",
              (long)previous, (long)self->_limit,
              retryAfter < 0 ? 0 : retryAfter, reason ?: @"(未知)"];
    });
}

- (void)noteSuccess {
    dispatch_async(_q, ^{
        if (self->_limit >= self->_baseLimit) return;
        self->_successStreak++;
        if (self->_successStreak < kGateRecoverAfterSuccesses) return;
        self->_successStreak = 0;
        self->_limit++;
        [A2Log log:@"[A2-DL] 并发恢复 %ld/%ld", (long)self->_limit, (long)self->_baseLimit];
        [self pumpLocked];
    });
}

- (void)reloadBaseLimit {
    dispatch_async(_q, ^{
        self->_baseLimit = A2DownloadBaseLimit();
        self->_limit = self->_baseLimit;
        self->_successStreak = 0;
        self->_loggedQueueing = NO;
        [A2Log log:@"[A2-DL] 并发配置刷新 -> limit=%ld", (long)self->_limit];
        [self pumpLocked];
    });
}

- (NSInteger)currentLimit {
    __block NSInteger v = 0;
    dispatch_sync(_q, ^{ v = self->_limit; });
    return v;
}

@end


#pragma mark - 请求

@implementation A2DownloadRequest
- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _rangeStart = -1;
    _rangeEnd = -1;
    return self;
}
@end

#pragma mark - 操作句柄

@interface A2DownloadOperation ()
@property (nonatomic, assign) A2DownloadState state;
@property (nonatomic, strong) A2DownloadRequest *request;
@property (nonatomic, copy) NSString *resumeKey;
@property (nonatomic, weak, nullable) id owner;
@end

@implementation A2DownloadOperation
- (instancetype)init NS_UNAVAILABLE { return nil; }
+ (instancetype)new NS_UNAVAILABLE { return nil; }

- (instancetype)initInternalWithRequest:(A2DownloadRequest *)request key:(NSString *)key {
    self = [super init];
    if (!self) return nil;
    _request = request;
    _resumeKey = [key copy];
    _state = A2DownloadStateRunning;
    return self;
}
@end

#pragma mark - 单个下载任务

@interface A2FileFetcher : NSObject <NSURLSessionDataDelegate>

@property (nonatomic, strong) A2DownloadRequest *request;
@property (nonatomic, weak, nullable) A2DownloadOperation *operation;
@property (nonatomic, copy, nullable) A2DownloadProgressHandler progressHandler;
@property (nonatomic, copy, nullable) A2DownloadSpeedHandler speedHandler;
@property (nonatomic, copy, nullable) A2DownloadCompletion completion;

// 状态
@property (nonatomic, assign) NSInteger candidateIndex;
@property (nonatomic, assign) NSInteger retryCount;
@property (nonatomic, assign) BOOL finished;
@property (nonatomic, copy, nullable) NSMutableArray<NSError *> *candidateErrors;

// 断点续传校验信息（对应 ZL2 的 ResumeContext）
@property (nonatomic, assign) int64_t contentLength;
@property (nonatomic, assign) int64_t receivedBytes;
@property (nonatomic, copy, nullable) NSString *strongETag;
@property (nonatomic, copy, nullable) NSString *lastModified;
@property (nonatomic, copy, nullable) NSURL *resolvedURL;

// 写入
@property (nonatomic, strong, nullable) NSFileHandle *fileHandle;
@property (nonatomic, strong) NSMutableData *writeBuffer;

// 测速：逐秒采样
@property (nonatomic, strong) NSTimer *speedTimer;
@property (nonatomic, assign) int64_t bytesSinceLastTick;
@property (nonatomic, assign) int64_t lastReportedTotal;

@property (nonatomic, strong, nullable) NSURLSessionDataTask *currentTask;
/// currentTask 是否正握着一个并发闸门的槽位（槽位跟 task 走，必须成对归还）
@property (nonatomic, assign) BOOL currentTaskHoldsSlot;
/// 共享 session 的持有者（fetcher 自己不再建 session）
@property (nonatomic, weak, nullable) A2DownloadEngine *engine;
@property (nonatomic, strong) dispatch_queue_t queue;

@end

@implementation A2FileFetcher

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _queue = dispatch_queue_create("dev.airdevs.air2.download.fetcher", DISPATCH_QUEUE_SERIAL);
    _writeBuffer = [NSMutableData data];
    _candidateErrors = [NSMutableArray array];
    return self;
}

#pragma mark 启动

- (void)start {
    dispatch_async(self.queue, ^{
        // 1. 先检查目标文件是否已经完好（增量下载，零流量）
        if ([self isExistingFileValid]) {
            A2DownloadRequest *req = self.request;
            if (self.progressHandler && req.expectedSize > 0) {
                self.progressHandler(req.expectedSize, req.expectedSize);
            }
            [self finishSuccess];
            return;
        }
        [self startCurrentCandidate];
    });
}

/// 已存在的文件是否可用 —— SHA1 匹配或 zip 结构完好
- (BOOL)isExistingFileValid {
    NSString *path = self.request.destinationPath;
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return NO;

    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
    if (size == 0) return NO;

    // 有期望大小且不一致，直接判无效
    if (self.request.expectedSize > 0 && (int64_t)size != self.request.expectedSize) return NO;

    if (self.request.expectedSHA256.length > 0) {
        return [[self sha256OfFile:path] caseInsensitiveCompare:self.request.expectedSHA256] == NSOrderedSame;
    }
    if (self.request.expectedSHA1.length > 0) {
        return [[self sha1OfFile:path] caseInsensitiveCompare:self.request.expectedSHA1] == NSOrderedSame;
    }

    if (self.request.allowZipFallbackCheck) {
        NSString *ext = path.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"zip"] || [ext isEqualToString:@"jar"]) {
            return [self hasValidZipEOCD:path];
        }
    }

    // 没有校验方式时不认为已存在文件可用 —— 宁可重下也不冒损坏风险
    return NO;
}

- (void)startCurrentCandidate {
    if (self.finished) return;
    if (self.candidateIndex >= (NSInteger)self.request.candidateURLs.count) {
        [self finishAllCandidatesExhausted];
        return;
    }

    // 每次发起（含重试/换源）前先把上一条 task 摘干净：
    // 旧 task 取消 + 从 task→fetcher 映射里移除 + 归还闸门槽位，
    // 这样它迟到的 delegate 回调不会再串到这一次 attempt 上。
    [self detachCurrentTask];

    NSURL *url = self.request.candidateURLs[self.candidateIndex];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 60;
    [req setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    [req setValue:@"Air2/0.1 (iOS)" forHTTPHeaderField:@"User-Agent"];

    // 分段请求：Range 从 rangeStart + 已收字节 开始；rangeEnd < 0 表示到文件尾。
    if (self.request.rangeStart >= 0) {
        int64_t start = self.request.rangeStart + self.receivedBytes;
        NSString *range = (self.request.rangeEnd >= 0)
            ? [NSString stringWithFormat:@"bytes=%lld-%lld", start, self.request.rangeEnd]
            : [NSString stringWithFormat:@"bytes=%lld-", start];
        [req setValue:range forHTTPHeaderField:@"Range"];
        if (self.ifRangeValidator) {
            [req setValue:self.ifRangeValidator forHTTPHeaderField:@"If-Range"];
        }
    } else if (self.receivedBytes > 0 && self.ifRangeValidator) {
        // 有断点则带 If-Range，服务端不匹配会返回 200（我们就从 0 重下）
        [req setValue:self.ifRangeValidator forHTTPHeaderField:@"If-Range"];
        NSString *range = [NSString stringWithFormat:@"bytes=%lld-", self.receivedBytes];
        [req setValue:range forHTTPHeaderField:@"Range"];
    }

    // ★会话复用★ 全部文件共一条 session（引擎持有），这里只拿 task。
    //   以前每个 fetcher 每次尝试都 sessionWithConfiguration → 64 个文件 64 次
    //   TCP+TLS 握手，连接池/HTTP2 复用全废。现在只有会话缓存与多路复用。
    A2DownloadEngine *engine = self.engine ?: [A2DownloadEngine sharedClient];
    NSURLSession *session = [engine sharedSession];

    // 并发闸门：429/503 之后上限被砍半，这里自然排队；正常时与批量窗口同量级（不额外限流）
    __weak typeof(self) weakSelf = self;
    [[A2DownloadGate sharedGate] acquireSlot:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { [[A2DownloadGate sharedGate] releaseSlot]; return; }
        dispatch_async(self.queue, ^{
            if (self.finished || self.currentTask != nil) {
                [[A2DownloadGate sharedGate] releaseSlot];
                return;
            }
            NSURLSessionDataTask *task = [session dataTaskWithRequest:req];
            if (!task) {
                [[A2DownloadGate sharedGate] releaseSlot];
                [self handleCandidateFailure:[self errorWithCode:A2DownloadErrorInvalidParameter
                                                         message:@"请求无法构造"]];
                return;
            }
            self.currentTask = task;
            self.currentTaskHoldsSlot = YES;
            [engine attachFetcher:self toTask:task];
            [task resume];
        });
    }];
}


/// If-Range 的取值：优先 strong ETag，否则 Last-Modified
- (NSString *)ifRangeValidator {
    if (self.strongETag.length > 0) return self.strongETag;
    if (self.lastModified.length > 0) return self.lastModified;
    return nil;
}

#pragma mark 响应处理

/// 由引擎的 session delegate 转发进来（引擎按 task 找到本 fetcher）
- (void)handleResponse:(NSURLResponse *)response
               forTask:(NSURLSessionDataTask *)dataTask
     completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {

    NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class]
        ? (NSHTTPURLResponse *)response : nil;
    NSInteger code = http ? http.statusCode : 0;

    if (code < 200 || code >= 300) {
        completionHandler(NSURLSessionResponseCancel);
        // ★状态分类★ 不再一律当“网络抖动”重试 —— 见 classifyHTTPStatus
        [self classifyHTTPStatus:code headers:http.allHeaderFields];
        return;
    }

    // 分段请求：服务端返回 200 = 不支持 Range，直接判该候选失败（分段器会回退单连接）。
    if (self.request.rangeStart >= 0 && code == 200) {
        completionHandler(NSURLSessionResponseCancel);
        [self failCurrentCandidateWith:[self errorWithCode:A2DownloadErrorNetworkFailure
                                                   message:@"服务端不支持 Range"]
                                   hard:YES minDelay:0];
        return;
    }

    // 分段请求的 206：校验 Content-Range 的起止，不走整文件断点校验。
    if (self.request.rangeStart >= 0 && code == 206) {
        if (![self validateRangeResponse:http]) {
            completionHandler(NSURLSessionResponseCancel);
            [self failCurrentCandidateWith:[self errorWithCode:A2DownloadErrorNetworkFailure
                                                       message:@"Content-Range 与分段请求不匹配"]
                                       hard:YES minDelay:0];
            return;
        }
        [self captureResumeInfoFromResponse:http];
    } else if (code == 206 && self.receivedBytes > 0) {
        // ---- 断点续传的严格校验（对应 ZL2 的 ResumeContext.canResume）----
        if (![self validateResumeResponse:http]) {
            // 校验不过 → 丢弃断点，从头下
            dispatch_async(self.queue, ^{
                [self discardPartialDownload];
                completionHandler(NSURLSessionResponseCancel);
                [self restartCurrentCandidateFromScratch];
            });
            return;
        }
    } else if (code == 200) {
        // 200：服务端返回全量。若本地有半成品，说明服务端不支持续传或内容已变
        if (self.receivedBytes > 0) {
            dispatch_async(self.queue, ^{
                // 上报负增量，让调用方的累计值回退到真实进度
                if (self.progressHandler) self.progressHandler(-self.receivedBytes, -1);
                [self discardPartialDownload];
            });
        }
        [self captureResumeInfoFromResponse:http];
        self.contentLength = http.expectedContentLength;
    } else if (code == 206) {
        [self captureResumeInfoFromResponse:http];
    }

    // 首次收到响应时开测速
    dispatch_async(self.queue, ^{
        if (self.speedHandler && !self.speedTimer) [self startSpeedTimer];
    });

    completionHandler(NSURLSessionResponseAllow);
}

/// ★HTTP 状态分类（本单三改之一）★
///   以前所有非 2xx 都走 handleCandidateFailure（指数退避重试 3 次再换源）——
///   对 403/404 这种“源本身没有这个文件”的情况，重试只是把同一个 4xx 再打三遍，
///   还会在批量里把每个文件都拖慢 7 秒。
///
///   现在的分类：
///     · 4xx（除 408/429）⇒ 该源对本文件不可用：不重试，立刻换下一个候选
///     · 429 / 503      ⇒ 服务端限流/过载：读 Retry-After，全局并发砍半，按冷却时间再试
///     · 其余 5xx / 408 ⇒ 按原退避（1s/2s/4s）重试
- (void)classifyHTTPStatus:(NSInteger)code headers:(NSDictionary *)headers {
    // 状态分类与后续状态机推进都放到 fetcher 串行队列（delegate 回调在 session 的队列上）
    dispatch_async(self.queue, ^{
        if (self.finished) return;
        NSString *msg = [NSString stringWithFormat:@"HTTP %ld", (long)code];
        NSError *err = [self errorWithCode:A2DownloadErrorNetworkFailure message:msg];

        BOOL rateLimited = (code == 429 || code == 503);
        BOOL hardClientError = (code >= 400 && code < 500 && code != 408 && code != 429);

        if (rateLimited) {
            NSString *host = self.currentTask.currentRequest.URL.host ?: self.resolvedURL.host ?: @"";
            BOOL mirrorHost = [host containsString:@"bangbang93"] || [host containsString:@"mcimirror"];
            if (mirrorHost) {
                // 镜像 429 只换源，不动全局闸门；否则官方源和其他任务会被一起拖慢。
                [A2Log log:@"[A2-DL] 镜像限流 %@ host=%@，直接回官方源", msg, host];
                [self failCurrentCandidateWith:err hard:YES minDelay:0];
                return;
            }
            NSTimeInterval retryAfter = [self retryAfterFromHeaders:headers];
            [[A2DownloadGate sharedGate] throttledFor:retryAfter reason:msg];
            [A2Log log:@"[A2-DL] 限流 %@ retryAfter=%.0fs 全局并发上限=%ld（冷却后重试）",
                  msg, retryAfter, (long)[[A2DownloadGate sharedGate] currentLimit]];
            [self failCurrentCandidateWith:err hard:NO minDelay:retryAfter];
            return;
        }

        if (hardClientError) {
            [A2Log log:@"[A2-DL] 源不可用 %@ （4xx 不重试，直接换源）", msg];
            [self failCurrentCandidateWith:err hard:YES minDelay:0];
            return;
        }

        [self failCurrentCandidateWith:err hard:NO minDelay:0];
    });
}

/// Retry-After 既可能是秒数，也可能是 HTTP 日期；解析不出来就返回 0（用退避）
- (NSTimeInterval)retryAfterFromHeaders:(NSDictionary *)headers {
    NSString *raw = headers[@"Retry-After"];
    if (raw.length == 0) return 0;

    NSTimeInterval seconds = raw.doubleValue;
    if (seconds > 0) return MIN(seconds, kMaxRetryAfterSeconds);

    // ★每条下载有自己的 fetcher 队列★：NSDateFormatter 不是线程安全的，
    // 不能用一个 static 实例跨队列解析 Retry-After。
    NSDateFormatter *fmt = [NSDateFormatter new];
    fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    fmt.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"GMT"];
    fmt.dateFormat = @"EEE, dd MMM yyyy HH:mm:ss zzz";
    NSDate *date = [fmt dateFromString:raw];
    if (!date) return 0;
    NSTimeInterval delta = date.timeIntervalSinceNow;
    if (delta <= 0) return 0;
    return MIN(delta, kMaxRetryAfterSeconds);
}

/// 校验分段请求的 206 响应：Content-Range 必须精确覆盖请求的区间。
- (BOOL)validateRangeResponse:(NSHTTPURLResponse *)http {
    NSString *encoding = http.allHeaderFields[@"Content-Encoding"];
    if (encoding.length > 0 && ![encoding.lowercaseString isEqualToString:@"identity"]) return NO;

    int64_t bodyLength = http.expectedContentLength;
    NSString *contentRange = http.allHeaderFields[@"Content-Range"];
    if (contentRange.length == 0) return NO;
    NSArray<NSNumber *> *parsed = [self parseContentRange:contentRange];
    if (parsed.count != 3) return NO;

    int64_t start = parsed[0].longLongValue;
    int64_t end = parsed[1].longLongValue;
    int64_t total = parsed[2].longLongValue;
    int64_t expectedStart = self.request.rangeStart + self.receivedBytes;
    if (start != expectedStart) return NO;
    if (self.request.rangeEnd >= 0 && end != self.request.rangeEnd) return NO;
    if (end < start) return NO;
    if (total <= 0) return NO;
    if (bodyLength >= 0 && bodyLength != (end - start + 1)) return NO;
    return YES;
}

/// 校验 206 响应是否真的对得上我们的断点
- (BOOL)validateResumeResponse:(NSHTTPURLResponse *)http {
    // 压缩传输时 Range 语义错乱，不接受
    NSString *encoding = http.allHeaderFields[@"Content-Encoding"];
    if (encoding.length > 0 && ![encoding.lowercaseString isEqualToString:@"identity"]) {
        return NO;
    }

    // 长度必须对得上
    int64_t bodyLength = http.expectedContentLength;
    if (self.contentLength != bodyLength + self.receivedBytes) return NO;

    // 校验器：优先 strong ETag
    if (self.strongETag.length > 0) {
        NSString *etag = http.allHeaderFields[@"ETag"];
        if (![self.strongETag isEqualToString:etag]) return NO;
    } else {
        NSURL *respURL = http.URL;
        if (![respURL.absoluteString isEqualToString:self.resolvedURL.absoluteString]) return NO;
        NSString *lm = http.allHeaderFields[@"Last-Modified"];
        if (![self.lastModified isEqualToString:lm ?: @""]) return NO;
    }

    // Content-Range 逐字段精确匹配
    NSString *contentRange = http.allHeaderFields[@"Content-Range"];
    if (contentRange.length == 0) return NO;

    NSArray<NSNumber *> *parsed = [self parseContentRange:contentRange];
    if (parsed.count != 3) return NO;

    int64_t start = parsed[0].longLongValue;
    int64_t end = parsed[1].longLongValue;
    int64_t total = parsed[2].longLongValue;

    if (start != self.receivedBytes) return NO;
    if (end < start) return NO;
    if (total != self.contentLength) return NO;
    if (end - start + 1 != bodyLength) return NO;

    return YES;
}

/// 解析 "bytes 0-499/1000"
- (NSArray<NSNumber *> *)parseContentRange:(NSString *)range {
    if (![range hasPrefix:@"bytes "]) return nil;
    NSString *body = [range substringFromIndex:6];
    NSArray<NSString *> *parts = [body componentsSeparatedByString:@"/"];
    if (parts.count != 2) return nil;

    NSArray<NSString *> *se = [parts[0] componentsSeparatedByString:@"-"];
    if (se.count != 2) return nil;

    NSNumber *start = @(se[0].longLongValue);
    NSNumber *end = @(se[1].longLongValue);
    NSNumber *total = @(parts[1].longLongValue);
    return @[start, end, total];
}

/// 从 200 响应里记录续传所需的校验信息
- (void)captureResumeInfoFromResponse:(NSHTTPURLResponse *)http {
    self.contentLength = http.expectedContentLength;
    self.resolvedURL = http.URL;

    NSString *acceptRanges = http.allHeaderFields[@"Accept-Ranges"];
    BOOL supportsRange = [acceptRanges.lowercaseString isEqualToString:@"bytes"];

    NSString *etag = http.allHeaderFields[@"ETag"];
    // 弱 ETag（W/ 开头）不做续传依据 —— 它允许内容有微妙差异
    if (etag.length > 0 && ![etag hasPrefix:@"W/"] && ![etag hasPrefix:@"w/"]) {
        self.strongETag = etag;
    } else {
        self.strongETag = nil;
    }
    self.lastModified = http.allHeaderFields[@"Last-Modified"];

    // 服务端不支持 Range 时清掉校验器，后续不做续传尝试
    if (!supportsRange) {
        self.strongETag = nil;
        self.lastModified = nil;
    }
}

#pragma mark 数据接收

- (void)handleData:(NSData *)data forTask:(NSURLSessionDataTask *)dataTask {

    if (data.length == 0) return;

    dispatch_async(self.queue, ^{
        // 迟到的旧 task 数据不写盘（换源/重试后 currentTask 已经换了）
        if (self.finished || (dataTask != self.currentTask)) return;

        if (self.request.maxBytes > 0 &&
            (unsigned long long)(self.receivedBytes + (int64_t)data.length) > self.request.maxBytes) {
            [self closeFileHandle];
            [self discardPartialDownload];
            NSError *err = [self errorWithCode:A2DownloadErrorChecksumMismatch
                                       message:@"超过 maxBytes 上限"];
            [self handleCandidateFailure:err];
            return;
        }

        [self ensureFileHandleOpen];

        [self.writeBuffer appendData:data];
        if (self.writeBuffer.length >= kWriteBufferSize && ![self flushBuffer]) {
            [self discardPartialDownload];
            // 半成品已删，续传偏移也必须归零；否则下一次 Range 会从旧偏移开始，
            // 对着一份空文件续写 ⇒ 文件结构损坏。
            if (self.receivedBytes > 0 && self.progressHandler) {
                self.progressHandler(-self.receivedBytes, -1);
            }
            self.receivedBytes = 0;
            self.contentLength = 0;
            self.strongETag = nil;
            self.lastModified = nil;
            [self handleCandidateFailure:[self errorWithCode:A2DownloadErrorFileWriteFailure
                                                     message:@"写下载文件失败（磁盘满 / 权限）"]];
            return;
        }

        self.receivedBytes += (int64_t)data.length;
        self.bytesSinceLastTick += (int64_t)data.length;

        // 进度回调：正增量
        if (self.progressHandler) {
            self.progressHandler((int64_t)data.length,
                                 self.contentLength > 0 ? self.contentLength : self.request.expectedSize);
        }
    });
}

- (void)ensureFileHandleOpen {
    if (self.fileHandle) return;
    NSString *partPath = [self partFilePath];
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:[partPath stringByDeletingLastPathComponent]
  withIntermediateDirectories:YES attributes:nil error:nil];
    if (![fm fileExistsAtPath:partPath]) {
        [fm createFileAtPath:partPath contents:nil attributes:nil];
    }
    self.fileHandle = [NSFileHandle fileHandleForWritingAtPath:partPath];
    [self.fileHandle seekToEndOfFile];
}

/// @return NO = 缓冲区没有安全落盘（调用方必须按写盘失败处理，不能当成功）。
- (BOOL)flushBuffer {
    if (self.writeBuffer.length == 0) return YES;
    if (!self.fileHandle) return NO;
    @try {
        [self.fileHandle writeData:self.writeBuffer];
    } @catch (NSException *e) {
        [A2Log log:@"[A2-DL] 写盘失败：%@（目标 %@）",
              e.reason ?: @"未知原因", self.request.destinationPath];
        return NO;
    }
    [self.writeBuffer setLength:0];
    return YES;
}

/// 由引擎转发（按 task 找到本 fetcher）
- (void)handleTask:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {

    dispatch_async(self.queue, ^{
        // 迟到的旧 task 回调：不推进状态，也不还槽（槽在 detach 时已还）
        if (task != self.currentTask) return;
        self.currentTask = nil;
        [self releaseTaskSlot];
        if (self.finished) return;
        if (![self flushBuffer]) {
            [self finishWithError:[self errorWithCode:A2DownloadErrorFileWriteFailure
                                              message:@"收尾写盘失败（磁盘满 / 权限）"]];
            return;
        }

        if (error) {
            if (error.code == NSURLErrorCancelled) return;   // 主动取消，不处理
            [self handleCandidateFailure:error];
            return;
        }

        // 下完了：校验完整性
        [self closeFileHandle];
        [self verifyAndFinish];
    });
}

#pragma mark 完成校验

- (void)verifyAndFinish {
    NSString *partPath = [self partFilePath];
    NSString *destPath = self.request.destinationPath;

    // SHA256 / SHA1 校验（有 SHA256 时优先）
    if (self.request.expectedSHA256.length > 0) {
        NSString *actual = [self sha256OfFile:partPath];
        if (!actual || [actual caseInsensitiveCompare:self.request.expectedSHA256] != NSOrderedSame) {
            [[NSFileManager defaultManager] removeItemAtPath:partPath error:nil];
            NSError *err = [self errorWithCode:A2DownloadErrorChecksumMismatch
                                       message:@"SHA256 校验失败"];
            [self handleCandidateFailure:err];
            return;
        }
    } else if (self.request.expectedSHA1.length > 0) {
        NSString *actual = [self sha1OfFile:partPath];
        if (!actual || [actual caseInsensitiveCompare:self.request.expectedSHA1] != NSOrderedSame) {
            [[NSFileManager defaultManager] removeItemAtPath:partPath error:nil];
            NSError *err = [self errorWithCode:A2DownloadErrorChecksumMismatch
                                       message:@"SHA1 校验失败"];
            [self handleCandidateFailure:err];
            return;
        }
    }

    // zip 兜底校验
    if (self.request.expectedSHA1.length == 0 && self.request.expectedSHA256.length == 0 &&
        self.request.allowZipFallbackCheck) {
        NSString *ext = destPath.pathExtension.lowercaseString;
        if (([ext isEqualToString:@"zip"] || [ext isEqualToString:@"jar"])
            && ![self hasValidZipEOCD:partPath]) {
            [[NSFileManager defaultManager] removeItemAtPath:partPath error:nil];
            NSError *err = [self errorWithCode:A2DownloadErrorChecksumMismatch
                                       message:@"压缩包结构损坏"];
            [self handleCandidateFailure:err];
            return;
        }
    }

    // 大小校验（有期望值时）
    if (self.request.expectedSize > 0) {
        NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:partPath error:nil];
        if ([attrs[NSFileSize] longLongValue] != self.request.expectedSize) {
            [[NSFileManager defaultManager] removeItemAtPath:partPath error:nil];
            [self handleCandidateFailure:[self errorWithCode:A2DownloadErrorChecksumMismatch
                                                     message:@"文件大小不符"]];
            return;
        }
    }

    // 原子替换到目标路径
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm removeItemAtPath:destPath error:nil];
    NSError *moveErr = nil;
    if (![fm moveItemAtPath:partPath toPath:destPath error:&moveErr]) {
        [self finishWithError:[self errorWithCode:A2DownloadErrorFileWriteFailure
                                          message:moveErr.localizedDescription ?: @"移动文件失败"]];
        return;
    }

    [self finishSuccess];
}

#pragma mark 失败与换源

/// 当前候选失败 —— 先退避重试，重试耗尽再换下一个候选（默认路径：可重试的失败）
- (void)handleCandidateFailure:(NSError *)error {
    [self failCurrentCandidateWith:error hard:NO minDelay:0];
}

/// 失败的唯一出口。
///   hard=YES（4xx 之类“这个源对这个文件就是不行”）⇒ 跳过重试，直接换源
///   minDelay>0（429/503 的 Retry-After）⇒ 重试间隔至少这么久（封顶 kMaxRetryAfterSeconds）
- (void)failCurrentCandidateWith:(NSError *)error hard:(BOOL)hard minDelay:(NSTimeInterval)minDelay {
    if (self.finished) return;
    [self closeFileHandle];

    // ★换源/重试前先摘干净旧 task★
    //   旧实现的问题是“每个 fetcher 一条 session，换源时不 invalidate”，
    //   每换一次源就漏一条 session（连接池 + 队列 + delegate 全挂在那儿）。
    //   现在 session 只有引擎一条，换源只需取消 task 并从映射里摘除 ——
    //   迟到的回调因为 task != currentTask 会被丢掉，不会串到新 attempt。
    [self detachCurrentTask];

    if (!hard && self.retryCount < kBackoffCount) {
        NSTimeInterval delay = kBackoffSeconds[self.retryCount];
        if (minDelay > delay) delay = MIN(minDelay, kMaxRetryAfterSeconds);
        self.retryCount++;
        [A2Log log:@"[A2-DL] 重试 attempt=%ld/%ld delay=%.0fs 原因=%@",
              (long)self.retryCount, (long)kBackoffCount, delay,
              error.localizedDescription ?: @"(未知)"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       self.queue, ^{
            if (!self.finished) [self startCurrentCandidate];
        });
        return;
    }

    // 该候选耗尽（硬失败立刻算耗尽），记下错误并换源
    [self.candidateErrors addObject:error];
    self.retryCount = 0;
    self.candidateIndex++;

    // ★[A2-MIRROR] 判据行：失败切源（镜像 ⇄ 官方）★
    //   本轮命令里加镜像链后，候选链默认是「镜像优先 → 官方兜底」，
    //   所以这条行是「真机上到底切没切、切到哪」的唯一证据。
    {
        NSUInteger total = self.request.candidateURLs.count;
        NSString *from = self.request.candidateURLs[(NSUInteger)(self.candidateIndex - 1)].absoluteString;
        NSString *to = self.candidateIndex < (NSInteger)total
            ? self.request.candidateURLs[(NSUInteger)self.candidateIndex].absoluteString
            : @"(无更多候选)";
        [A2Log log:@"[A2-MIRROR] failover 候选=%ld/%lu from=%@ to=%@ 原因=%@",
              (long)self.candidateIndex, (unsigned long)total, from, to,
              error.localizedDescription ?: @"(未知)"];
    }

    // 换源时进度回退（新源从头下）
    if (self.receivedBytes > 0 && self.progressHandler) {
        self.progressHandler(-self.receivedBytes, -1);
    }
    [self discardPartialDownload];
    self.receivedBytes = 0;
    self.strongETag = nil;
    self.lastModified = nil;

    [self startCurrentCandidate];
}

- (void)restartCurrentCandidateFromScratch {
    [self detachCurrentTask];
    [self discardPartialDownload];
    self.receivedBytes = 0;
    self.strongETag = nil;
    self.lastModified = nil;
    self.retryCount = 0;
    if (!self.finished) [self startCurrentCandidate];
}

#pragma mark task / 槽位

/// 取消当前 task 并从引擎的 task→fetcher 映射里摘除，同时归还并发槽位。
/// 只在 self.queue 上调用（startCurrentCandidate / 失败出口 / pause / cancel / finish）。
- (void)detachCurrentTask {
    NSURLSessionDataTask *task = self.currentTask;
    if (task) {
        self.currentTask = nil;
        A2DownloadEngine *engine = self.engine ?: [A2DownloadEngine sharedClient];
        [engine detachTask:task];       // 先摘映射：迟到的 delegate 回调将查不到 fetcher
        [task cancel];
    }
    [self releaseTaskSlot];
}

/// 归还闸门槽位（槽位跟 task 走，成对归还；重复调用是安全的）
- (void)releaseTaskSlot {
    if (!self.currentTaskHoldsSlot) return;
    self.currentTaskHoldsSlot = NO;
    [[A2DownloadGate sharedGate] releaseSlot];
}

- (void)discardPartialDownload {
    [self closeFileHandle];
    [[NSFileManager defaultManager] removeItemAtPath:[self partFilePath] error:nil];
    [self.writeBuffer setLength:0];
}

- (void)finishAllCandidatesExhausted {
    NSString *msg = [NSString stringWithFormat:@"全部 %lu 个源均失败",
                     (unsigned long)self.request.candidateURLs.count];
    NSError *err = [NSError errorWithDomain:A2DownloadErrorDomain
                                       code:A2DownloadErrorAllCandidatesExhausted
                                   userInfo:@{
        NSLocalizedDescriptionKey: msg,
        A2DownloadUnderlyingErrorsKey: [self.candidateErrors copy],
    }];
    [self finishWithError:err];
}

- (void)finishSuccess {
    if (self.finished) return;
    self.finished = YES;
    self.operation.state = A2DownloadStateCompleted;
    [self stopSpeedTimer];
    [self detachCurrentTask];               // 只还槽 + 摘映射，共享 session 不销毁
    [[A2DownloadGate sharedGate] noteSuccess];
    {
        A2DownloadEngine *engine = self.engine ?: [A2DownloadEngine sharedClient];
        [engine fetcherDidFinish:self];
    }

    A2DownloadCompletion cb = self.completion;
    if (cb) cb(YES, nil);
}

- (void)finishWithError:(NSError *)error {
    if (self.finished) return;
    self.finished = YES;
    [self closeFileHandle];
    [self stopSpeedTimer];
    [self detachCurrentTask];
    self.operation.state = A2DownloadStateFailed;
    {
        A2DownloadEngine *engine = self.engine ?: [A2DownloadEngine sharedClient];
        [engine fetcherDidFinish:self];
    }

    A2DownloadCompletion cb = self.completion;
    if (cb) cb(NO, error);
}

#pragma mark 测速

/// 逐秒采样，不平滑不外推 —— 报出来的数字永远对应真实落盘流量
- (void)startSpeedTimer {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        A2FileFetcher *strongSelf = weakSelf;
        if (strongSelf == nil || strongSelf.finished) return;
        strongSelf.speedTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                                repeats:YES
                                                                  block:^(NSTimer *timer) {
            A2FileFetcher *fetcher = weakSelf;
            if (fetcher == nil) { [timer invalidate]; return; }
            int64_t bytes = fetcher.bytesSinceLastTick;
            fetcher.bytesSinceLastTick = 0;
            // ZL2 的做法：回滚增量可能让单秒采样为负，速率不应为负
            if (bytes < 0) bytes = 0;
            if (fetcher.speedHandler) fetcher.speedHandler(bytes);
        }];
    });
}

- (void)stopSpeedTimer {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.speedTimer invalidate];
        self.speedTimer = nil;
        if (self.speedHandler) self.speedHandler(0);
    });
}

#pragma mark 工具

- (NSString *)partFilePath {
    return [self.request.destinationPath stringByAppendingString:kPartSuffix];
}

- (void)closeFileHandle {
    if (!self.fileHandle) return;
    @try { [self.fileHandle closeFile]; } @catch (NSException *e) {}
    self.fileHandle = nil;
}

- (NSError *)errorWithCode:(A2DownloadErrorCode)code message:(NSString *)msg {
    return [NSError errorWithDomain:A2DownloadErrorDomain code:code
                           userInfo:@{NSLocalizedDescriptionKey: msg ?: @"下载失败"}];
}

/// 流式算 SHA1，避免把大文件整个读进内存
- (nullable NSString *)sha1OfFile:(NSString *)path {
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return nil;

    CC_SHA1_CTX ctx;
    CC_SHA1_Init(&ctx);

    while (YES) {
        @autoreleasepool {
            NSData *chunk = nil;
            @try { chunk = [fh readDataOfLength:256 * 1024]; } @catch (NSException *e) { break; }
            if (chunk.length == 0) break;
            CC_SHA1_Update(&ctx, chunk.bytes, (CC_LONG)chunk.length);
        }
    }
    [fh closeFile];

    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1_Final(digest, &ctx);

    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA1_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

/// P4：流式 SHA256（插件 download.fetch 的 sha256 校验）
- (nullable NSString *)sha256OfFile:(NSString *)path {
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return nil;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    while (YES) {
        @autoreleasepool {
            NSData *chunk = nil;
            @try { chunk = [fh readDataOfLength:256 * 1024]; } @catch (NSException *e) { break; }
            if (chunk.length == 0) break;
            CC_SHA256_Update(&ctx, chunk.bytes, (CC_LONG)chunk.length);
        }
    }
    [fh closeFile];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

/// 从文件尾扫 EOCD 签名（PK\x05\x06）做 zip 完整性兜底
- (BOOL)hasValidZipEOCD:(NSString *)path {
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return NO;

    unsigned long long size = [fh seekToEndOfFile];
    if (size < 22) { [fh closeFile]; return NO; }   // EOCD 至少 22 字节

    // EOCD 在最后 64KB 内（可能带注释）
    unsigned long long scanLen = MIN(size, (unsigned long long)65557);
    [fh seekToFileOffset:size - scanLen];
    NSData *tail = [fh readDataToEndOfFile];
    [fh closeFile];

    const uint8_t sig[4] = {0x50, 0x4B, 0x05, 0x06};
    const uint8_t *bytes = tail.bytes;
    NSUInteger n = tail.length;
    if (n < 22) return NO;

    for (NSInteger i = (NSInteger)n - 22; i >= 0; i--) {
        if (memcmp(bytes + i, sig, 4) == 0) return YES;
    }
    return NO;
}

#pragma mark 续传数据



#pragma mark 暂停 / 恢复 / 取消

- (void)pause {
    dispatch_async(self.queue, ^{
        if (self.finished) return;

        // 先落盘缓冲，保证已收数据都写进 .part 文件；失败只记日志（暂停本身不报错）
        if (![self flushBuffer]) {
            [A2Log log:@"[A2-DL] 暂停时写盘失败，已收数据未能全部落盘（目标 %@）",
                  self.request.destinationPath];
        }
        [self closeFileHandle];

        // 取消当前请求。
        //
        // 这里【不能】用 cancelByProducingResumeData: ——
        // 那是 NSURLSessionDownloadTask 的方法，而我们用 dataTask
        // （自己写文件、自己管断点区间）。
        //
        // 我们的断点是「半成品文件 + Range 请求」：
        // .part 里已有 N 字节，恢复时带 Range: bytes=N- 继续下。
        // 所以暂停只需取消请求，进度本来就在磁盘上。
        // ★共享 session 不在这里 invalidate★ —— 只取消这一条 task、还掉闸门槽位。
        [self detachCurrentTask];

        self.operation.state = A2DownloadStatePaused;
        [self stopSpeedTimer];
    });
}

- (void)resume {
    dispatch_async(self.queue, ^{
        if (self.finished) return;
        self.operation.state = A2DownloadStateRunning;

        // 从 .part 文件的当前长度继续 —— 这就是我们的断点
        NSDictionary *attrs = [[NSFileManager defaultManager]
                               attributesOfItemAtPath:[self partFilePath] error:nil];
        int64_t existing = [attrs[NSFileSize] longLongValue];

        if (self.contentLength > 0 && existing >= self.contentLength) {
            // 其实已经下完，直接校验
            [self verifyAndFinish];
            return;
        }

        if (existing > 0 && (self.contentLength <= 0 || existing < self.contentLength)) {
            // startCurrentCandidate 会在 receivedBytes > 0 时自动带 Range 头
            self.receivedBytes = existing;
        } else {
            self.receivedBytes = 0;
        }

        [self startCurrentCandidate];
    });
}

- (void)cancel {
    dispatch_async(self.queue, ^{
        if (self.finished) return;
        self.finished = YES;
        [self closeFileHandle];
        [self stopSpeedTimer];
        [self detachCurrentTask];
        [self discardPartialDownload];
        {
        A2DownloadEngine *engine = self.engine ?: [A2DownloadEngine sharedClient];
        [engine fetcherDidFinish:self];
    }

        self.operation.state = A2DownloadStateCancelled;
        A2DownloadCompletion cb = self.completion;
        if (cb) {
            cb(NO, [NSError errorWithDomain:NSURLErrorDomain
                                       code:NSURLErrorCancelled
                                   userInfo:@{NSLocalizedDescriptionKey: @"已取消"}]);
        }
    });
}

@end

#pragma mark - 客户端

@interface A2DownloadEngine () <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSMutableDictionary<NSString *, A2FileFetcher *> *active;
@property (nonatomic, strong) dispatch_queue_t queue;
/// ★连接池★ 官方 assets CDN 单条 HTTP/2 连接只有 ~0.4MB/s，6 条独立连接约 3MB/s。
///   每个 session 有独立连接池，delegate 都挂在引擎上；task 按对象地址分发，避免跨 session 的 taskIdentifier 撞车。
@property (nonatomic, strong) NSMutableArray<NSURLSession *> *sessions;
@property (nonatomic, assign) NSUInteger sessionCursor;
/// task 对象 -> fetcher（不能用 taskIdentifier：不同 session 的 id 会重复）
@property (nonatomic, strong) NSMutableDictionary<NSValue *, A2FileFetcher *> *taskMap;
@end

@implementation A2DownloadEngine

+ (void)reloadConcurrency {
    [[A2DownloadGate sharedGate] reloadBaseLimit];
}

+ (instancetype)sharedClient {
    static A2DownloadEngine *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[A2DownloadEngine alloc] init];
    });
    return shared;
}

- (instancetype)init {
    return [self initWithSessionConfiguration:nil];
}

- (instancetype)initWithSessionConfiguration:(NSURLSessionConfiguration *)configuration {
    self = [super init];
    if (!self) return nil;
    (void)configuration;
    _active = [NSMutableDictionary dictionary];
    _taskMap = [NSMutableDictionary dictionary];
    _sessions = [NSMutableArray array];
    _sessionCursor = 0;
    _queue = dispatch_queue_create("dev.airdevs.air2.download", DISPATCH_QUEUE_SERIAL);
    return self;
}

- (void)dealloc {
    for (NSURLSession *s in self.sessions) [s invalidateAndCancel];
}

#pragma mark 共享 session

- (NSURLSession *)sharedSession {
    @synchronized (self) {
        if (self.sessions.count == 0) {
            NSInteger count = [NSUserDefaults.standardUserDefaults integerForKey:@"A2DownloadSessionCount"];
            if (count <= 0) count = 6;
            count = MAX(1, MIN(6, count));

            for (NSInteger i = 0; i < count; i++) {
                NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.defaultSessionConfiguration;
                cfg.timeoutIntervalForRequest = 60;
                cfg.timeoutIntervalForResource = 3600;
                // 每个 session 最多 2 条连接：6×2=12 条，落在官方 CDN 的甜点区。
                // HTTP/2 通常每条 session 只开 1 条，靠多路复用跑多个请求。
                cfg.HTTPMaximumConnectionsPerHost = 2;
                cfg.HTTPShouldUsePipelining = YES;
                cfg.waitsForConnectivity = NO;
                // delegateQueue=nil：每个 session 自建串行 queue，回调按 task 对象分发。
                [self.sessions addObject:[NSURLSession sessionWithConfiguration:cfg
                                                                        delegate:self
                                                                   delegateQueue:nil]];
            }
            [A2Log log:@"[A2-DL] session 池：%ld 条独立连接（单条 HTTP/2 只有 0.4MB/s，多连接才能跑满）",
                  (long)count];
        }
        NSURLSession *session = self.sessions[self.sessionCursor % self.sessions.count];
        self.sessionCursor++;
        return session;
    }
}

#pragma mark task -> fetcher 分发

- (NSValue *)keyForTask:(NSURLSessionTask *)task {
    return [NSValue valueWithNonretainedObject:task];
}

- (void)attachFetcher:(A2FileFetcher *)fetcher toTask:(NSURLSessionDataTask *)task {
    if (!fetcher || !task) return;
    NSValue *key = [self keyForTask:task];
    @synchronized (self) { self.taskMap[key] = fetcher; }
}

- (void)detachTask:(NSURLSessionTask *)task {
    if (!task) return;
    NSValue *key = [self keyForTask:task];
    @synchronized (self) { [self.taskMap removeObjectForKey:key]; }
}

- (nullable A2FileFetcher *)fetcherForTask:(NSURLSessionTask *)task {
    if (!task) return nil;
    NSValue *key = [self keyForTask:task];
    @synchronized (self) { return self.taskMap[key]; }
}

/// 下载句柄收尾：从活跃表与映射里摘掉，避免 active/taskMap 只增不减
- (void)fetcherDidFinish:(A2FileFetcher *)fetcher {
    if (!fetcher) return;
    @synchronized (self) {
        NSArray<NSString *> *keys = [self.active allKeysForObject:fetcher];
        if (keys.count > 0) [self.active removeObjectsForKeys:keys];
        for (NSValue *key in self.taskMap.allKeys) {
            if (self.taskMap[key] == fetcher) [self.taskMap removeObjectForKey:key];
        }
    }
}

#pragma mark NSURLSessionDataDelegate（转发到对应 fetcher）

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {

    A2FileFetcher *fetcher = [self fetcherForTask:dataTask];
    if (!fetcher) { completionHandler(NSURLSessionResponseCancel); return; }
    [fetcher handleResponse:response forTask:dataTask completionHandler:completionHandler];
}

- (void)URLSession:(NSURLSession *)session
                          task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response
                    newRequest:(NSURLRequest *)request
             completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    (void)session;
    (void)response;
    A2FileFetcher *fetcher = [self fetcherForTask:task];
    NSArray<NSString *> *allowed = fetcher.request.allowedRedirectHosts;
    if (allowed.count == 0) {
        completionHandler(request);
        return;
    }
    NSString *host = request.URL.host.lowercaseString;
    BOOL hostOK = host.length > 0 && [allowed containsObject:host];
    BOOL downgrade = [task.originalRequest.URL.scheme.lowercaseString isEqualToString:@"https"] &&
                     [request.URL.scheme.lowercaseString isEqualToString:@"http"];
    completionHandler(hostOK && !downgrade ? request : nil);
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {

    A2FileFetcher *fetcher = [self fetcherForTask:dataTask];
    if (!fetcher) return;
    [fetcher handleData:data forTask:dataTask];
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {

    A2FileFetcher *fetcher = [self fetcherForTask:task];
    // 映射先摘：后续迟到的数据/回调不会再落到这个 fetcher
    [self detachTask:task];
    if (!fetcher) return;
    [fetcher handleTask:task didCompleteWithError:error];
}

- (A2DownloadOperation *)startRequest:(A2DownloadRequest *)request
                             progress:(A2DownloadProgressHandler)progress
                                speed:(A2DownloadSpeedHandler)speed
                           completion:(A2DownloadCompletion)completion {
    // 参数校验：出错也要异步回调，调用方不必区分同步/异步
    if (!request || request.candidateURLs.count == 0 || request.destinationPath.length == 0) {
        NSError *err = [NSError errorWithDomain:A2DownloadErrorDomain
                                           code:A2DownloadErrorInvalidParameter
                                       userInfo:@{NSLocalizedDescriptionKey: @"参数不完整"}];
        dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(NO, err); });
        return nil;
    }

    // 断点续传的存取键：没给就按「目标路径 + 首个 URL」稳定派生，
    // 这样同一文件重复下载能复用断点
    NSString *key = request.taskIdentifier;
    if (key.length == 0) {
        key = [NSString stringWithFormat:@"%08lx",
               (unsigned long)[[request.destinationPath stringByAppendingString:
                                request.candidateURLs.firstObject.absoluteString] hash]];
    }

    A2DownloadOperation *op = [[A2DownloadOperation alloc] initInternalWithRequest:request key:key];

    A2FileFetcher *fetcher = [A2FileFetcher new];
    fetcher.request = request;
    fetcher.engine = self;          // ★session 归引擎，fetcher 只持 task★
    fetcher.operation = op;
    fetcher.progressHandler = progress;
    fetcher.speedHandler = speed;
    fetcher.completion = completion;
    op.owner = fetcher;

    @synchronized (self) { self.active[key] = fetcher; }
    [fetcher start];

    return op;
}

- (void)pauseOperation:(A2DownloadOperation *)operation {
    A2FileFetcher *f = [self fetcherForOperation:operation];
    [f pause];
}

- (void)resumeOperation:(A2DownloadOperation *)operation {
    A2FileFetcher *f = [self fetcherForOperation:operation];
    [f resume];
}

- (void)cancelOperation:(A2DownloadOperation *)operation {
    A2FileFetcher *f = [self fetcherForOperation:operation];
    [f cancel];
    if (operation.resumeKey) {
        @synchronized (self) { [self.active removeObjectForKey:operation.resumeKey]; }
    }
}

- (void)cancelAll {
    // 先取快照再遍历 —— cancel 会修改 active 字典，直接遍历会崩
    NSArray<A2FileFetcher *> *fetchers = nil;
    NSArray<NSString *> *keys = nil;
    @synchronized (self) {
        fetchers = self.active.allValues;
        keys = self.active.allKeys;
        [self.active removeObjectsForKeys:keys];
    }

    for (A2FileFetcher *f in fetchers) {
        [f cancel];
    }
}

- (nullable A2FileFetcher *)fetcherForOperation:(A2DownloadOperation *)op {
    if (!op.resumeKey) return nil;
    @synchronized (self) { return self.active[op.resumeKey]; }
}

#pragma mark 便捷方法

- (void)downloadURL:(NSString *)url
             toPath:(NSString *)path
       expectedSize:(int64_t)size
           progress:(void (^)(int64_t, int64_t))progress
         completion:(void (^)(NSError *))completion {

    A2DownloadRequest *req = [A2DownloadRequest new];
    NSURL *u = [NSURL URLWithString:url];
    req.candidateURLs = u ? @[u] : @[];
    req.destinationPath = path;
    req.expectedSize = size;
    req.allowZipFallbackCheck = YES;

    // ★每个请求一份累计值★：以前是 static，多个并发下载会共用同一个计数器。
    __block int64_t accumulated = 0;
    [self startRequest:req
              progress:^(int64_t delta, int64_t total) {
        // 转成累计值给调用方（内部用增量是为了支持回退）
        accumulated += delta;
        if (accumulated < 0) accumulated = 0;
        if (progress) progress(accumulated, total);
    }
                 speed:nil
            completion:^(BOOL success, NSError *error) {
        if (completion) completion(success ? nil : error);
    }];
}

@end


#pragma mark - 单文件分段下载（PCL AdaptiveRange 简化版）

static const int64_t kA2SegmentThreshold = 8LL * 1024 * 1024;
static const int64_t kA2SegmentChunkSize = 1024 * 1024;

static NSString *A2SegmentSHA1OfFile(NSString *path) {
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return nil;
    CC_SHA1_CTX ctx;
    CC_SHA1_Init(&ctx);
    while (true) {
        @autoreleasepool {
            NSData *data = [fh readDataOfLength:(NSUInteger)kA2SegmentChunkSize];
            if (data.length == 0) break;
            CC_SHA1_Update(&ctx, data.bytes, (CC_LONG)data.length);
        }
    }
    [fh closeFile];
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1_Final(digest, &ctx);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA1_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

@interface A2DownloadSegmenter : NSObject
- (instancetype)initWithItem:(A2DownloadBatchItem *)item
                    progress:(void (^)(int64_t delta, int64_t total))progress
                       speed:(void (^)(int64_t bytesPerSecond))speed
                  completion:(void (^)(BOOL success, NSError * _Nullable error))completion;
- (void)start;
- (void)cancel;
@end

@interface A2DownloadSegmenter ()
@property (nonatomic, strong) A2DownloadBatchItem *item;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, A2DownloadOperation *> *ops;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *speeds;
@property (nonatomic, strong) NSMutableArray<NSString *> *chunkPaths;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, assign) NSInteger segmentCount;
@property (nonatomic, assign) NSInteger doneCount;
@property (nonatomic, assign) NSInteger failedCount;
@property (nonatomic, assign) int64_t doneBytes;
@property (nonatomic, assign) int64_t totalBytes;
@property (nonatomic, assign) BOOL cancelled;
@property (nonatomic, assign) BOOL usingFallback;
@property (nonatomic, strong, nullable) A2DownloadOperation *fallbackOp;
@property (nonatomic, copy) void (^progressBlock)(int64_t, int64_t);
@property (nonatomic, copy) void (^speedBlock)(int64_t);
@property (nonatomic, copy) void (^completionBlock)(BOOL, NSError *);
@end

@implementation A2DownloadSegmenter

- (instancetype)initWithItem:(A2DownloadBatchItem *)item
                    progress:(void (^)(int64_t, int64_t))progress
                       speed:(void (^)(int64_t))speed
                  completion:(void (^)(BOOL, NSError *))completion {
    self = [super init];
    if (!self) return nil;
    _item = item;
    _ops = [NSMutableDictionary dictionary];
    _speeds = [NSMutableDictionary dictionary];
    _chunkPaths = [NSMutableArray array];
    _queue = dispatch_queue_create("dev.airdevs.air2.segment-download", DISPATCH_QUEUE_SERIAL);
    _progressBlock = [progress copy];
    _speedBlock = [speed copy];
    _completionBlock = [completion copy];
    _totalBytes = item.expectedSize;
    return self;
}

- (void)start {
    if (self.item.expectedSize < kA2SegmentThreshold || self.item.candidateURLs.count == 0
        || self.item.segmentCount == 1) {
        [self fallbackToSingleWithError:nil];
        return;
    }
    NSString *host = self.item.candidateURLs.firstObject.host ?: @"";
    if ([host containsString:@"bangbang93"] || [host containsString:@"mcimirror"]) {
        // BMCLAPI/MCIM 对多 Range 很敏感，单连接反而更稳。
        [self fallbackToSingleWithError:nil];
        return;
    }
    [self probeRangeSupport];
}

- (void)probeRangeSupport {
    NSURL *url = self.item.candidateURLs.firstObject;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 15;
    [req setValue:@"bytes=0-0" forHTTPHeaderField:@"Range"];
    [req setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];

    NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    __weak typeof(self) weakSelf = self;
    NSURLSessionDataTask *task = [session dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class]
            ? (NSHTTPURLResponse *)response : nil;
        NSString *contentRange = http.allHeaderFields[@"Content-Range"];
        BOOL ok = (http.statusCode == 206 && contentRange.length > 0);
        if (ok) {
            NSArray<NSString *> *parts = [contentRange componentsSeparatedByString:@"/"];
            int64_t total = parts.count == 2 ? parts[1].longLongValue : 0;
            if (total > 0 && self.item.expectedSize > 0 && total != self.item.expectedSize) ok = NO;
        }
        [session invalidateAndCancel];
        dispatch_async(self.queue, ^{
            if (self.cancelled) return;
            if (ok) [self beginSegments];
            else [self fallbackToSingleWithError:nil];
        });
    }];
    [task resume];
}

- (void)beginSegments {
    if (self.cancelled) return;
    int64_t size = self.item.expectedSize;
    NSInteger n = self.item.segmentCount;
    if (n <= 0) {
        n = [NSUserDefaults.standardUserDefaults integerForKey:@"A2DownloadSegments"];
        if (n <= 0) n = 4;
        n = MAX(1, MIN(32, n));
        if (size < n * 1024 * 1024) n = MAX(1, (NSInteger)(size / (2 * 1024 * 1024)));
    }
    if (n <= 1) { [self fallbackToSingleWithError:nil]; return; }

    [NSFileManager.defaultManager removeItemAtPath:
        [self.item.destinationPath stringByAppendingString:@".part"] error:nil];

    self.segmentCount = n;
    self.doneCount = 0;
    self.failedCount = 0;
    self.doneBytes = 0;
    self.totalBytes = size;
    int64_t chunk = (size + n - 1) / n;
    [A2Log log:@"[A2-DL] 分段下载 %@ size=%.1f MB segments=%ld",
          self.item.destinationPath.lastPathComponent, (double)size / 1048576.0, (long)n];

    for (NSInteger i = 0; i < n; i++) {
        int64_t start = i * chunk;
        if (start >= size) break;
        int64_t end = MIN(size - 1, start + chunk - 1);
        NSString *chunkPath = [self.item.destinationPath stringByAppendingFormat:@".a2seg%ld", (long)i];
        [self.chunkPaths addObject:chunkPath];
        [NSFileManager.defaultManager removeItemAtPath:chunkPath error:nil];
        [NSFileManager.defaultManager removeItemAtPath:[chunkPath stringByAppendingString:@".part"] error:nil];

        A2DownloadRequest *req = [A2DownloadRequest new];
        req.candidateURLs = self.item.candidateURLs;
        req.destinationPath = chunkPath;
        req.rangeStart = start;
        req.rangeEnd = end;
        req.expectedSize = end - start + 1;
        req.allowZipFallbackCheck = NO;
        req.taskIdentifier = [NSString stringWithFormat:@"%@#seg%ld", self.item.destinationPath, (long)i];

        __weak typeof(self) weakSelf = self;
        A2DownloadOperation *op = [[A2DownloadEngine sharedClient] startRequest:req
            progress:^(int64_t delta, int64_t total) {
                __strong typeof(weakSelf) self = weakSelf;
                if (!self || self.cancelled) return;
                dispatch_async(self.queue, ^{
                    self.doneBytes += delta;
                    if (self.doneBytes < 0) self.doneBytes = 0;
                    if (self.progressBlock) self.progressBlock(delta, self.totalBytes);
                });
            }
            speed:^(int64_t bps) {
                __strong typeof(weakSelf) self = weakSelf;
                if (!self || self.cancelled) return;
                dispatch_async(self.queue, ^{
                    self.speeds[@(i)] = @(bps);
                    int64_t sum = 0;
                    for (NSNumber *v in self.speeds.allValues) sum += v.longLongValue;
                    if (self.speedBlock) self.speedBlock(sum);
                });
            }
            completion:^(BOOL success, NSError *error) {
                __strong typeof(weakSelf) self = weakSelf;
                if (!self || self.cancelled) return;
                dispatch_async(self.queue, ^{
                    [self handleSegmentCompletion:success error:error index:i];
                });
            }];
        if (op) self.ops[@(i)] = op;
    }

    self.segmentCount = (NSInteger)self.ops.count;
    if (self.ops.count == 0) [self fallbackToSingleWithError:nil];
}

- (void)handleSegmentCompletion:(BOOL)success error:(NSError *)error index:(NSInteger)index {
    if (self.cancelled || self.usingFallback) return;
    if (!self.ops[@(index)]) return;   // 重复/迟到的完成回调
    [self.ops removeObjectForKey:@(index)];
    self.doneCount += 1;
    if (!success) self.failedCount += 1;

    if (self.doneCount >= self.segmentCount || self.ops.count == 0) {
        if (self.failedCount > 0) {
            [self cancelActiveOps];
            [self cleanupChunks];
            [self fallbackToSingleWithError:error];
        } else {
            [self mergeChunks];
        }
    }
}

- (void)mergeChunks {
    NSString *dest = self.item.destinationPath;
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:dest.stringByDeletingLastPathComponent
  withIntermediateDirectories:YES attributes:nil error:nil];
    [fm removeItemAtPath:dest error:nil];
    [fm createFileAtPath:dest contents:nil attributes:nil];
    NSFileHandle *out = [NSFileHandle fileHandleForWritingAtPath:dest];
    if (!out) { [self cleanupChunks]; [self fallbackToSingleWithError:nil]; return; }

    for (NSString *chunkPath in self.chunkPaths) {
        NSFileHandle *in = [NSFileHandle fileHandleForReadingAtPath:chunkPath];
        if (!in) { [out closeFile]; [self cleanupChunks]; [self fallbackToSingleWithError:nil]; return; }
        while (true) {
            @autoreleasepool {
                NSData *data = [in readDataOfLength:(NSUInteger)kA2SegmentChunkSize];
                if (data.length == 0) break;
                [out writeData:data];
            }
        }
        [in closeFile];
    }
    [out closeFile];

    NSDictionary *attrs = [fm attributesOfItemAtPath:dest error:nil];
    unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
    if (self.totalBytes > 0 && (int64_t)size != self.totalBytes) {
        [self cleanupChunks];
        [self fallbackToSingleWithError:nil];
        return;
    }
    if (self.item.expectedSHA1.length > 0) {
        NSString *sha1 = A2SegmentSHA1OfFile(dest);
        if ([sha1 caseInsensitiveCompare:self.item.expectedSHA1] != NSOrderedSame) {
            [self cleanupChunks];
            [self fallbackToSingleWithError:nil];
            return;
        }
    }
    [self cleanupChunks];
    if (self.progressBlock) self.progressBlock(self.totalBytes - self.doneBytes, self.totalBytes);
    if (self.speedBlock) self.speedBlock(0);
    if (self.completionBlock) self.completionBlock(YES, nil);
}

- (void)fallbackToSingleWithError:(NSError *)error {
    if (self.cancelled || self.usingFallback) return;
    self.usingFallback = YES;
    [self cancelActiveOps];
    [self cleanupChunks];
    // 回退单连接前，把已经上报过的分段进度回滚，避免旧引擎从 0 重新上报时总量翻倍。
    if (self.doneBytes > 0 && self.progressBlock) {
        self.progressBlock(-self.doneBytes, self.totalBytes);
    }
    self.doneBytes = 0;

    __weak typeof(self) weakSelf = self;
    A2DownloadRequest *req = [A2DownloadRequest new];
    req.candidateURLs = self.item.candidateURLs;
    req.destinationPath = self.item.destinationPath;
    req.expectedSHA1 = self.item.expectedSHA1;
    req.expectedSize = self.item.expectedSize;
    req.allowZipFallbackCheck = self.item.allowZipFallbackCheck;
    self.fallbackOp = [[A2DownloadEngine sharedClient] startRequest:req
        progress:^(int64_t delta, int64_t total) {
            __strong typeof(weakSelf) self = weakSelf;
            if (self && self.progressBlock) self.progressBlock(delta, total);
        }
        speed:^(int64_t bps) {
            __strong typeof(weakSelf) self = weakSelf;
            if (self && self.speedBlock) self.speedBlock(bps);
        }
        completion:^(BOOL success, NSError *err) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            if (self.speedBlock) self.speedBlock(0);
            if (self.completionBlock) self.completionBlock(success, err);
        }];
}

- (void)cancel {
    dispatch_async(self.queue, ^{
        if (self.cancelled) return;
        self.cancelled = YES;
        [self cancelActiveOps];
        if (self.fallbackOp) [[A2DownloadEngine sharedClient] cancelOperation:self.fallbackOp];
        [self cleanupChunks];
        NSError *err = [NSError errorWithDomain:NSURLErrorDomain
                                           code:NSURLErrorCancelled
                                       userInfo:@{NSLocalizedDescriptionKey: @"下载已取消"}];
        if (self.completionBlock) self.completionBlock(NO, err);
    });
}

- (void)cancelActiveOps {
    for (A2DownloadOperation *op in self.ops.allValues) {
        [[A2DownloadEngine sharedClient] cancelOperation:op];
    }
    [self.ops removeAllObjects];
}

- (void)cleanupChunks {
    [NSFileManager.defaultManager removeItemAtPath:
        [self.item.destinationPath stringByAppendingString:@".part"] error:nil];
    for (NSString *path in self.chunkPaths) {
        [NSFileManager.defaultManager removeItemAtPath:path error:nil];
        [NSFileManager.defaultManager removeItemAtPath:[path stringByAppendingString:@".part"] error:nil];
    }
    [self.chunkPaths removeAllObjects];
}

@end

#pragma mark - 批量下载（PCL 式）

NSNotificationName const A2DownloadBatchDidStartNotification = @"A2DownloadBatchDidStartNotification";
NSNotificationName const A2DownloadBatchItemDidFinishNotification = @"A2DownloadBatchItemDidFinishNotification";
NSString *const A2DownloadBatchItemsKey = @"items";
NSString *const A2DownloadBatchTotalCountKey = @"total";
NSString *const A2DownloadBatchItemNameKey = @"name";
NSString *const A2DownloadBatchItemIndexKey = @"index";
NSString *const A2DownloadBatchItemSuccessKey = @"success";
NSString *const A2DownloadBatchItemDoneCountKey = @"done";
NSString *const A2DownloadBatchItemTotalCountKey = @"total";

@interface A2DownloadEngineV2 ()
- (void)operationDidFinish:(A2DownloadBatchOperation *)operation;
- (void)cancelBatchOperation:(A2DownloadBatchOperation *)operation;
@end

@implementation A2DownloadBatchItem
@end

@implementation A2DownloadBatch
- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _items = @[];
    _concurrency = 32;
    _perHostConcurrency = 32;
    _largeConcurrency = 8;
    _largeFileThreshold = 8LL * 1024 * 1024;
    _skipExisting = YES;
    return self;
}
@end

@interface A2DownloadBatchOperation ()
@property (nonatomic, strong) A2DownloadBatch *batch;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *pending;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, A2DownloadOperation *> *activeOps;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, A2DownloadSegmenter *> *activeSegments;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *itemDone;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *finishedItems;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *countedTotals;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *hostWeight;
/// 已启动项占用的总连接数（小文件=1，大文件=分段数）
@property (nonatomic, assign) NSInteger activeRequestWeight;
/// 大文件车道已占用的连接数
@property (nonatomic, assign) NSInteger largeRequestWeight;
/// 每个在飞项启动时占用的连接数，完成时按原值归还
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *launchedWeights;
/// 初始化时算好每个大文件的分段数，避免每次调度扫描都读 NSUserDefaults
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *segmentPlans;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) dispatch_source_t speedTimer;
@property (nonatomic, assign) BOOL cancelled;
@property (nonatomic, assign) BOOL finished;
@property (nonatomic, assign) NSUInteger doneCount;
@property (nonatomic, assign) NSUInteger successCount;
@property (nonatomic, assign) NSUInteger failedCount;
@property (nonatomic, assign) NSUInteger consecutiveFailures;
@property (nonatomic, assign) int64_t doneBytes;
@property (nonatomic, assign) int64_t totalBytes;
@property (nonatomic, assign) double speed;
/// 只统计真实网络增量（不含 skipExisting 补的字节），用于稳定总速度
@property (nonatomic, assign) int64_t speedBytes;
@property (nonatomic, assign) int64_t lastSpeedSampleBytes;
@property (nonatomic, assign) NSTimeInterval lastSpeedSampleTime;
@property (nonatomic, assign) NSTimeInterval lastProgressAt;
@property (nonatomic, assign) NSTimeInterval lastDiagAt;
@property (nonatomic, strong, nullable) NSError *lastError;
@property (nonatomic, copy, nullable) void (^progressBlock)(A2DownloadBatchOperation *);
@property (nonatomic, copy, nullable) void (^completionBlock)(BOOL, NSError *);
- (instancetype)initWithBatch:(A2DownloadBatch *)batch;
- (void)start;
- (void)beginWithProgress:(nullable void (^)(A2DownloadBatchOperation *))progress
               completion:(nullable void (^)(BOOL, NSError *))completion;
- (void)cancelInternal;
@end

@implementation A2DownloadBatchOperation

- (instancetype)initWithBatch:(A2DownloadBatch *)batch {
    self = [super init];
    if (!self) return nil;
    _batch = batch;
    _pending = [NSMutableArray array];
    _activeOps = [NSMutableDictionary dictionary];
    _activeSegments = [NSMutableDictionary dictionary];
    _itemDone = [NSMutableDictionary dictionary];
    _finishedItems = [NSMutableSet set];
    _countedTotals = [NSMutableSet set];
    _hostWeight = [NSMutableDictionary dictionary];
    _launchedWeights = [NSMutableDictionary dictionary];
    _segmentPlans = [NSMutableDictionary dictionary];
    _queue = dispatch_queue_create("dev.airdevs.air2.download-batch", DISPATCH_QUEUE_SERIAL);
    _totalBytes = 0;
    _totalCount = batch.items.count;
    for (NSInteger i = 0; i < (NSInteger)batch.items.count; i++) {
        [_pending addObject:@(i)];
        A2DownloadBatchItem *item = batch.items[i];
        item.itemIndex = (NSUInteger)i;
        if (item.expectedSize > 0) {
            _totalBytes += item.expectedSize;
            // 预统计已经把这一项算进总量，进度回调里不要再加一次。
            [_countedTotals addObject:@(i)];
        }
    }
    // 分段计划只算一次：默认 4 段，大文件车道上限 8。
    NSInteger configuredSegments = [NSUserDefaults.standardUserDefaults integerForKey:@"A2DownloadSegments"];
    if (configuredSegments <= 0) configuredSegments = 4;
    configuredSegments = MAX(1, MIN(32, configuredSegments));
    NSInteger largeLimit = batch.largeConcurrency > 0 ? batch.largeConcurrency : 8;
    for (NSInteger i = 0; i < (NSInteger)batch.items.count; i++) {
        A2DownloadBatchItem *item = batch.items[i];
        NSInteger plan = item.segmentCount;
        if (plan <= 0 && item.expectedSize >= batch.largeFileThreshold) {
            if (item.expectedSize < kA2SegmentThreshold) {
                plan = 1;   // 256KB~8MB：走带宽车道，但不分段
            } else {
                plan = configuredSegments;
                if (item.expectedSize < plan * 1024 * 1024) {
                    plan = MAX(1, (NSInteger)(item.expectedSize / (2 * 1024 * 1024)));
                }
                plan = MIN(plan, MAX(1, largeLimit));
            }
        }
        _segmentPlans[@(i)] = @(MAX(0, plan));
    }

    // 先大后小：大文件先吃满带宽，剩余小文件用并发补延迟。
    // 这和 PCL CE 的“剩余文件先不怎么掉、最后成片消失”一致。
    NSArray<A2DownloadBatchItem *> *items = batch.items;
    [_pending sortUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
        int64_t sa = items[a.integerValue].expectedSize;
        int64_t sb = items[b.integerValue].expectedSize;
        if (sa == sb) return [a compare:b];
        return sa > sb ? NSOrderedAscending : NSOrderedDescending;
    }];
    return self;
}

- (double)progress {
    if (self.totalBytes <= 0) return 0;
    return MAX(0.0, MIN(1.0, (double)self.doneBytes / (double)self.totalBytes));
}

- (void)cancel {
    [self cancelInternal];
}

- (void)cancelInternal {
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.queue, ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self.finished) return;
        [self abortWithError:[NSError errorWithDomain:NSURLErrorDomain
                                                  code:NSURLErrorCancelled
                                              userInfo:@{NSLocalizedDescriptionKey: @"下载已取消"}]];
    });
}

- (void)start {
    if (self.batch.items.count == 0) {
        [self finishSuccess:YES error:nil];
        return;
    }
    [self startSpeedTimer];
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.queue, ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        [self pump];
    });
}

- (void)startSpeedTimer {
    __weak typeof(self) weakSelf = self;
    self.speedTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.queue);
    dispatch_source_set_timer(self.speedTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                              (uint64_t)(0.5 * NSEC_PER_SEC),
                              (uint64_t)(0.05 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(self.speedTimer, ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self.finished) return;
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if (self.lastSpeedSampleTime <= 0) {
            self.lastSpeedSampleTime = now;
            self.lastSpeedSampleBytes = self.speedBytes;
            return;
        }
        double dt = now - self.lastSpeedSampleTime;
        int64_t delta = self.speedBytes - self.lastSpeedSampleBytes;
        if (dt <= 0) dt = 0.5;
        // 全局字节计数器：文件完成瞬间不会跳 0，和 PCL 的总速度一个口径。
        double raw = delta > 0 ? (double)delta / dt : 0;
        self.speed = self.speed > 0 ? (self.speed * 0.55 + raw * 0.45) : raw;
        if (self.speed < 1024) self.speed = 0;
        self.lastSpeedSampleTime = now;
        self.lastSpeedSampleBytes = self.speedBytes;

        // 每 5 秒打一次调度快照：排查“到底是真的 32 条在飞，还是只有 2 条”。
        if (now - self.lastDiagAt >= 5.0) {
            self.lastDiagAt = now;
            [A2Log log:@"[A2-DL] 调度快照 weight=%ld large=%ld ops=%lu seg=%lu pending=%lu done=%lu speed=%.2fMB/s",
                  (long)self.activeRequestWeight, (long)self.largeRequestWeight,
                  (unsigned long)self.activeOps.count, (unsigned long)self.activeSegments.count,
                  (unsigned long)self.pending.count, (unsigned long)self.doneCount,
                  self.speed / 1048576.0];
        }
        [self reportProgress];
    });
    dispatch_resume(self.speedTimer);
}

- (void)stopSpeedTimer {
    if (self.speedTimer) {
        dispatch_source_cancel(self.speedTimer);
        self.speedTimer = nil;
    }
}

/// 返回可启动项在 pending 里的位置；weight 返回它需要的连接数。
/// 小文件只受总并发和单 host 限制；大文件还受大文件车道限制。
- (NSInteger)nextEligiblePositionWithWeight:(NSInteger *)outWeight {
    NSInteger totalLimit = self.batch.concurrency > 0 ? self.batch.concurrency : 32;
    NSInteger largeLimit = self.batch.largeConcurrency > 0 ? self.batch.largeConcurrency : 8;
    NSInteger perHostLimit = self.batch.perHostConcurrency > 0 ? self.batch.perHostConcurrency : 32;

    for (NSInteger pos = 0; pos < (NSInteger)self.pending.count; pos++) {
        NSInteger index = self.pending[pos].integerValue;
        A2DownloadBatchItem *item = self.batch.items[index];
        NSString *host = item.candidateURLs.firstObject.host ?: @"";
        NSInteger hostLimit = perHostLimit;
        // BMCLAPI / MCIM 对高并发很敏感：同一 host 最多 8 条。
        if ([host containsString:@"bangbang93"] || [host containsString:@"mcimirror"]) {
            hostLimit = MIN(hostLimit, 8);
        }

        NSInteger planned = self.segmentPlans[@(index)].integerValue;
        BOOL bandwidthLane = (item.expectedSize >= self.batch.largeFileThreshold);
        NSInteger weight = 1;
        if (bandwidthLane) {
            NSInteger free = largeLimit - self.largeRequestWeight;
            if (free <= 0) continue;
            weight = MIN(MAX(1, planned), free);
        }
        NSInteger freeTotal = totalLimit - self.activeRequestWeight;
        if (freeTotal <= 0) continue;
        weight = MIN(weight, freeTotal);
        if (self.hostWeight[host].integerValue + weight > hostLimit) continue;

        if (outWeight) *outWeight = weight;
        return pos;
    }
    return -1;
}

- (void)pump {
    if (self.cancelled || self.finished) return;
    NSInteger concurrency = self.batch.concurrency > 0 ? self.batch.concurrency : 32;
    while (self.activeRequestWeight < concurrency && self.pending.count > 0) {
        NSInteger weight = 1;
        NSInteger pos = [self nextEligiblePositionWithWeight:&weight];
        if (pos < 0) break;
        NSInteger index = self.pending[pos].integerValue;
        [self.pending removeObjectAtIndex:pos];

        A2DownloadBatchItem *item = self.batch.items[index];
        if (item.destinationPath.length == 0 || item.candidateURLs.count == 0) {
            [self markItemFinished:index success:NO error:[self errorWithMessage:@"下载项缺少地址或目标路径"]];
            continue;
        }

        // 已存在且大小匹配 ⇒ 直接跳过（零网络流量）。
        // 有 SHA1 的小文件交给单文件引擎校验（很快）；大文件在这里算一次 SHA1，避免重下 100MB。
        if (self.batch.skipExisting && item.expectedSize > 0) {
            NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:item.destinationPath
                                                                                 error:nil];
            if (attrs && [attrs[NSFileSize] longLongValue] == item.expectedSize) {
                BOOL valid = YES;
                if (item.expectedSHA1.length > 0) {
                    if (item.expectedSize >= kA2SegmentThreshold) {
                        NSString *sha1 = A2SegmentSHA1OfFile(item.destinationPath);
                        valid = (sha1.length > 0 &&
                                 [sha1 caseInsensitiveCompare:item.expectedSHA1] == NSOrderedSame);
                    } else {
                        valid = NO;   // 小文件让引擎快速校验，避免这里阻塞批量队列
                    }
                }
                if (valid) {
                    [self markItemFinished:index success:YES error:nil];
                    continue;
                }
            }
        }

        BOOL isLarge = item.expectedSize >= self.batch.largeFileThreshold;
        NSString *host = item.candidateURLs.firstObject.host ?: @"";
        if (isLarge) {
            item.segmentCount = weight;
        }
        self.launchedWeights[@(index)] = @(weight);
        self.activeRequestWeight += weight;
        self.hostWeight[host] = @(self.hostWeight[host].integerValue + weight);
        if (isLarge) self.largeRequestWeight += weight;

        // 大文件：单文件分段并行（PCL AdaptiveRange 简化版）。
        if (isLarge) {
            __weak typeof(self) weakSelf = self;
            A2DownloadSegmenter *seg = [[A2DownloadSegmenter alloc] initWithItem:item
                progress:^(int64_t delta, int64_t total) {
                    __strong typeof(weakSelf) self = weakSelf;
                    if (!self) return;
                    dispatch_async(self.queue, ^{
                        [self handleProgressAtIndex:index delta:delta total:total];
                    });
                }
                speed:nil
                completion:^(BOOL success, NSError *error) {
                    __strong typeof(weakSelf) self = weakSelf;
                    if (!self) return;
                    dispatch_async(self.queue, ^{
                        [self handleCompletionAtIndex:index success:success error:error];
                    });
                }];
            self.activeSegments[@(index)] = seg;
            [seg start];
            continue;
        }

        A2DownloadRequest *req = [A2DownloadRequest new];
        req.candidateURLs = item.candidateURLs;
        req.destinationPath = item.destinationPath;
        req.expectedSHA1 = item.expectedSHA1;
        req.expectedSize = item.expectedSize;
        req.allowZipFallbackCheck = item.allowZipFallbackCheck;

        __weak typeof(self) weakSelf = self;
        A2DownloadOperation *op = [[A2DownloadEngine sharedClient] startRequest:req
            progress:^(int64_t deltaBytes, int64_t totalExpectedBytes) {
                __strong typeof(weakSelf) self = weakSelf;
                if (!self) return;
                dispatch_async(self.queue, ^{
                    [self handleProgressAtIndex:index delta:deltaBytes total:totalExpectedBytes];
                });
            }
            speed:nil
            completion:^(BOOL success, NSError *error) {
                __strong typeof(weakSelf) self = weakSelf;
                if (!self) return;
                dispatch_async(self.queue, ^{
                    [self handleCompletionAtIndex:index success:success error:error];
                });
            }];
        if (op) {
            self.activeOps[@(index)] = op;
        } else {
            [self subtractWeightForIndex:index host:host];
            [self markItemFinished:index success:NO error:[self errorWithMessage:@"下载请求参数无效"]];
        }
    }

    if (self.activeRequestWeight == 0 && self.activeOps.count == 0 &&
        self.activeSegments.count == 0 && self.pending.count == 0 && !self.finished) {
        [self finishSuccess:(self.successCount > 0 || self.batch.items.count == 0) error:self.lastError];
    }
}

- (void)handleProgressAtIndex:(NSInteger)index delta:(int64_t)delta total:(int64_t)total {
    if (self.cancelled || self.finished || [self.finishedItems containsObject:@(index)]) return;
    int64_t itemDone = [self.itemDone[@(index)] longLongValue] + delta;
    if (itemDone < 0) itemDone = 0;
    self.itemDone[@(index)] = @(itemDone);

    self.doneBytes += delta;
    if (self.doneBytes < 0) self.doneBytes = 0;
    if (delta > 0) self.speedBytes += delta;

    if (total > 0 && ![self.countedTotals containsObject:@(index)]) {
        [self.countedTotals addObject:@(index)];
        self.totalBytes += total;
    }
    if (self.doneBytes > self.totalBytes) self.totalBytes = self.doneBytes;
    [self reportProgressThrottled];
}

- (void)subtractWeightForIndex:(NSInteger)index host:(NSString *)host {
    NSInteger weight = [self.launchedWeights[@(index)] integerValue];
    if (weight <= 0) weight = 1;
    [self.launchedWeights removeObjectForKey:@(index)];
    self.activeRequestWeight = MAX(0, self.activeRequestWeight - weight);
    NSInteger hostValue = self.hostWeight[host].integerValue - weight;
    self.hostWeight[host] = @(MAX(0, hostValue));
    A2DownloadBatchItem *item = self.batch.items[index];
    if (item.expectedSize >= self.batch.largeFileThreshold) {
        self.largeRequestWeight = MAX(0, self.largeRequestWeight - weight);
    }
}

- (void)handleCompletionAtIndex:(NSInteger)index success:(BOOL)success error:(NSError *)error {
    if (self.cancelled || self.finished || [self.finishedItems containsObject:@(index)]) return;
    A2DownloadOperation *op = self.activeOps[@(index)];
    [self.activeOps removeObjectForKey:@(index)];
    [self.activeSegments removeObjectForKey:@(index)];
    (void)op;

    A2DownloadBatchItem *item = self.batch.items[index];
    NSString *host = item.candidateURLs.firstObject.host ?: @"";
    [self subtractWeightForIndex:index host:host];

    [self markItemFinished:index success:success error:error];
    if (self.finished) return;
    [self pump];
}

- (void)markItemFinished:(NSInteger)index success:(BOOL)success error:(NSError *)error {
    if ([self.finishedItems containsObject:@(index)]) return;
    [self.finishedItems addObject:@(index)];
    A2DownloadBatchItem *item = self.batch.items[index];
    int64_t itemDone = [self.itemDone[@(index)] longLongValue];
    if (success && item.expectedSize > 0 && itemDone < item.expectedSize) {
        self.doneBytes += (item.expectedSize - itemDone);
        self.itemDone[@(index)] = @(item.expectedSize);
    }
    if (self.doneBytes > self.totalBytes) self.totalBytes = self.doneBytes;

    self.doneCount += 1;
    if (success) {
        self.successCount += 1;
        self.consecutiveFailures = 0;
    } else {
        self.failedCount += 1;
        self.consecutiveFailures += 1;
        self.lastError = error ?: [self errorWithMessage:@"下载失败"];
    }

    // 整批熔断：连续 5 个失败且一个都没成功，直接停掉剩余请求。
    if (self.successCount == 0 && self.consecutiveFailures >= 5) {
        [self abortWithError:[self errorWithMessage:
            [NSString stringWithFormat:@"下载已中止：连续 %lu 个文件失败且没有成功的文件",
             (unsigned long)self.consecutiveFailures]]];
        return;
    }

    void (^event)(A2DownloadBatchItem *, BOOL, NSUInteger, NSUInteger) = self.batch.itemEventBlock;
    if (event) {
        A2DownloadBatchItem *eventItem = item;
        BOOL eventSuccess = success;
        NSUInteger eventDone = self.doneCount;
        NSUInteger eventTotal = self.batch.items.count;
        dispatch_async(dispatch_get_main_queue(), ^{
            event(eventItem, eventSuccess, eventDone, eventTotal);
        });
    }

    if (self.doneCount >= self.batch.items.count) {
        [self finishSuccess:(self.successCount > 0) error:self.lastError];
        return;
    }
    [self reportProgressThrottled];
}

- (NSError *)errorWithMessage:(NSString *)message {
    return [NSError errorWithDomain:A2DownloadErrorDomain
                               code:A2DownloadErrorAllCandidatesExhausted
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"下载失败"}];
}

- (void)reportProgressThrottled {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - self.lastProgressAt < 0.15 && self.progress < 1.0) return;
    self.lastProgressAt = now;
    [self reportProgress];
}

- (void)reportProgress {
    void (^block)(A2DownloadBatchOperation *) = self.progressBlock;
    if (!block) return;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        block(self);
    });
}

- (void)finishSuccess:(BOOL)success error:(NSError *)error {
    if (self.finished) return;
    self.finished = YES;
    [self stopSpeedTimer];
    self.speed = 0;
    [self reportProgress];
    void (^done)(BOOL, NSError *) = self.completionBlock;
    self.completionBlock = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (done) done(success, success ? nil : error);
    });
    [[A2DownloadEngineV2 shared] operationDidFinish:self];
}

- (void)abortWithError:(NSError *)error {
    if (self.finished) return;
    self.cancelled = YES;
    for (A2DownloadOperation *op in self.activeOps.allValues) {
        [[A2DownloadEngine sharedClient] cancelOperation:op];
    }
    for (A2DownloadSegmenter *seg in self.activeSegments.allValues) {
        [seg cancel];
    }
    [self.activeOps removeAllObjects];
    [self.activeSegments removeAllObjects];
    [self.pending removeAllObjects];
    [self finishSuccess:NO error:error];
}

#pragma mark A2DownloadEngineV2 内部

- (void)beginWithProgress:(void (^)(A2DownloadBatchOperation *))progress
               completion:(void (^)(BOOL, NSError *))completion {
    self.progressBlock = progress;
    self.completionBlock = completion;
    [self start];
}

@end

@interface A2DownloadEngineV2 ()
@property (nonatomic, strong) NSMutableSet<A2DownloadBatchOperation *> *operations;
@end

@implementation A2DownloadEngineV2

+ (instancetype)shared {
    static A2DownloadEngineV2 *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[A2DownloadEngineV2 alloc] init];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _operations = [NSMutableSet set];
    return self;
}

+ (BOOL)isEnabled {
    id v = [NSUserDefaults.standardUserDefaults objectForKey:@"A2DownloadEngineV2Enabled"];
    return v ? [v boolValue] : YES;   // 新装默认走 v2；设置页可切回旧引擎
}

+ (void)setEnabled:(BOOL)enabled {
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:@"A2DownloadEngineV2Enabled"];
}

- (A2DownloadBatchOperation *)startBatch:(A2DownloadBatch *)batch
                                 progress:(void (^)(A2DownloadBatchOperation *))progress
                               completion:(void (^)(BOOL, NSError *))completion {
    if (batch.items.count == 0) {
        if (completion) completion(YES, nil);
        return nil;
    }
    A2DownloadBatchOperation *op = [[A2DownloadBatchOperation alloc] initWithBatch:batch];
    @synchronized (self.operations) {
        [self.operations addObject:op];
    }
    [op beginWithProgress:progress completion:completion];
    return op;
}

- (void)cancelBatchOperation:(A2DownloadBatchOperation *)operation {
    if (!operation) return;
    [operation cancelInternal];
}

- (void)operationDidFinish:(A2DownloadBatchOperation *)operation {
    @synchronized (self.operations) {
        [self.operations removeObject:operation];
    }
}

@end
