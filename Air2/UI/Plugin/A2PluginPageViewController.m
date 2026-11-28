//
//  A2PluginPageViewController.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2PluginPageViewController.h"

#import <WebKit/WebKit.h>

#import "A2Log.h"
#import "A2Metrics.h"
#import "A2PluginInstaller.h"
#import "A2PluginManifest.h"
#import "A2PluginNetworkPolicy.h"
#import "A2PluginPageResource.h"
#import "A2PluginRegistry.h"
#import "A2ThemeManager.h"
#import "A2Toast.h"
#import "A2Typography.h"

static NSString *const kA2PluginPageScheme = @"air2plugin";
static NSString *const kA2PluginPageBlockRuleIdentifier = @"a2.plugin.page.block.remote.v1";
static const NSUInteger kA2PluginPageMaxResourceBytes = 8 * 1024 * 1024;

/// 禁网时的子资源拦截规则。顶层导航还有 WKNavigationDelegate 一道，
/// 这里负责 `<img src="http…">` / `<link href="http…">` 这类不发导航请求的子资源。
static NSString *const kA2PluginPageBlockRemoteRules =
    @"["
     "{\"trigger\":{\"url-filter\":\"^https?://\"},\"action\":{\"type\":\"block\"}},"
     "{\"trigger\":{\"url-filter\":\"^wss?://\"},\"action\":{\"type\":\"block\"}},"
     "{\"trigger\":{\"url-filter\":\"^ftp://\"},\"action\":{\"type\":\"block\"}},"
     "{\"trigger\":{\"url-filter\":\"^file://\"},\"action\":{\"type\":\"block\"}}"
     "]";

/// 每个响应都带 CSP。禁网时 `connect-src 'none'`，并且脚本只允许来自本插件包；
/// 联网打开后也只放行远程图片 / 样式 / 字体 / 连接，**不**放行远程脚本。
static NSString *A2PluginPageContentSecurityPolicy(BOOL allowNetwork) {
    if (!allowNetwork) {
        return @"default-src 'none'; "
                "script-src air2plugin: 'unsafe-inline'; "
                "style-src air2plugin: 'unsafe-inline'; "
                "img-src air2plugin: data:; "
                "font-src air2plugin: data:; "
                "media-src air2plugin:; "
                "connect-src 'none'; "
                "frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'";
    }
    return @"default-src air2plugin: https: http:; "
            "script-src air2plugin: 'unsafe-inline'; "
            "style-src air2plugin: 'unsafe-inline' https: http:; "
            "img-src air2plugin: data: https: http:; "
            "font-src air2plugin: data: https: http:; "
            "media-src air2plugin: https: http:; "
            "connect-src https: http:; "
            "frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'";
}

#pragma mark - scheme handler

/// 只读的 `air2plugin://` handler。所有判定都委托给 A2PluginPageResourceResolver，
/// 本类只负责把字节变成 WKURLSchemeTask 的响应。
@interface A2PluginPageSchemeHandler : NSObject <WKURLSchemeHandler>
@property (nonatomic, strong) A2PluginPageResourceResolver *resolver;
@property (nonatomic, copy) NSString *pluginId;
@property (nonatomic, copy) BOOL (^networkAllowedProvider)(void);
@end

@implementation A2PluginPageSchemeHandler

