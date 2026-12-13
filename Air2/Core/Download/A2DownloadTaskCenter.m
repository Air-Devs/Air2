//
//  A2DownloadTaskCenter.m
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
//  见头文件。这里的关键约束：
//    · 任务数组只在内部串行队列上读写；对外通知/回调一律回主线程。
//    · 通知不节流会在逐包进度回调里刷爆 UI，故进度/速度广播做 100ms 节流，
//      状态变化（完成/失败/取消/重试）则立即广播，保证状态不错过。
//    · 完成回调里对「主动取消」要特别处理：引擎取消时也会走 completion，
//      若不拦截会把状态从 Cancelled 覆盖成 Failed。
//

#import "A2DownloadTaskCenter.h"
#import "A2DownloadManifest.h"
#import "A2ModPackInstaller.h"
#import "A2VersionManager.h"
#import "A2Log.h"

NSNotificationName const A2DownloadTasksDidChangeNotification = @"A2DownloadTasksDidChangeNotification";
NSNotificationName const A2DownloadTaskDidFinishNotification = @"A2DownloadTaskDidFinishNotification";
NSString *const A2DownloadTaskDidFinishTaskKey = @"task";

/// 进度/速度通知节流间隔：引擎进度回调很密，逐包广播会拖垮 UI。
static const NSTimeInterval kTaskNotifyThrottle = 0.1;

/// 安装任务种类。
typedef NS_ENUM(NSInteger, A2InstallSpecKind) {
    A2InstallSpecKindGame = 0,
    A2InstallSpecKindModPack,
};

/// 安装任务的原始参数：重试时据此重新创建安装器。
@interface A2InstallSpec : NSObject
@property (nonatomic, assign) A2InstallSpecKind kind;
@property (nonatomic, strong, nullable) A2InstallRequest *request;
@property (nonatomic, copy, nullable) NSString *gameHome;
@property (nonatomic, copy, nullable) NSString *zipPath;
@property (nonatomic, copy, nullable) NSString *versionName;
@property (nonatomic, copy, nullable) void (^gameProgress)(A2InstallStage, double, NSString *);
@property (nonatomic, copy, nullable) void (^packProgress)(double, NSString *);
@property (nonatomic, copy, nullable) void (^completion)(BOOL, NSError *);
@end

@implementation A2InstallSpec
@end

static NSString *A2InstallStageName(A2InstallStage stage) {
    switch (stage) {
        case A2InstallStageFetchManifest:     return @"获取版本清单";
        case A2InstallStageDownloadJSON:      return @"下载版本信息";
        case A2InstallStageDownloadJar:       return @"下载客户端";
        case A2InstallStageDownloadLibraries: return @"下载依赖库";
        case A2InstallStageDownloadAssets:    return @"下载资源文件";
        case A2InstallStageInstallLoader:     return @"安装模组加载器";
        case A2InstallStageFinalize:          return @"完成安装";
        default:                              return @"安装";
    }
}

@interface A2DownloadTaskCenter ()

@property (nonatomic, strong) NSMutableArray<A2DownloadTask *> *tasks;
@property (nonatomic, strong) dispatch_queue_t queue;
/// 任务 ID 的自增序号，仅在 queue 上读写
@property (nonatomic, assign) NSUInteger sequence;
/// 上次广播时间，仅在 queue 上读写
@property (nonatomic, assign) NSTimeInterval lastNotifyTime;
/// taskID → 当前安装器（A2GameInstaller / A2ModPackInstaller），仅在 queue 上读写。
@property (nonatomic, strong) NSMutableDictionary<NSString *, id> *installers;
/// taskID → 安装参数，重试时复用；仅在 queue 上读写。
@property (nonatomic, strong) NSMutableDictionary<NSString *, A2InstallSpec *> *installSpecs;

@end

@implementation A2DownloadTaskCenter

