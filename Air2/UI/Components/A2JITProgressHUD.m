//  A2JITProgressHUD.m
//  Air2 —— 极简进度 HUD

#import "A2JITProgressHUD.h"

@interface A2JITProgressHUD ()
@property (nonatomic, strong) UIView *card;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UIProgressView *bar;
@end

@implementation A2JITProgressHUD

+ (instancetype)shared {
    static A2JITProgressHUD *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[A2JITProgressHUD alloc] init]; });
    return s;
}

- (instancetype)init {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        self.backgroundColor = [UIColor colorWithWhite:0 alpha:0.35];
        self.userInteractionEnabled = YES;   // 覆盖层：等的时候别让用户点到下面

        _card = [[UIView alloc] init];
        _card.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.96];
        _card.layer.cornerRadius = 16;
        [self addSubview:_card];

        _titleLabel = [[UILabel alloc] init];
        _titleLabel.textColor = [UIColor whiteColor];
        _titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        _titleLabel.textAlignment = NSTextAlignmentCenter;
        [_card addSubview:_titleLabel];

        _bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        _bar.progressTintColor = [UIColor systemTealColor];
        [_card addSubview:_bar];

        _detailLabel = [[UILabel alloc] init];
        _detailLabel.textColor = [UIColor colorWithWhite:1 alpha:0.75];
        _detailLabel.font = [UIFont systemFontOfSize:12];
        _detailLabel.textAlignment = NSTextAlignmentCenter;
        _detailLabel.numberOfLines = 2;
        [_card addSubview:_detailLabel];

        for (UIView *v in @[_card, _titleLabel, _bar, _detailLabel]) v.translatesAutoresizingMaskIntoConstraints = NO;
        UILayoutGuide *g = self.safeAreaLayoutGuide;
        [NSLayoutConstraint activateConstraints:@[
            [_card.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [_card.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_card.widthAnchor constraintEqualToConstant:280],

            [_titleLabel.topAnchor constraintEqualToAnchor:_card.topAnchor constant:18],
            [_titleLabel.leadingAnchor constraintEqualToAnchor:_card.leadingAnchor constant:16],
            [_titleLabel.trailingAnchor constraintEqualToAnchor:_card.trailingAnchor constant:-16],

            [_bar.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:14],
            [_bar.leadingAnchor constraintEqualToAnchor:_card.leadingAnchor constant:20],
            [_bar.trailingAnchor constraintEqualToAnchor:_card.trailingAnchor constant:-20],

            [_detailLabel.topAnchor constraintEqualToAnchor:_bar.bottomAnchor constant:10],
            [_detailLabel.leadingAnchor constraintEqualToAnchor:_card.leadingAnchor constant:16],
            [_detailLabel.trailingAnchor constraintEqualToAnchor:_card.trailingAnchor constant:-16],
            [_detailLabel.bottomAnchor constraintEqualToAnchor:_card.bottomAnchor constant:-16],
        ]];
        (void) g;
    }
    return self;
}

- (void)attachToKeyWindow {
    if (self.superview != nil) return;
    UIWindow *w = UIApplication.sharedApplication.keyWindow;
    if (w == nil) {
        for (UIWindow *cand in UIApplication.sharedApplication.windows) { w = cand; break; }
    }
    if (w == nil) return;
    self.frame = w.bounds;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [w addSubview:self];
    [w bringSubviewToFront:self];
}

- (void)showWithTitle:(NSString *)title {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self showWithTitle:title]; });
        return;
    }
    [self attachToKeyWindow];
    self.hidden = NO;
    self.titleLabel.text = title;
    self.detailLabel.text = @"";
    self.bar.progress = 0;
}

- (void)updateProgress:(double)progress detail:(NSString *)detail {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self updateProgress:progress detail:detail]; });
        return;
    }
    self.bar.progress = (float)MAX(0.0, MIN(1.0, progress));
    if (detail.length) self.detailLabel.text = detail;
}

- (void)updateDetail:(NSString *)detail {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self updateDetail:detail]; });
        return;
    }
    self.detailLabel.text = detail ?: @"";
}

- (void)hide {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self hide]; });
        return;
    }
    [self removeFromSuperview];
}

@end
