//
//  home_plugin_card_tests.m
//  Air2
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  「插件卡片」这条决策的**行为**单测：跑真实实现（A2HomeStore + A2HomeLayout +
//  A2HomeCardSource），落在临时 HOME 里的 Documents（runner 负责把 HOME 指过去）。
//
//  钉住的三条（本轮验收项）：
//    ① 插件贡献了卡片，主页**不会**因此变化（不改内存、不写盘）；
//    ② 用户点「添加」之后，卡片真的在落盘的布局里（重新读盘可见、可添加列表不再列出它）；
//    ③ 用户「移除」之后，卡片从布局里消失并回到可添加列表。
//
//  为什么必须是行为测试而不是源码扫描：这三条全是「盘上文件 / 重新读回来」的后果，
//  扫源码只能证明「有这个方法」，证不了「加进去了」「没自动加」。
//

#import <Foundation/Foundation.h>

#import "A2HomeCardSource.h"
#import "A2HomeLayout.h"
#import "A2HomeStore.h"

static NSInteger gChecks = 0;
static NSInteger gFailures = 0;

#define CHECK(cond, fmt, ...)                                                      \
    do {                                                                           \
        gChecks++;                                                                 \
        if (!(cond)) {                                                             \
            gFailures++;                                                           \
            NSString *a2_msg = [NSString stringWithFormat:(fmt), ##__VA_ARGS__];    \
            printf("FAIL %s:%d  %s\n", __func__, __LINE__, a2_msg.UTF8String);      \
        }                                                                          \
    } while (0)

static NSString *DocumentsPath(void) {
    return [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
}

static NSString *LayoutPath(void) {
    return [DocumentsPath() stringByAppendingPathComponent:@"home-layout.json"];
}

/// 每个用例都从「没有布局文件」开始：否则上一例写的卡片会污染下一例。
static void ResetDocuments(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *names = @[@"home-layout.json", @"home-layout.bak.json",
                                   @"home-layout.corrupt.json", @"home-layout.readonly.json",
                                   @"home-layout.json.tmp"];
    for (NSString *name in names) {
        [fm removeItemAtPath:[DocumentsPath() stringByAppendingPathComponent:name] error:NULL];
    }
}

static NSString *RawLayoutText(void) {
    NSData *data = [NSData dataWithContentsOfFile:LayoutPath()];
    if (data.length == 0) return @"";
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
}

/// 方案里某条插件贡献对应的卡（没有返回 nil）。
static A2HomeCard *PluginCardIn(A2HomeProfile *profile, NSString *pluginId, NSString *contributionId) {
    for (A2HomeCard *card in profile.cards) {
        if ([card.pluginId isEqualToString:pluginId]
            && [card.contributionId isEqualToString:contributionId]) return card;
    }
    return nil;
}

static A2HomePluginCardContent *DemoContent(void) {
    return [A2HomePluginCardContent contentWithPluginId:@"demo.plugin"
                                          pluginVersion:@"1.2.0"
                                         contributionId:@"server.status"
                                                   slot:@"home.card"
                                                  title:@"服务器状态"
                                               subtitle:nil
                                             symbolName:@"network"];
}

static A2HomePluginCardCatalog *DemoCatalog(void) {
    return [A2HomePluginCardCatalog catalogWithInstalledPluginIds:@[@"demo.plugin"]
                                                disabledPluginIds:@[]
                                                         contents:@[DemoContent()]];
}

#pragma mark - ① 贡献不会自动改主页

static void TestContributionDoesNotTouchHome(void) {
    ResetDocuments();
    A2HomeStore *store = A2HomeStore.shared;
    A2HomePluginCardCatalog *catalog = DemoCatalog();

    A2HomeDocument *document = [store loadDocument];
    NSUInteger before = document.activeProfile.cards.count;

    // 插件「贡献」这件事在宿主侧就是「目录里多了一条内容」—— 读一次目录，
    // 主页必须一动不动（一不改内存、二不写盘）。
    NSArray<A2HomePluginCardContent *> *available = [store availablePluginCardsWithCatalog:catalog];

    CHECK(before > 0, @"默认方案应当有卡片（得到 %lu 张）", (unsigned long)before);
    CHECK(available.count == 1, @"可添加列表应有 1 条（得到 %lu 条）", (unsigned long)available.count);
    CHECK(document.activeProfile.cards.count == before,
          @"读了目录之后主页卡片数不该变（%lu → %lu）",
          (unsigned long)before, (unsigned long)document.activeProfile.cards.count);
    CHECK(PluginCardIn(document.activeProfile, @"demo.plugin", @"server.status") == nil,
          @"插件贡献的卡片不该出现在主页方案里");
    CHECK(![NSFileManager.defaultManager fileExistsAtPath:LayoutPath()],
          @"只看目录不该产生 home-layout.json");

    // 判定口径：目录里对不上的贡献（没装 / 停用）不算「可添加」。
    A2HomePluginCardCatalog *missing =
        [A2HomePluginCardCatalog catalogWithInstalledPluginIds:@[]
                                              disabledPluginIds:@[]
                                                       contents:@[DemoContent()]];
    CHECK([store availablePluginCardsWithCatalog:missing].count == 0,
          @"插件没装时，它的贡献不该被列为可添加");
}

#pragma mark - ② 添加之后可见

static void TestAddMakesCardVisible(void) {
    ResetDocuments();
    A2HomeStore *store = A2HomeStore.shared;
    A2HomePluginCardCatalog *catalog = DemoCatalog();

    NSUInteger before = [store loadDocument].activeProfile.cards.count;

    NSError *error = nil;
    BOOL added = [store addPluginCard:DemoContent() error:&error];
    CHECK(added, @"添加应当成功（error=%@）", error.localizedDescription);
    CHECK([NSFileManager.defaultManager fileExistsAtPath:LayoutPath()],
          @"添加必须落盘（home-layout.json 不存在）");

    // ★重新读盘★：证明卡片真的写进了文件，而不是只躺在内存里。
    A2HomeDocument *reloaded = [store loadDocument];
    A2HomeCard *card = PluginCardIn(reloaded.activeProfile, @"demo.plugin", @"server.status");
    CHECK(card != nil, @"重新读盘后应能找到这张插件卡");
    CHECK(reloaded.activeProfile.cards.count == before + 1,
          @"方案卡片数应为 %lu（得到 %lu）",
          (unsigned long)(before + 1), (unsigned long)reloaded.activeProfile.cards.count);
    CHECK([card.options.customTitle isEqualToString:@"服务器状态"],
          @"卡片标题取自贡献（得到「%@」）", card.options.customTitle);

    NSString *raw = RawLayoutText();
    CHECK([raw rangeOfString:@"demo.plugin"].location != NSNotFound,
          @"落盘的 JSON 里应带插件来源");
    CHECK([raw rangeOfString:@"server.status"].location != NSNotFound,
          @"落盘的 JSON 里应带贡献 id");

    // 已经在主页上 ⇒ 不再出现在「可添加」里。
    CHECK([store availablePluginCardsWithCatalog:catalog].count == 0,
          @"已添加的卡片不该再出现在可添加列表");

    // 判重：同一 (pluginId, contributionId) 加第二次必须失败，且文件不变。
    NSError *dupError = nil;
    BOOL addedAgain = [store addPluginCard:DemoContent() error:&dupError];
    CHECK(!addedAgain, @"重复添加应当失败");
    CHECK(dupError != nil, @"重复添加应当给出原因");
    CHECK([store loadDocument].activeProfile.cards.count == before + 1,
          @"重复添加不该多出一张卡");
}

#pragma mark - ③ 移除之后回到可添加列表

static void TestRemoveReturnsToAvailable(void) {
    ResetDocuments();
    A2HomeStore *store = A2HomeStore.shared;
    A2HomePluginCardCatalog *catalog = DemoCatalog();

    NSUInteger before = [store loadDocument].activeProfile.cards.count;
    NSError *error = nil;
    CHECK([store addPluginCard:DemoContent() error:&error], @"前置：添加应当成功");
    A2HomeCard *card = PluginCardIn([store loadDocument].activeProfile, @"demo.plugin", @"server.status");
    CHECK(card.cardID.length > 0, @"前置：应当拿得到卡片 id");

    NSError *removeError = nil;
    BOOL removed = [store removePluginCard:card.cardID error:&removeError];
    CHECK(removed, @"移除应当成功（error=%@）", removeError.localizedDescription);

    A2HomeDocument *reloaded = [store loadDocument];
    CHECK(PluginCardIn(reloaded.activeProfile, @"demo.plugin", @"server.status") == nil,
          @"移除后方案里不该再有这张卡");
    CHECK(reloaded.activeProfile.cards.count == before,
          @"卡片数应回到 %lu（得到 %lu）",
          (unsigned long)before, (unsigned long)reloaded.activeProfile.cards.count);
    CHECK([store availablePluginCardsWithCatalog:catalog].count == 1,
          @"移除后应回到可添加列表（得到 %lu 条）",
          (unsigned long)[store availablePluginCardsWithCatalog:catalog].count);

    // 再删一次：如实返回 NO，不写盘、不崩。
    NSError *againError = nil;
    CHECK(![store removePluginCard:card.cardID error:&againError], @"重复移除应当失败");
    CHECK(againError != nil, @"重复移除应当给出原因");

    // 内置卡不走这个入口（两个删除入口不能各自删一半）。
    A2HomeDocument *current = [store loadDocument];
    A2HomeCard *builtin = current.activeProfile.cards.firstObject;
    NSError *builtinError = nil;
    CHECK(![store removePluginCard:builtin.cardID error:&builtinError], @"内置卡不该被这里删掉");
}

int main(int argc, const char *argv[]) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
        TestContributionDoesNotTouchHome();
        TestAddMakesCardVisible();
        TestRemoveReturnsToAvailable();
        printf("\n__HOME_PLUGIN_CARD_CHECKS=%ld\n", (long)gChecks);
        if (gFailures > 0) printf("__HOME_PLUGIN_CARD_FAIL=%ld\n", (long)gFailures);
    }
    return gFailures == 0 ? 0 : 1;
}