+ (instancetype)shared {
    static A2DownloadTaskCenter *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 注意：这里【不能】发通知。UI 可能在通知回调里首次访问 shared，
        // 若 init 内同步广播就会重入同一个 dispatch_once 而死锁（本项目踩过）。
        shared = [[A2DownloadTaskCenter alloc] init];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _tasks = [NSMutableArray array];
    _installers = [NSMutableDictionary dictionary];
    _installSpecs = [NSMutableDictionary dictionary];
    _queue = dispatch_queue_create("dev.airdevs.air2.download-task-center", DISPATCH_QUEUE_SERIAL);
    return self;
}

#pragma mark - 查询

- (NSArray<A2DownloadTask *> *)allTasks {
    __block NSArray<A2DownloadTask *> *snapshot = nil;
    dispatch_sync(self.queue, ^{
        // 进行中的排前面，组内按创建时间升序 —— UI 直接顺序渲染即可。
        snapshot = [self.tasks sortedArrayUsingComparator:^NSComparisonResult(A2DownloadTask *a, A2DownloadTask *b) {
            BOOL aActive = a.isActive;
            BOOL bActive = b.isActive;
            if (aActive != bActive) {
                return aActive ? NSOrderedAscending : NSOrderedDescending;
            }
            return [a.createdAt compare:b.createdAt];
        }];
    });
    return snapshot;
}

- (NSArray<A2DownloadTask *> *)activeTasks {
    NSMutableArray<A2DownloadTask *> *result = [NSMutableArray array];
    for (A2DownloadTask *task in [self allTasks]) {
        if (task.isActive) [result addObject:task];
    }
    return result;
}

- (NSArray<A2DownloadTask *> *)finishedTasks {
    NSMutableArray<A2DownloadTask *> *result = [NSMutableArray array];
    for (A2DownloadTask *task in [self allTasks]) {
        if (!task.isActive) [result addObject:task];
    }
    return result;
}

#pragma mark - 入队

- (NSString *)enqueueWithTitle:(NSString *)title
                      subtitle:(NSString *)subtitle
                       request:(A2DownloadRequest *)request
                     projectID:(NSString *)projectID
                     versionID:(NSString *)versionID
                        subdir:(NSString *)subdir
                       iconURL:(NSString *)iconURL
                 resourceClass:(NSInteger)resourceClass
               resourceVersion:(NSString *)resourceVersion
                    completion:(void (^)(BOOL, NSError *))completion {
    A2DownloadTask *task = [A2DownloadTask taskWithTitle:title subtitle:subtitle createdAt:[NSDate date]];
    task.request = request;
    task.projectID = projectID;
    task.versionID = versionID;
    task.subdir = subdir;
    task.completion = completion;
    task.state = A2DownloadStateRunning;
    // 资源元信息（图标 / 类型 / 版本）只在入队时定一次，之后界面直接读。
    [task applyResourceMetadataIconURL:iconURL
                         resourceClass:resourceClass
                       resourceVersion:resourceVersion];

    dispatch_sync(self.queue, ^{
        self.sequence += 1;
        task.taskID = [NSString stringWithFormat:@"%.0f-%lu",
                       [NSDate date].timeIntervalSince1970 * 1000, (unsigned long)self.sequence];
        [self.tasks addObject:task];
    });

    [A2Log log:@"download-task: 入队 %@ \"%@\"", task.taskID, title];
    [self startTask:task];
    [self notifyChange];
    return task.taskID;
}