- (void)webView:(WKWebView *)webView startURLSchemeTask:(id<WKURLSchemeTask>)urlSchemeTask {
    (void)webView;
    NSURLRequest *request = urlSchemeTask.request;
    NSString *method = request.HTTPMethod.uppercaseString ?: @"GET";
    if (![method isEqualToString:@"GET"] && ![method isEqualToString:@"HEAD"]) {
        [self finishTask:urlSchemeTask status:405 body:@"Method Not Allowed" contentType:@"text/plain"];
        return;
    }

    NSError *resolveError = nil;
    NSURL *fileURL = [self.resolver fileURLForRequestURL:request.URL
                                                pluginId:self.pluginId
                                                   error:&resolveError];
    if (!fileURL) {
        [A2Log log:@"[A2-PLUGIN-PAGE] 拒绝页面资源：%@（%@）",
         request.URL.absoluteString ?: @"(nil)",
         resolveError.localizedDescription ?: @"未知原因"];
        // 不区分「不存在」和「越界」的响应文案，避免把目录结构当成探测信号。
        [self finishTask:urlSchemeTask status:404 body:@"Not Found" contentType:@"text/plain"];
        return;
    }

    NSDictionary<NSFileAttributeKey, id> *attributes =
        [NSFileManager.defaultManager attributesOfItemAtPath:fileURL.path error:NULL];
    if (attributes[NSFileSize] && [attributes[NSFileSize] unsignedLongLongValue] > kA2PluginPageMaxResourceBytes) {
        [self finishTask:urlSchemeTask status:413 body:@"Resource Too Large" contentType:@"text/plain"];
        return;
    }

    NSError *readError = nil;
    NSData *data = [NSData dataWithContentsOfURL:fileURL
                                         options:NSDataReadingMappedIfSafe
                                           error:&readError];
    if (!data) {
        [A2Log log:@"[A2-PLUGIN-PAGE] 读页面资源失败：%@（%@）", fileURL.path,
         readError.localizedDescription ?: @"未知原因"];
        [self finishTask:urlSchemeTask status:404 body:@"Not Found" contentType:@"text/plain"];
        return;
    }

    BOOL allowNetwork = self.networkAllowedProvider ? self.networkAllowedProvider() : NO;
    NSString *mime = [A2PluginPageResourceResolver mimeTypeForPathExtension:fileURL.pathExtension];
    NSDictionary<NSString *, NSString *> *headers = @{
        @"Content-Type": mime,
        @"Content-Length": [NSString stringWithFormat:@"%lu", (unsigned long)data.length],
        @"Content-Security-Policy": A2PluginPageContentSecurityPolicy(allowNetwork),
        @"X-Content-Type-Options": @"nosniff",
        @"Cache-Control": @"no-store",
        @"Referrer-Policy": @"no-referrer",
    };
    NSHTTPURLResponse *response =
        [[NSHTTPURLResponse alloc] initWithURL:request.URL
                                    statusCode:200
                                   HTTPVersion:@"HTTP/1.1"
                                  headerFields:headers];
    [urlSchemeTask didReceiveResponse:response];
    if (![method isEqualToString:@"HEAD"] && data.length > 0) {
        [urlSchemeTask didReceiveData:data];
    }
    [urlSchemeTask didFinish];
}

- (void)webView:(WKWebView *)webView stopURLSchemeTask:(id<WKURLSchemeTask>)urlSchemeTask {
    // 所有回调都在本方法返回前同步完成（资源上限 8 MB），没有跨 runloop 的在途状态。
    (void)webView;
    (void)urlSchemeTask;
}

- (void)finishTask:(id<WKURLSchemeTask>)urlSchemeTask
            status:(NSInteger)status
              body:(NSString *)body
       contentType:(NSString *)contentType {
    NSData *data = [body dataUsingEncoding:NSUTF8StringEncoding];
    BOOL allowNetwork = self.networkAllowedProvider ? self.networkAllowedProvider() : NO;
    NSDictionary<NSString *, NSString *> *headers = @{
        @"Content-Type": contentType,
        @"Content-Length": [NSString stringWithFormat:@"%lu", (unsigned long)data.length],
        @"Content-Security-Policy": A2PluginPageContentSecurityPolicy(allowNetwork),
        @"X-Content-Type-Options": @"nosniff",
        @"Cache-Control": @"no-store",
    };
    NSHTTPURLResponse *response =
        [[NSHTTPURLResponse alloc] initWithURL:urlSchemeTask.request.URL
                                    statusCode:status
                                   HTTPVersion:@"HTTP/1.1"
                                  headerFields:headers];
    [urlSchemeTask didReceiveResponse:response];
    [urlSchemeTask didReceiveData:data];
    [urlSchemeTask didFinish];
}

@end

#pragma mark - page view controller

@interface A2PluginPageViewController () <WKNavigationDelegate, WKUIDelegate>

