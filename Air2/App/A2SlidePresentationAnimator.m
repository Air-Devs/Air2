//
//  A2SlidePresentationAnimator.m
//  Air2
//

#import "A2SlidePresentationAnimator.h"
#import "A2Metrics.h"

@interface A2SlidePresentationAnimator ()
@property (nonatomic, weak) UIView *zoomSource;   // 非空 ⇒ 走"从来源放大"
@end

@implementation A2SlidePresentationAnimator

// 转场动画器每次转场新建一个实例（见 A2SlideTransitionDelegate），不再有 +shared 单例：
// presenting / zoomSource 是可变状态，并发转场时共享实例会互相覆盖。

- (NSTimeInterval)transitionDuration:(id<UIViewControllerContextTransitioning>)ctx {
    // ★「减弱动态效果」★ 与 A2NavigationController 的转场同一口径。
    if (A2ReduceMotionEnabled()) return 0.01;
    return self.presenting ? 0.35 : 0.30;
}

- (void)animateTransition:(id<UIViewControllerContextTransitioning>)ctx {
    UIView *container = ctx.containerView;
    UIViewController *fromVC = [ctx viewControllerForKey:UITransitionContextFromViewControllerKey];
    UIViewController *toVC   = [ctx viewControllerForKey:UITransitionContextToViewControllerKey];
    UIView *fromView = fromVC.view;
    UIView *toView   = toVC.view;
    const CGFloat w = container.bounds.size.width;
    const CGFloat h = container.bounds.size.height;

    if (self.presenting) {
        // ★有来源 ⇒ 从来源的位置/大小长出来（iOS 桌面观感）★
        // 时长统一走 transitionDuration:（含「减弱动态效果」与动画速度偏好），
        // 原来这里是写死的 0.36，与 transitionDuration: 返回的 0.35 对不上。
        const NSTimeInterval dur = [self transitionDuration:ctx];
        UIView *src = self.zoomSource;
        if (src != nil && src.window != nil) {
            // ★起点 = 被按控件的中心，固定 34pt 圆★
            const CGFloat d = 34.0;
            CGPoint c = [src.superview convertPoint:src.center toView:container];
            CGRect r = CGRectMake(c.x - d / 2.0, c.y - d / 2.0, d, d);
            {
                // ★遮罩扩张★ 内容不缩放，从图标/按钮那一小块揭开成整页
                toView.frame = container.bounds;
                [container addSubview:toView];
                // ★遮罩用 frame+cornerRadius 动画★（path 补间在圆→矩形时会变成不规则四边形）
                CALayer *mask = [CALayer layer];
                mask.backgroundColor = UIColor.blackColor.CGColor;
                CGRect startInView = [container convertRect:r toView:toView];
                mask.frame = startInView;
                mask.cornerRadius = MIN(r.size.width, r.size.height) / 2.0;
                toView.layer.mask = mask;
                CGRect endInView = toView.bounds;
                CABasicAnimation *ab = [CABasicAnimation animationWithKeyPath:@"bounds"];
                ab.fromValue = [NSValue valueWithCGRect:startInView];
                ab.toValue   = [NSValue valueWithCGRect:endInView];
                CABasicAnimation *ap = [CABasicAnimation animationWithKeyPath:@"position"];
                ap.fromValue = [NSValue valueWithCGPoint:CGPointMake(CGRectGetMidX(startInView), CGRectGetMidY(startInView))];
                ap.toValue   = [NSValue valueWithCGPoint:CGPointMake(CGRectGetMidX(endInView), CGRectGetMidY(endInView))];
                CABasicAnimation *ar = [CABasicAnimation animationWithKeyPath:@"cornerRadius"];
                ar.fromValue = @(MIN(r.size.width, r.size.height) / 2.0);
                ar.toValue   = @(0);
                CAAnimationGroup *grp = [CAAnimationGroup animation];
                grp.animations = @[ab, ap, ar];
                // ★必须在 addAnimation 之前设好★：CAAnimation 加入图层时会被拷贝，之后再改无效。
                grp.duration = dur;
                grp.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.22f :0.9f :0.22f :1.0f];
                mask.bounds = endInView;
                mask.position = CGPointMake(CGRectGetMidX(endInView), CGRectGetMidY(endInView));
                mask.cornerRadius = 0;
                [mask addAnimation:grp forKey:@"a2zoom"];
                [UIView animateWithDuration:dur delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
                    fromView.transform = CGAffineTransformMakeScale(1.04, 1.04);
                    fromView.alpha = 0.6;
                } completion:nil];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(dur * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    toView.layer.mask = nil;
                    fromView.transform = CGAffineTransformIdentity;
                    fromView.alpha = 1;
                    [ctx completeTransition:!ctx.transitionWasCancelled];
                });
                return;
            }
        }
        toView.frame = CGRectMake(w, 0, w, h);
        [container addSubview:toView];

        UISpringTimingParameters *params =
            [[UISpringTimingParameters alloc] initWithDampingRatio:0.90 initialVelocity:CGVectorMake(0, 0)];
        UIViewPropertyAnimator *a =
            [[UIViewPropertyAnimator alloc] initWithDuration:dur timingParameters:params];
        [a addAnimations:^{
            toView.frame = container.bounds;
            fromView.transform = CGAffineTransformMakeTranslation(-w * 0.30, 0);
            fromView.alpha = 0.88;
        }];
        [a addCompletion:^(UIViewAnimatingPosition pos) {
            fromView.transform = CGAffineTransformIdentity;
            fromView.alpha = 1;
            [ctx completeTransition:!ctx.transitionWasCancelled];
        }];
        [a startAnimation];
    } else {
        const NSTimeInterval dur = [self transitionDuration:ctx];
        [container insertSubview:toView belowSubview:fromView];
        toView.frame = CGRectMake(-w * 0.30, 0, w, h);
        toView.alpha = 0.88;

        UISpringTimingParameters *params =
            [[UISpringTimingParameters alloc] initWithDampingRatio:0.92 initialVelocity:CGVectorMake(0, 0)];
        UIViewPropertyAnimator *a =
            [[UIViewPropertyAnimator alloc] initWithDuration:dur timingParameters:params];
        [a addAnimations:^{
            toView.frame = container.bounds;
            toView.alpha = 1;
            fromView.frame = CGRectMake(w, 0, w, h);
        }];
        [a addCompletion:^(UIViewAnimatingPosition pos) {
            [ctx completeTransition:!ctx.transitionWasCancelled];
        }];
        [a startAnimation];
    }
}