/// 发起一次引擎请求并把句柄挂到任务上（入队与重试共用）。
- (void)startTask:(A2DownloadTask *)task {
    NSString *taskID = task.taskID;
    __weak typeof(self) weakSelf = self;
    A2DownloadOperation *operation =
        [[A2DownloadEngine sharedClient] startRequest:task.request
            progress:^(int64_t deltaBytes, int64_t totalExpectedBytes) {
                [weakSelf handleProgressWithTaskID:taskID deltaBytes:deltaBytes totalBytes:totalExpectedBytes];
            }
            speed:^(int64_t bytesPerSecond) {
                [weakSelf handleSpeedWithTaskID:taskID bytesPerSecond:bytesPerSecond];
            }
            completion:^(BOOL success, NSError *error) {
                [weakSelf handleCompletionWithTaskID:taskID success:success error:error];
            }];
    dispatch_async(self.queue, ^{
        A2DownloadTask *current = [self taskForID:taskID];
        if (current) current.operation = operation;
    });
}

#pragma mark - 引擎回调（内部队列）

- (void)handleProgressWithTaskID:(NSString *)taskID deltaBytes:(int64_t)deltaBytes totalBytes:(int64_t)totalBytes {
    dispatch_async(self.queue, ^{
        A2DownloadTask *task = [self taskForID:taskID];
        if (!task || !task.isActive) return;
        [task applyProgressDelta:deltaBytes totalBytes:totalBytes];
        [self notifyChangeThrottled];
    });
}

- (void)handleSpeedWithTaskID:(NSString *)taskID bytesPerSecond:(int64_t)bytesPerSecond {
    dispatch_async(self.queue, ^{
        A2DownloadTask *task = [self taskForID:taskID];
        if (!task || !task.isActive) return;
        task.speed = (double)bytesPerSecond;
        [self notifyChangeThrottled];
    });
}

- (void)handleCompletionWithTaskID:(NSString *)taskID success:(BOOL)success error:(NSError *)error {
    dispatch_async(self.queue, ^{
        A2DownloadTask *task = [self taskForID:taskID];
        if (!task) return;

        // 主动取消时引擎也会回调一次；状态已是 Cancelled，不能被覆盖成 Failed。
        if (task.state == A2DownloadStateCancelled) {
            task.operation = nil;
            task.completion = nil;
            return;
        }

        task.operation = nil;
        task.speed = 0;
        if (success) {
            task.state = A2DownloadStateCompleted;
            [self recordManifestForTask:task];
            [A2Log log:@"download-task: 完成 %@ \"%@\"", taskID, task.title];
        } else {
            task.state = A2DownloadStateFailed;
            task.errorMessage = error.localizedDescription;
            [A2Log log:@"download-task: 失败 %@ \"%@\" - %@",
                  taskID, task.title, error.localizedDescription ?: @"未知错误"];
        }

        void (^done)(BOOL, NSError *) = task.completion;
        task.completion = nil;
        NSError *finalError = error;

        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:A2DownloadTasksDidChangeNotification
                                                              object:self];
            [NSNotificationCenter.defaultCenter postNotificationName:A2DownloadTaskDidFinishNotification
                                                              object:self
                                                            userInfo:@{ A2DownloadTaskDidFinishTaskKey: task }];
            if (done) done(success, finalError);
        });
    });
}

/// 成功后回写已下载清单（元信息不全则跳过）。
- (void)recordManifestForTask:(A2DownloadTask *)task {
    if (task.projectID.length == 0 || task.versionID.length == 0 || task.subdir.length == 0) return;
    NSString *fileName = task.request.destinationPath.lastPathComponent;
    if (fileName.length == 0) return;
    [[A2DownloadManifest shared] recordDownloadWithProjectID:task.projectID
                                                  versionID:task.versionID
                                                   fileName:fileName
                                                     subdir:task.subdir];
}

#pragma mark - 安装任务

- (NSString *)enqueueGameInstallWithTitle:(NSString *)title
                                 subtitle:(NSString *)subtitle
                                  request:(A2InstallRequest *)request
                          resourceVersion:(NSString *)resourceVersion
                                 progress:(void (^)(A2InstallStage, double, NSString *))progress
                               completion:(void (^)(BOOL, NSError *))completion {
    A2InstallSpec *spec = [[A2InstallSpec alloc] init];
    spec.kind = A2InstallSpecKindGame;
    spec.request = request;
    spec.gameHome = request.gameHome;
    spec.gameProgress = progress;
    spec.completion = completion;
    return [self enqueueInstallTaskWithTitle:title
                                    subtitle:subtitle
                             resourceVersion:resourceVersion
                                        spec:spec];
}