@property (nonatomic, copy) NSString *pluginId;
@property (nonatomic, strong) A2PluginManifest *manifest;
@property (nonatomic, copy) NSString *rootDirectory;
@property (nonatomic, strong) A2PluginInstaller *installer;
@property (nonatomic, strong) A2PluginNetworkPolicy *networkPolicy;
@property (nonatomic, strong) A2PluginPageResourceResolver *resolver;

@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, strong) WKUserContentController *userContentController;
@property (nonatomic, strong) WKContentRuleList *blockRuleList;
@property (nonatomic, assign) BOOL blockRulePrepared;
@property (nonatomic, strong) A2PluginPageSchemeHandler *schemeHandler;
@property (nonatomic, strong) UIView *banner;
@property (nonatomic, strong) UILabel *bannerLabel;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UILabel *errorLabel;

@property (nonatomic, assign) BOOL networkAllowed;
@property (nonatomic, assign) BOOL didLoadPage;

@end

@implementation A2PluginPageViewController

+ (BOOL)manifestHasBuiltinPage:(A2PluginManifest *)manifest {
    return manifest != nil &&
           manifest.type == A2PluginTypeHTML &&
           A2PluginIsValidHTMLEntryPath(manifest.entry);
}

- (instancetype)init {
    // 与头文件的 NS_UNAVAILABLE 对应：页面宿主必须拿到插件 id / manifest / 根目录。
    return nil;
}

- (instancetype)initWithPluginId:(NSString *)pluginId
                        manifest:(A2PluginManifest *)manifest
                   rootDirectory:(NSString *)pluginRootDirectory
                       installer:(A2PluginInstaller *)installer {
    self = [super init];
    if (self) {
        _pluginId = [pluginId copy];
        _manifest = manifest;
        _rootDirectory = [pluginRootDirectory copy];
        _installer = installer;
        _networkPolicy = [[A2PluginNetworkPolicy alloc] initWithRegistry:installer.registry];
        _resolver = [[A2PluginPageResourceResolver alloc]
            initWithPluginRootDirectory:pluginRootDirectory];
        _networkAllowed = NO;
        _didLoadPage = NO;
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_webView stopLoading];
}

- (void)viewDidLoad {
    // 必须在 super 之前设：基类在 viewDidLoad 里按它决定建滚动容器还是 plainContentView。
    self.usesScrollContent = NO;
    [super viewDidLoad];

    self.pageTitle = self.manifest.name.length ? self.manifest.name : self.pluginId;

    [self setupBanner];
    [self setupWebView];
    [self setupStatusViews];
    [self applyTheme];

    [NSNotificationCenter.defaultCenter
        addObserver:self
           selector:@selector(handleNetworkPolicyChanged:)
               name:A2PluginNetworkPolicyDidChangeNotification
             object:nil];

    // 先准备好禁网规则再加载：禁网时不能出现「页面已开始请求、规则还没挂上」的窗口。
    // 允许联网的页面也等这一下（规则来自 WebKit 的磁盘缓存，代价很小），
    // 以后用户把开关关掉时可以同步挂上，不需要再异步编译。
    __weak typeof(self) weakSelf = self;
    [self prepareBlockRuleListWithCompletion:^{
        __strong typeof(weakSelf) self = weakSelf;
        [self applyNetworkPolicyAndLoad:NO];
    }];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    BOOL allowed = [self.networkPolicy isNetworkAllowedForPluginId:self.pluginId
                                                          manifest:self.manifest];
    if (allowed != self.networkAllowed) {
        // 用户在详情页改了开关再回来：立刻按新状态重装规则并刷新页面。
        [self applyNetworkPolicyAndLoad:YES];
    }
}

#pragma mark UI

