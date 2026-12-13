//
//  A2RootViewController.m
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
//  根容器 —— 承载导航栈与全局浮层（任务抽屉）。
//  同时负责方向锁定，保证从启动器到游戏全程横屏。
//

#import "A2RootViewController.h"
#import "A2LauncherViewController.h"
#import "A2NavigationController.h"
#import "A2TaskDrawer.h"
#import "A2TaskProgressView.h"
#import "A2DownloadTaskCenter.h"
#import "A2Toast.h"
#import "A2ThemeManager.h"
#import "A2Metrics.h"
#import "A2Log.h"
#import <UserNotifications/UserNotifications.h>


@interface A2RootViewController () <UNUserNotificationCenterDelegate>
@property (nonatomic, strong) A2NavigationController *nav;
@property (nonatomic, strong) A2LauncherViewController *launcher;
@property (nonatomic, strong) A2TaskDrawer *taskDrawer;
@property (nonatomic, strong) UIView *surfaceBackdrop;
/// 抽屉内每个下载任务对应的卡片，按 taskID 索引，用于增量增删改。
@property (nonatomic, strong) NSMutableDictionary<NSString *, A2TaskProgressView *> *taskViews;
/// 本次启动是否已经请求过通知权限（系统只会弹一次，避免反复请求）。
@property (nonatomic, assign) BOOL notificationAuthRequested;
@end

@implementation A2RootViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    // 主题的表面色作为最底层，卡片与背景浮在它上面
    self.view.backgroundColor = A2ThemeManager.shared.scheme.cSurface;

    _launcher = [[A2LauncherViewController alloc] init];
    _nav = [[A2NavigationController alloc] initWithRootViewController:_launcher];
    _nav.view.translatesAutoresizingMaskIntoConstraints = NO;
    _nav.view.backgroundColor = UIColor.clearColor;

    [self addChildViewController:_nav];
    [self.view addSubview:_nav.view];
    [NSLayoutConstraint activateConstraints:@[
        [_nav.view.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_nav.view.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_nav.view.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_nav.view.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];
    [_nav didMoveToParentViewController:self];

    [self setupTaskDrawer];
    [self applyTheme];

    [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(applyTheme)
                                              name:A2ThemeDidChangeNotification
                                            object:nil];
    // 下载任务变化时刷新抽屉（进度、暂停/完成）
    [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(handleDownloadTasksChanged:)
                                              name:A2DownloadTasksDidChangeNotification
                                            object:nil];
    // 任务完成/失败 → 全局轻提示（下载和安装共用）
    [NSNotificationCenter.defaultCenter addObserver:self
                                          selector:@selector(handleDownloadTaskFinished:)
                                              name:A2DownloadTaskDidFinishNotification
                                            object:nil];
    [UNUserNotificationCenter currentNotificationCenter].delegate = self;
    [self syncDownloadTasks];
    [self setNeedsStatusBarAppearanceUpdate];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

#pragma mark - 系统外观变化

/// 系统亮暗切换时，通知全应用重新取色。
///
/// 为什么必须显式处理：
/// 我们的色板是按 isDark 解析具体色值的，不是 UIColor 动态颜色，
/// 所以系统切换外观不会自动更新已渲染的视图。
/// 不处理的话，用户在系统设置里切暗色，App 界面不变
///（要杀进程重启才生效）。
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];

    if (previousTraitCollection &&
        previousTraitCollection.userInterfaceStyle == self.traitCollection.userInterfaceStyle) {
        return;   // 外观没变，不处理
    }

    // 走和「用户手动切主题」同一条路径，保证行为一致
    [A2ThemeManager.shared notifyThemeChanged];
    [self applyTheme];
}

#pragma mark - 任务抽屉

- (void)setupTaskDrawer {
    _taskViews = [NSMutableDictionary dictionary];

    _taskDrawer = [[A2TaskDrawer alloc] initWithFrame:CGRectZero];
    [self.view addSubview:_taskDrawer];

    NSLayoutConstraint *height = [_taskDrawer.heightAnchor constraintEqualToConstant:56];
    _taskDrawer.heightConstraint = height;

    [NSLayoutConstraint activateConstraints:@[
        [_taskDrawer.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_taskDrawer.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_taskDrawer.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        height,
    ]];

    // 无任务时收起在屏幕外
    _taskDrawer.alpha = 0;
    _taskDrawer.transform = CGAffineTransformMakeTranslation(0, 86);


}

#pragma mark - 下载任务 → 抽屉

- (void)handleDownloadTaskFinished:(NSNotification *)note {
    A2DownloadTask *task = note.userInfo[A2DownloadTaskDidFinishTaskKey];
    if (!task) return;
    BOOL install = (task.kind == A2DownloadTaskKindInstall);
    NSString *prefix = nil;
    if (task.state == A2DownloadStateCompleted) {
        prefix = install ? @"安装完成" : @"下载完成";
    } else if (task.state == A2DownloadStateFailed) {
        prefix = install ? @"安装失败" : @"下载失败";
    }
    if (!prefix) return;

    NSString *body = task.title ?: @"";
    if (task.state == A2DownloadStateFailed && task.errorMessage.length > 0) {
        body = [NSString stringWithFormat:@"%@：%@", body, task.errorMessage];
    }

    // 前台用 Toast（不打断当前操作）；退到后台/锁屏时用系统本地通知。
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
        UIView *host = self.view.window ?: self.view;
        [A2Toast show:[NSString stringWithFormat:@"%@：%@", prefix, body] inView:host];
    } else {
        [self postLocalNotificationWithTitle:prefix body:body taskID:task.taskID];
    }
}

#pragma mark - 本地通知