- (NSString *)enqueueModPackInstallWithTitle:(NSString *)title
                                    subtitle:(NSString *)subtitle
                                     zipPath:(NSString *)zipPath
                                 versionName:(NSString *)versionName
                             resourceVersion:(NSString *)resourceVersion
                                    progress:(void (^)(double, NSString *))progress
                                  completion:(void (^)(BOOL, NSError *))completion {
    A2InstallSpec *spec = [[A2InstallSpec alloc] init];
    spec.kind = A2InstallSpecKindModPack;
    spec.zipPath = zipPath;
    spec.versionName = versionName;
    spec.gameHome = A2VersionManager.shared.gameHome;
    spec.packProgress = progress;
    spec.completion = completion;
    return [self enqueueInstallTaskWithTitle:title
                                    subtitle:subtitle
                             resourceVersion:resourceVersion
                                        spec:spec];
}

- (NSString *)enqueueInstallTaskWithTitle:(NSString *)title
                                 subtitle:(NSString *)subtitle
                          resourceVersion:(NSString *)resourceVersion
                                     spec:(A2InstallSpec *)spec {
    A2DownloadTask *task = [A2DownloadTask taskWithTitle:title subtitle:subtitle createdAt:[NSDate date]];
    task.kind = A2DownloadTaskKindInstall;
    task.state = A2DownloadStateRunning;
    [task applyResourceMetadataIconURL:nil
                         resourceClass:A2DownloadResourceClassUnknown
                       resourceVersion:resourceVersion];

    dispatch_sync(self.queue, ^{
        self.sequence += 1;
        task.taskID = [NSString stringWithFormat:@"%.0f-%lu",
                       [NSDate date].timeIntervalSince1970 * 1000, (unsigned long)self.sequence];
        [self.tasks addObject:task];
        self.installSpecs[task.taskID] = spec;
    });

    NSString *taskID = task.taskID;
    [A2Log log:@"download-task: 安装入队 %@ \"%@\"", taskID, title];
    [self startInstallTaskWithID:taskID];
    [self notifyChange];
    return taskID;
}

/// 创建安装器并启动；重试也走这里（会重新建一个安装器）。
- (void)startInstallTaskWithID:(NSString *)taskID {
    dispatch_async(self.queue, ^{
        A2DownloadTask *task = [self taskForID:taskID];
        A2InstallSpec *spec = self.installSpecs[taskID];
        if (!task || !spec || task.state != A2DownloadStateRunning) return;

        __weak typeof(self) weakSelf = self;
        if (spec.kind == A2InstallSpecKindGame) {
            A2GameInstaller *installer = [[A2GameInstaller alloc] init];
            self.installers[taskID] = installer;
            // 安装页可能还开着：把同一份进度也转给它（页面已销毁时 block 内部 weakSelf 自然为空）。
            void (^pageProgress)(A2InstallStage, double, NSString *) = spec.gameProgress;
            [installer install:spec.request
                      progress:^(A2InstallStage stage, double progress, NSString *message) {
                if (pageProgress) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        pageProgress(stage, progress, message);
                    });
                }
                [weakSelf handleGameInstallProgressWithTaskID:taskID
                                                        stage:stage
                                                     progress:progress
                                                      message:message];
            } completion:^(BOOL success, NSError *error) {
                [weakSelf handleInstallCompletionWithTaskID:taskID success:success error:error];
            }];
        } else {
            A2ModPackInstaller *installer = [[A2ModPackInstaller alloc] init];
            self.installers[taskID] = installer;
            void (^pageProgress)(double, NSString *) = spec.packProgress;
            [installer installPackAtPath:spec.zipPath
                             versionName:spec.versionName
                                gameHome:spec.gameHome ?: @""
                                progress:^(double progress, NSString *message) {
                if (pageProgress) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        pageProgress(progress, message);
                    });
                }
                [weakSelf handlePackInstallProgressWithTaskID:taskID
                                                     progress:progress
                                                      message:message];
            } completion:^(BOOL success, NSError *error) {
                [weakSelf handleInstallCompletionWithTaskID:taskID success:success error:error];
            }];
        }
    });
}