- (void)setupBanner {
    _banner = [[UIView alloc] initWithFrame:CGRectZero];
    _banner.translatesAutoresizingMaskIntoConstraints = NO;
    [self.plainContentView addSubview:_banner];

    _bannerLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _bannerLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _bannerLabel.numberOfLines = 2;
    _bannerLabel.font = [A2Typography caption];
    [_banner addSubview:_bannerLabel];

    [NSLayoutConstraint activateConstraints:@[
        [_banner.topAnchor constraintEqualToAnchor:self.plainContentView.topAnchor],
        [_banner.leadingAnchor constraintEqualToAnchor:self.plainContentView.leadingAnchor],
        [_banner.trailingAnchor constraintEqualToAnchor:self.plainContentView.trailingAnchor],

        [_bannerLabel.topAnchor constraintEqualToAnchor:_banner.topAnchor constant:A2SpaceS],
        [_bannerLabel.leadingAnchor constraintEqualToAnchor:_banner.leadingAnchor constant:A2PageMargin],
        [_bannerLabel.trailingAnchor constraintEqualToAnchor:_banner.trailingAnchor constant:-A2PageMargin],
        [_bannerLabel.bottomAnchor constraintEqualToAnchor:_banner.bottomAnchor constant:-A2SpaceS],
    ]];
}

- (void)setupWebView {
    WKWebViewConfiguration *configuration = [[WKWebViewConfiguration alloc] init];
    configuration.websiteDataStore = [WKWebsiteDataStore nonPersistentDataStore];
    configuration.defaultWebpagePreferences.allowsContentJavaScript = YES;
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = NO;

    // WKWebView.configuration 返回的是副本；改规则必须改自己持有的这份 controller。
    _userContentController = [[WKUserContentController alloc] init];
    configuration.userContentController = _userContentController;

    __weak typeof(self) weakSelf = self;
    _schemeHandler = [[A2PluginPageSchemeHandler alloc] init];
    _schemeHandler.resolver = self.resolver;
    _schemeHandler.pluginId = self.pluginId;
    _schemeHandler.networkAllowedProvider = ^BOOL {
        __strong typeof(weakSelf) self = weakSelf;
        return self ? self.networkAllowed : NO;
    };
    [configuration setURLSchemeHandler:_schemeHandler forURLScheme:kA2PluginPageScheme];

    _webView = [[WKWebView alloc] initWithFrame:CGRectZero configuration:configuration];
    _webView.translatesAutoresizingMaskIntoConstraints = NO;
    _webView.navigationDelegate = self;
    _webView.UIDelegate = self;
    _webView.allowsBackForwardNavigationGestures = NO;
    _webView.allowsLinkPreview = NO;
    _webView.opaque = YES;
    [self.plainContentView addSubview:_webView];

    [NSLayoutConstraint activateConstraints:@[
        [_webView.topAnchor constraintEqualToAnchor:_banner.bottomAnchor],
        [_webView.leadingAnchor constraintEqualToAnchor:self.plainContentView.leadingAnchor],
        [_webView.trailingAnchor constraintEqualToAnchor:self.plainContentView.trailingAnchor],
        [_webView.bottomAnchor constraintEqualToAnchor:self.plainContentView.bottomAnchor],
    ]];
}

- (void)setupStatusViews {
    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.translatesAutoresizingMaskIntoConstraints = NO;
    _spinner.hidesWhenStopped = YES;
    [self.plainContentView addSubview:_spinner];

    _errorLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _errorLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _errorLabel.numberOfLines = 0;
    _errorLabel.textAlignment = NSTextAlignmentCenter;
    _errorLabel.font = [A2Typography body];
    _errorLabel.hidden = YES;
    [self.plainContentView addSubview:_errorLabel];

    [NSLayoutConstraint activateConstraints:@[
        [_spinner.centerXAnchor constraintEqualToAnchor:self.webView.centerXAnchor],
        [_spinner.centerYAnchor constraintEqualToAnchor:self.webView.centerYAnchor],

        [_errorLabel.centerYAnchor constraintEqualToAnchor:self.webView.centerYAnchor],
        [_errorLabel.leadingAnchor constraintEqualToAnchor:self.webView.leadingAnchor constant:A2SpaceXL],
        [_errorLabel.trailingAnchor constraintEqualToAnchor:self.webView.trailingAnchor constant:-A2SpaceXL],
    ]];
}

- (void)applyTheme {
    [super applyTheme];
    A2ColorScheme *scheme = A2ThemeManager.shared.scheme;
    self.banner.backgroundColor = scheme.cSecondaryContainer;
    self.bannerLabel.textColor = scheme.cOnSecondaryContainer;
    self.errorLabel.textColor = scheme.cOnSurfaceVariant;
    self.webView.backgroundColor = scheme.cSurface;
    self.webView.scrollView.backgroundColor = scheme.cSurface;
    if (@available(iOS 15.0, *)) {
        self.webView.underPageBackgroundColor = scheme.cSurface;
    }
    [self updateBannerText];
}

