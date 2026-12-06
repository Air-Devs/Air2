//
//  A2ImagePreviewViewController.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2ImagePreviewViewController.h"
#import "A2Metrics.h"

@interface A2ImagePreviewViewController ()
@property (nonatomic, copy) NSString *imagePath;
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) UILabel *missingLabel;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UIButton *closeButton;
@property (nonatomic, strong) UIButton *shareButton;
@end

@implementation A2ImagePreviewViewController

// 与头文件 NS_UNAVAILABLE 对应（声明/实现一致性检查要求有实现）。
- (instancetype)initWithNibName:(nullable NSString *)nameOrNil bundle:(nullable NSBundle *)nibOrNil {
    return nil;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    return nil;
}

- (instancetype)init {
    return nil;
}

- (instancetype)initWithImagePath:(NSString *)imagePath {
    self = [super initWithNibName:nil bundle:nil];
    if (!self) {
        return nil;
    }
    _imagePath = [imagePath copy];
    self.modalPresentationStyle = UIModalPresentationFullScreen;
    return self;
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    // scrim 底：全屏媒体观看器固定用近黑，不跟主题走（MD3 scrim 规格）。
    self.view.backgroundColor = [UIColor colorWithWhite:0.06 alpha:1.0];

    _imageView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _imageView.translatesAutoresizingMaskIntoConstraints = NO;
    _imageView.contentMode = UIViewContentModeScaleAspectFit;
    [self.view addSubview:_imageView];

    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.translatesAutoresizingMaskIntoConstraints = NO;
    _spinner.color = UIColor.whiteColor;
    _spinner.hidesWhenStopped = YES;
    [self.view addSubview:_spinner];

    _missingLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _missingLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _missingLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    _missingLabel.textColor = [UIColor colorWithWhite:0.8 alpha:1.0];
    _missingLabel.textAlignment = NSTextAlignmentCenter;
    _missingLabel.numberOfLines = 0;
    _missingLabel.text = @"图片已不存在";
    _missingLabel.hidden = YES;
    [self.view addSubview:_missingLabel];

    _closeButton = [self makeScrimButtonWithSymbol:@"xmark" action:@selector(handleClose)];
    _closeButton.accessibilityLabel = @"关闭";
    [self.view addSubview:_closeButton];

    _shareButton = [self makeScrimButtonWithSymbol:@"square.and.arrow.up" action:@selector(handleShare)];
    _shareButton.accessibilityLabel = @"分享";
    [self.view addSubview:_shareButton];

    [NSLayoutConstraint activateConstraints:@[
        [_imageView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_imageView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_imageView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_imageView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],

        [_spinner.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_spinner.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],

        [_missingLabel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_missingLabel.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],

        [_closeButton.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor
                                                   constant:A2SpaceL],
        [_closeButton.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor
                                               constant:A2SpaceS],
        [_closeButton.widthAnchor constraintEqualToConstant:A2MinTouchTarget],
        [_closeButton.heightAnchor constraintEqualToConstant:A2MinTouchTarget],

        [_shareButton.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor
                                                    constant:-A2SpaceL],
        [_shareButton.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor
                                               constant:A2SpaceS],
        [_shareButton.widthAnchor constraintEqualToConstant:A2MinTouchTarget],
        [_shareButton.heightAnchor constraintEqualToConstant:A2MinTouchTarget],
    ]];

    [self loadImage];
}

- (UIButton *)makeScrimButtonWithSymbol:(NSString *)symbol action:(SEL)action {
    UIImageSymbolConfiguration *config =
        [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightSemibold];
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button setImage:[UIImage systemImageNamed:symbol withConfiguration:config]
            forState:UIControlStateNormal];
    button.tintColor = UIColor.whiteColor;
    button.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    button.layer.cornerRadius = A2MinTouchTarget / 2.0;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

/// 原图可能有几 MB：后台解码，主线程只赋值，避免进页面卡一下。
- (void)loadImage {
    [self.spinner startAnimating];
    NSString *path = self.imagePath;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *image = [UIImage imageWithContentsOfFile:path];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (self == nil) {
                return;
            }
            [self.spinner stopAnimating];
            if (image == nil) {
                self.missingLabel.hidden = NO;
                self.shareButton.hidden = YES;
                return;
            }
            self.imageView.image = image;
        });
    });
}

#pragma mark - 动作

- (void)handleClose {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)handleShare {
    if (![[NSFileManager defaultManager] fileExistsAtPath:self.imagePath]) {
        [self handleClose];
        return;
    }
    NSURL *url = [NSURL fileURLWithPath:self.imagePath];
    UIActivityViewController *activity =
        [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
    // iPad 上必须给 popover 锚点，否则 UIKit 直接抛异常。
    activity.popoverPresentationController.sourceView = self.shareButton;
    activity.popoverPresentationController.sourceRect = self.shareButton.bounds;
    [self presentViewController:activity animated:YES completion:nil];
}

@end