- (void)handleGameInstallProgressWithTaskID:(NSString *)taskID
                                      stage:(A2InstallStage)stage
                                   progress:(double)progress
                                    message:(NSString *)message {
    double stageProgress = MAX(0.0, MIN(1.0, progress));
    double overall = ((double)stage + stageProgress) / (double)A2InstallStageCount;
    NSString *detail = message.length
        ? message
        : [NSString stringWithFormat:@"%@ %.0f%%", A2InstallStageName(stage), stageProgress * 100];
    dispatch_async(self.queue, ^{
        A2DownloadTask *task = [self taskForID:taskID];
        if (!task || !task.isActive || task.kind != A2DownloadTaskKindInstall) return;
        [task applyInstallProgress:overall message:detail];
        [self notifyChangeThrottled];
    });
}

- (void)handlePackInstallProgressWithTaskID:(NSString *)taskID
                                   progress:(double)progress
                                    message:(NSString *)message {
    double overall = MAX(0.0, MIN(1.0, progress));
    dispatch_async(self.queue, ^{
        A2DownloadTask *task = [self taskForID:taskID];
        if (!task || !task.isActive || task.kind != A2DownloadTaskKindInstall) return;
        [task applyInstallProgress:overall message:message];
        [self notifyChangeThrottled];
    });
}

- (void)handleInstallCompletionWithTaskID:(NSString *)taskID
                                  success:(BOOL)success
                                    error:(NSError *)error {
    dispatch_async(self.queue, ^{
        A2DownloadTask *task = [self taskForID:taskID];
        if (!task) return;

        A2InstallSpec *spec = self.installSpecs[taskID];
        self.installers[taskID] = nil;

        // 主动取消后安装器仍可能回调一次完成；保留 Cancelled，不覆盖。
        if (task.state == A2DownloadStateCancelled) return;

        task.speed = 0;
        if (success) {
            task.state = A2DownloadStateCompleted;
            [task applyInstallProgress:1.0 message:@"安装完成"];
            [A2Log log:@"download-task: 安装完成 %@ \"%@\"", taskID, task.title];
        } else {
            task.state = A2DownloadStateFailed;
            task.errorMessage = error.localizedDescription ?: @"安装失败";
            [A2Log log:@"download-task: 安装失败 %@ \"%@\" - %@",
                  taskID, task.title, task.errorMessage ?: @"未知错误"];
        }

        void (^done)(BOOL, NSError *) = spec.completion;
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:A2DownloadTasksDidChangeNotification
                                                              object:self];
            [NSNotificationCenter.defaultCenter postNotificationName:A2DownloadTaskDidFinishNotification
                                                              object:self
                                                            userInfo:@{ A2DownloadTaskDidFinishTaskKey: task }];
            if (done) done(success, error);
        });
    });
}

#pragma mark - 暂停 / 重试 / 取消

- (void)togglePauseTaskWithID:(NSString *)taskID {
    dispatch_async(self.queue, ^{
        A2DownloadTask *task = [self taskForID:taskID];
        if (!task || task.kind == A2DownloadTaskKindInstall) return;
        A2DownloadOperation *operation = task.operation;
        if (!operation) return;

        A2DownloadEngine *engine = [A2DownloadEngine sharedClient];
        if (task.state == A2DownloadStateRunning) {
            [engine pauseOperation:operation];
            task.state = A2DownloadStatePaused;
            task.speed = 0;
            [A2Log log:@"download-task: 暂停 %@", taskID];
        } else if (task.state == A2DownloadStatePaused) {
            [engine resumeOperation:operation];
            task.state = A2DownloadStateRunning;
            [A2Log log:@"download-task: 继续 %@", taskID];
        } else {
            return;
        }
        [self notifyChange];
    });
}