- (void)requestNotificationAuthorizationIfNeeded {
    if (self.notificationAuthRequested) return;
    self.notificationAuthRequested = YES;

    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    __weak typeof(self) weakSelf = self;
    [center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (settings.authorizationStatus != UNAuthorizationStatusNotDetermined) {
            [A2Log log:@"[A2-NOTIFY] 通知权限已有 status=%ld", (long)settings.authorizationStatus];
            return;
        }
        [center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert |
                                                 UNAuthorizationOptionSound |
                                                 UNAuthorizationOptionBadge)
                              completionHandler:^(BOOL granted, NSError *error) {
            [A2Log log:@"[A2-NOTIFY] 请求通知权限 granted=%d err=%@",
                        granted, error.localizedDescription ?: @"-"];
        }];
    }];
}

- (void)postLocalNotificationWithTitle:(NSString *)title
                                  body:(NSString *)body
                                taskID:(NSString *)taskID {
    UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
    content.title = title ?: @"Air2";
    content.body = body ?: @"";
    content.sound = [UNNotificationSound defaultSound];
    if (taskID.length > 0) {
        content.userInfo = @{ @"taskID": taskID };
    }

    NSString *identifier = taskID.length > 0
        ? [NSString stringWithFormat:@"a2.download.%@", taskID]
        : [NSString stringWithFormat:@"a2.download.%@", NSUUID.UUID.UUIDString];
    UNNotificationRequest *request =
        [UNNotificationRequest requestWithIdentifier:identifier content:content trigger:nil];
    [[UNUserNotificationCenter currentNotificationCenter]
        addNotificationRequest:request
             withCompletionHandler:^(NSError *error) {
        if (error) {
            [A2Log log:@"[A2-NOTIFY] 本地通知发送失败 %@", error.localizedDescription];
        }
    }];
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completionHandler {
    if (@available(iOS 14.0, *)) {
        completionHandler(UNNotificationPresentationOptionBanner |
                          UNNotificationPresentationOptionSound);
    } else {
        completionHandler(UNNotificationPresentationOptionAlert |
                          UNNotificationPresentationOptionSound);
    }
}

- (void)handleDownloadTasksChanged:(NSNotification *)note {
    // 通知可能来自后台线程，统一回主线程刷新
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self syncDownloadTasks]; });
        return;
    }
    [self syncDownloadTasks];
}

/// 把任务中心的「进行中」任务同步进抽屉：新增补卡、已有更新、消失移除。
/// 只展示 Running/Paused —— 已结束的任务留在「任务」页，避免浮层越堆越多。
- (void)syncDownloadTasks {
    NSArray<A2DownloadTask *> *tasks = [[A2DownloadTaskCenter shared] activeTasks];
    // 第一次真正有下载/安装任务时再请求，避免冷启动就弹权限框。
    if (tasks.count > 0) {
        [self requestNotificationAuthorizationIfNeeded];
    }

    NSMutableSet<NSString *> *liveIDs = [NSMutableSet setWithCapacity:tasks.count];
    for (A2DownloadTask *task in tasks) {
        [liveIDs addObject:task.taskID];

        A2TaskProgressView *view = _taskViews[task.taskID];
        if (!view) {
            view = [[A2TaskProgressView alloc] initWithTitle:task.title subtitle:task.subtitle];
            __weak typeof(self) weakSelf = self;
            NSString *taskID = task.taskID;
            view.onTogglePause = ^{
                __strong typeof(weakSelf) self = weakSelf;
                if (!self) return;
                [A2Log log:@"download: 抽屉切换暂停 %@", taskID];
                [[A2DownloadTaskCenter shared] togglePauseTaskWithID:taskID];
            };
            _taskViews[taskID] = view;
            [_taskDrawer addTaskView:view];
        }
        view.allowsPause = (task.kind != A2DownloadTaskKindInstall);
        view.state = [self uiStateForEngineState:task.state];
        view.speedText = [task speedText];
        // ★animated:NO★：任务中心 100ms 广播一次，每次都起一个 0.35s 的弹簧 ⇒
        // 动画被反复重启、进度条一直在追目标。10Hz 直接落位已经够连贯，
        // 与下载任务页（A2DownloadApplyTaskToProgressRow）同一口径。
        [view setProgress:(CGFloat)task.progress animated:NO];
    }

    // 已不在进行中的任务（完成/失败/取消）从抽屉移除
    for (NSString *taskID in [_taskViews.allKeys copy]) {
        if ([liveIDs containsObject:taskID]) continue;
        [_taskDrawer removeTaskView:_taskViews[taskID]];
        [_taskViews removeObjectForKey:taskID];
    }

    A2DownloadTask *head = tasks.firstObject;
    if (head) {
        [_taskDrawer setSummaryTitle:head.title
                            progress:(CGFloat)head.progress
                               speed:[head speedText]];
    }

}

/// 引擎态 → 抽屉卡片态。抽屉不展示已取消，这里不会收到 Cancelled。
- (A2TaskState)uiStateForEngineState:(A2DownloadState)state {
    switch (state) {
        case A2DownloadStateRunning:   return A2TaskStateRunning;
        case A2DownloadStatePaused:    return A2TaskStatePaused;
        case A2DownloadStateCompleted: return A2TaskStateCompleted;
        case A2DownloadStateFailed:
        case A2DownloadStateCancelled:
        default:                       return A2TaskStateFailed;
    }
}

#pragma mark - 主题

- (void)applyTheme {
    self.view.backgroundColor = A2ThemeManager.shared.scheme.cSurface;
}

#pragma mark - 方向与状态栏

/// 横屏下状态栏本来就不显示，直接隐藏，把空间还给内容
- (BOOL)prefersStatusBarHidden {
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskLandscape;
}

- (BOOL)shouldAutorotate {
    return NO;
}

@end