@end

// ============================================================================
//  呈现方：让 modal 用上面这套转场。必须实现 transitioningDelegate 的两个方法。
// ============================================================================

@interface A2SlideTransitionDelegate : NSObject <UIViewControllerTransitioningDelegate>
@property (nonatomic, weak) UIView *zoomSource;
@end

@implementation A2SlideTransitionDelegate
- (id<UIViewControllerAnimatedTransitioning>)animationControllerForPresentedController:(UIViewController *)presented
                                                                   presentingController:(UIViewController *)presenting
                                                                       sourceController:(UIViewController *)source {
    // ★每次转场都新建一个动画器★：原来用 +shared 单例，presenting / zoomSource 是可变状态，
    //   两段转场重叠（present 还没走完又 present 下一个）时后一段会把前一段的状态改掉，
    //   表现为「转场动画串了 / 从错误的来源放大」。
    A2SlidePresentationAnimator *a = [[A2SlidePresentationAnimator alloc] init];
    a.presenting = YES;
    a.zoomSource = self.zoomSource;
    return a;
}
- (id<UIViewControllerAnimatedTransitioning>)animationControllerForDismissedController:(UIViewController *)dismissed {
    A2SlidePresentationAnimator *a = [[A2SlidePresentationAnimator alloc] init];
    a.presenting = NO;
    // ★2026-11-07 修★ 共享实例会把上一次的 zoomSource 留着，
    //   导致「侧滑呈现」的全屏页关闭时也被缩小。这里按当前 delegate 重新同步。
    a.zoomSource = self.zoomSource;
    return a;
}
@end

@implementation UIViewController (A2SlidePresentation)

- (void)a2_presentZoomFrom:(UIView *)source presenter:(UIViewController *)presenter {
    static A2SlideTransitionDelegate *delegate;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ delegate = [[A2SlideTransitionDelegate alloc] init]; });
    delegate.zoomSource = source;
    self.modalPresentationStyle = UIModalPresentationFullScreen;
    self.transitioningDelegate = delegate;
    [presenter presentViewController:self animated:YES completion:nil];
}

- (void)a2_presentFromRightFrom:(UIViewController *)presenter {
    static A2SlideTransitionDelegate *delegate;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ delegate = [[A2SlideTransitionDelegate alloc] init]; });

    delegate.zoomSource = nil;                // 右滑模式：不带来源
    self.modalPresentationStyle = UIModalPresentationFullScreen;
    self.transitioningDelegate = delegate;    // ★delegate 由 static 强持有★（UIKit 只弱引用）
    [presenter presentViewController:self animated:YES completion:nil];
}

@end