- (void)retryTaskWithID:(NSString *)taskID {
    dispatch_async(self.queue, ^{
        A2DownloadTask *task = [self taskForID:taskID];
        if (!task) return;
        if (task.state != A2DownloadStateFailed && task.state != A2DownloadStateCancelled) return;

        if (task.kind == A2DownloadTaskKindInstall) {
            task.errorMessage = nil;
            task.speed = 0;
            task.state = A2DownloadStateRunning;
            [task applyInstallProgress:0 message:@"准备重试"];
            [A2Log log:@"download-task: 重试安装 %@ \"%@\"", taskID, task.title];
            [self startInstallTaskWithID:taskID];
            [self notifyChange];
            return;
        }

        if (!task.request) return;
        task.errorMessage = nil;
        task.speed = 0;
        task.state = A2DownloadStateRunning;
        [A2Log log:@"download-task: 重试 %@ \"%@\"", taskID, task.title];
        // 重试即新建一次引擎请求替换旧句柄（旧句柄在结束时已置空）。
        [self startTask:task];
        [self notifyChange];
    });
}

- (void)cancelTaskWithID:(NSString *)taskID {
    dispatch_async(self.queue, ^{
        A2DownloadTask *task = [self taskForID:taskID];
        if (!task) return;
        if (task.state != A2DownloadStateRunning && task.state != A2DownloadStatePaused) return;

        if (task.kind == A2DownloadTaskKindInstall) {
            id installer = self.installers[taskID];
            self.installers[taskID] = nil;
            task.state = A2DownloadStateCancelled;
            task.speed = 0;
            if ([installer respondsToSelector:@selector(cancel)]) {
                [installer cancel];
            }
            [A2Log log:@"download-task: 取消安装 %@ \"%@\"", taskID, task.title];
            [self notifyChange];
            return;
        }

        A2DownloadOperation *operation = task.operation;
        // 先落 Cancelled 再通知引擎：引擎取消会回调 completion，
        // 届时状态已是 Cancelled，完成回调会据此忽略，避免被改成 Failed。
        task.operation = nil;
        task.state = A2DownloadStateCancelled;
        task.speed = 0;
        if (operation) {
            [[A2DownloadEngine sharedClient] cancelOperation:operation];
        }
        [A2Log log:@"download-task: 取消 %@ \"%@\"", taskID, task.title];
        [self notifyChange];
    });
}

- (void)clearFinishedTasks {
    dispatch_async(self.queue, ^{
        NSMutableArray<A2DownloadTask *> *kept = [NSMutableArray array];
        for (A2DownloadTask *task in self.tasks) {
            if (task.isActive) [kept addObject:task];
        }
        [self.tasks setArray:kept];
        [self notifyChange];
    });
}

#pragma mark - 通知

/// 广播任务集合变化。始终回主线程，UI 订阅方可直接刷新。
- (void)notifyChange {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:A2DownloadTasksDidChangeNotification
                                                          object:self];
    });
}

/// 节流版广播，仅在 queue 上调用（lastNotifyTime 受 queue 保护）。
- (void)notifyChangeThrottled {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - self.lastNotifyTime < kTaskNotifyThrottle) return;
    self.lastNotifyTime = now;
    [self notifyChange];
}

#pragma mark - 工具

- (nullable A2DownloadTask *)taskForID:(NSString *)taskID {
    for (A2DownloadTask *task in self.tasks) {
        if ([task.taskID isEqualToString:taskID]) return task;
    }
    return nil;
}

@end