- (void)updateBannerText {
    NSString *networkText = nil;
    if (![A2PluginNetworkPolicy manifestRequestsNetwork:self.manifest]) {
        networkText = @"联网：插件未申请";
    } else if (self.networkAllowed) {
        networkText = @"联网：已开启（http 仍受系统策略限制）";
    } else {
        networkText = @"联网：已关闭（只能读取包内资源）";
    }
    self.bannerLabel.text = [NSString stringWithFormat:@"由 %@ 提供 · 插件页面\n%@",
                             self.manifest.name.length ? self.manifest.name : self.pluginId,
                             networkText];
}

#pragma mark 联网策略 / 加载

- (void)handleNetworkPolicyChanged:(NSNotification *)notification {
    NSString *pluginId = notification.userInfo[A2PluginNetworkPolicyPluginIdKey];
    if (![pluginId isEqualToString:self.pluginId]) return;
    [self applyNetworkPolicyAndLoad:YES];
}

- (void)prepareBlockRuleListWithCompletion:(void (^)(void))completion {
    __weak typeof(self) weakSelf = self;
    [[WKContentRuleListStore defaultStore]
        compileContentRuleListForIdentifier:kA2PluginPageBlockRuleIdentifier
                    encodedContentRuleList:kA2PluginPageBlockRemoteRules
                         completionHandler:^(WKContentRuleList *ruleList, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            self.blockRuleList = ruleList;
            self.blockRulePrepared = YES;
            if (!ruleList) {
                [A2Log log:@"[A2-PLUGIN-PAGE] 禁网规则编译失败：%@",
                 error.localizedDescription ?: @"未知原因"];
            }
            if (completion) completion();
        });
    }];
}

- (void)applyNetworkPolicyAndLoad:(BOOL)reload {
    self.networkAllowed = [self.networkPolicy isNetworkAllowedForPluginId:self.pluginId
                                                                 manifest:self.manifest];
    [self updateBannerText];

    // 规则还没编译完：等初始的 completion 再套用（它会读最新状态）。
    if (!self.blockRulePrepared) return;

    [self.userContentController removeAllContentRuleLists];

    if (self.networkAllowed) {
        [self loadPageIfNeededOrReload:reload];
        return;
    }
    if (!self.blockRuleList) {
        // 失败关闭：没有子资源拦截规则就不加载页面，避免「以为禁网其实没禁」。
        [self showError:@"页面安全策略初始化失败，已停止加载"];
        return;
    }
    [self.userContentController addContentRuleList:self.blockRuleList];
    [self loadPageIfNeededOrReload:reload];
}

- (void)loadPageIfNeededOrReload:(BOOL)reload {
    if (self.didLoadPage && !reload) return;
    if (![A2PluginPageViewController manifestHasBuiltinPage:self.manifest]) {
        [self showError:@"这个插件没有可打开的内置页面"];
        return;
    }

    NSURLComponents *components = [[NSURLComponents alloc] init];
    components.scheme = kA2PluginPageScheme;
    components.host = self.pluginId;
    components.percentEncodedPath = [@"/" stringByAppendingString:self.manifest.entry];
    NSURL *url = components.URL;
    if (!url) {
        [self showError:@"页面地址不合法"];
        return;
    }

    self.didLoadPage = YES;
    self.errorLabel.hidden = YES;
    [self.spinner startAnimating];
    self.webView.hidden = NO;
    NSURLRequest *request = [NSURLRequest requestWithURL:url
                                             cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                         timeoutInterval:15];
    [self.webView loadRequest:request];
}

- (void)showError:(NSString *)message {
    [self.spinner stopAnimating];
    self.errorLabel.text = message;
    self.errorLabel.hidden = NO;
    self.webView.hidden = YES;
}

#pragma mark WKNavigationDelegate

- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction
                    decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    NSURL *url = navigationAction.request.URL;
    NSString *scheme = url.scheme.lowercaseString;

    if (scheme.length == 0 ||
        ([scheme isEqualToString:@"about"] &&
         [url.absoluteString isEqualToString:@"about:blank"])) {
        decisionHandler(WKNavigationActionPolicyAllow);
        return;
    }
    if ([scheme isEqualToString:kA2PluginPageScheme]) {
        if ([url.host isEqualToString:self.pluginId]) {
            decisionHandler(WKNavigationActionPolicyAllow);
        } else {
            [A2Log log:@"[A2-PLUGIN-PAGE] 拦截跨插件页面地址：%@", url.absoluteString ?: @"(nil)"];
            decisionHandler(WKNavigationActionPolicyCancel);
        }
        return;
    }
    if ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) {
        if (self.networkAllowed && navigationAction.targetFrame != nil) {
            decisionHandler(WKNavigationActionPolicyAllow);
        } else {
            [A2Toast show:@"这个插件没有联网权限" inView:self.view];
            decisionHandler(WKNavigationActionPolicyCancel);
        }
        return;
    }

    [A2Log log:@"[A2-PLUGIN-PAGE] 拦截页面导航：%@", url.absoluteString ?: @"(nil)"];
    decisionHandler(WKNavigationActionPolicyCancel);
}

- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationResponse:(WKNavigationResponse *)navigationResponse
                      decisionHandler:(void (^)(WKNavigationResponsePolicy))decisionHandler {
    NSString *scheme = navigationResponse.response.URL.scheme.lowercaseString;
    if (([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) &&
        !self.networkAllowed) {
        decisionHandler(WKNavigationResponsePolicyCancel);
        return;
    }
    decisionHandler(WKNavigationResponsePolicyAllow);
}

- (void)webView:(WKWebView *)webView didStartProvisionalNavigation:(WKNavigation *)navigation {
    [self.spinner startAnimating];
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    [self.spinner stopAnimating];
    self.errorLabel.hidden = YES;
    self.webView.hidden = NO;
}

- (void)webView:(WKWebView *)webView
    didFailProvisionalNavigation:(WKNavigation *)navigation
                       withError:(NSError *)error {
    [self handleLoadFailure:error];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    [self handleLoadFailure:error];
}

- (void)handleLoadFailure:(NSError *)error {
    if ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled) return;
    [A2Log log:@"[A2-PLUGIN-PAGE] 页面加载失败：%@（%ld）",
     error.localizedDescription ?: @"未知原因", (long)error.code];
    [self showError:@"插件页面加载失败"];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    [self showError:@"插件页面已退出，请返回重试"];
}

#pragma mark WKUIDelegate

- (nullable WKWebView *)webView:(WKWebView *)webView
    createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
               forNavigationAction:(WKNavigationAction *)navigationAction
                    windowFeatures:(WKWindowFeatures *)windowFeatures {
    // 页面不能自己开新窗口；外链由宿主决定是否走系统浏览器，插件拿不到这个能力。
    [A2Toast show:@"插件页面不能打开新窗口" inView:self.view];
    return nil;
}

- (void)webView:(WKWebView *)webView
    runJavaScriptAlertPanelWithMessage:(NSString *)message
                      initiatedByFrame:(WKFrameInfo *)frame
                     completionHandler:(void (^)(void))completionHandler {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:self.pageTitle
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        completionHandler();
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)webView:(WKWebView *)webView
    runJavaScriptConfirmPanelWithMessage:(NSString *)message
                        initiatedByFrame:(WKFrameInfo *)frame
                       completionHandler:(void (^)(BOOL result))completionHandler {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:self.pageTitle
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *action) {
        completionHandler(NO);
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"确定"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        completionHandler(YES);
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)webView:(WKWebView *)webView
    runJavaScriptTextInputPanelWithPrompt:(NSString *)prompt
                              defaultText:(NSString *)defaultText
                         initiatedByFrame:(WKFrameInfo *)frame
                        completionHandler:(void (^)(NSString *result))completionHandler {
    // 内置页面不需要输入框；返回 nil 比弹一个宿主的密码框安全。
    completionHandler(nil);
}

@end
