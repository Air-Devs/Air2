//
//  resource_domain_tests.m
//  Air2
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  已安装资源统一领域层的行为单测：跑真实实现（A2Resource* / Provider / options 读写）。
//  由 tests/Core/run_resource_tests.py 编译运行。
//
//  钉住的契约：
//    ① Kind 的显示名与目录名稳定（UI 文案与路径都依赖它）；
//    ② 能力矩阵：模组有 Toggle/Delete，资源包 P1 无 Toggle（防"顺手给资源包加坏开关"）；
//    ③ loadItems：目录缺失返回空、不是错误；坏包 valid=NO 仍列出（列表永不崩）；
//    ④ toggle 走同目录改名（.disabled），delete 真删文件；
//    ⑤ options.txt：key:value 解析、列表读写、未知键与顺序保留、文件不存在为空配置。
//

#import <Foundation/Foundation.h>

#import "A2ResourceKind.h"
#import "A2ResourceCapabilities.h"
#import "A2ResourceItem.h"
#import "A2ResourceStore.h"
#import "A2ResourceError.h"
#import "A2OptionsFile.h"
#import "A2ModResourceProvider.h"
#import "A2ResourcePackResourceProvider.h"
#import "A2ResourcePackSelection.h"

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

static NSString *MakeTempDir(void) {
    NSString *dir = [NSTemporaryDirectory()
        stringByAppendingPathComponent:[NSString stringWithFormat:@"a2res-%@", NSUUID.UUID.UUIDString]];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                             withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:NULL];
    return dir;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSFileManager *fm = [NSFileManager defaultManager];

        // ---------- ① Kind ----------
        CHECK([A2ResourceKindDisplayName(A2ResourceKindMod) isEqualToString:@"模组"], @"模组显示名");
        CHECK([A2ResourceKindDisplayName(A2ResourceKindResourcePack) isEqualToString:@"资源包"], @"资源包显示名");
        CHECK([A2ResourceKindDisplayName(A2ResourceKindShaderPack) isEqualToString:@"光影"], @"光影显示名");
        CHECK([A2ResourceKindDisplayName(A2ResourceKindWorld) isEqualToString:@"存档"], @"存档显示名");
        CHECK([A2ResourceKindDisplayName(A2ResourceKindScreenshot) isEqualToString:@"截图"], @"截图显示名");
        CHECK([A2ResourceKindDirectoryName(A2ResourceKindMod) isEqualToString:@"mods"], @"mods 目录名");
        CHECK([A2ResourceKindDirectoryName(A2ResourceKindResourcePack) isEqualToString:@"resourcepacks"], @"resourcepacks 目录名");
        CHECK([A2ResourceKindDirectoryName(A2ResourceKindShaderPack) isEqualToString:@"shaderpacks"], @"shaderpacks 目录名");
        CHECK([A2ResourceKindDirectoryName(A2ResourceKindWorld) isEqualToString:@"saves"], @"saves 目录名");
        CHECK([A2ResourceKindDirectoryName(A2ResourceKindScreenshot) isEqualToString:@"screenshots"], @"screenshots 目录名");

        // ---------- ② 错误文案 ----------
        NSError *notFound = A2ResourceMakeError(A2ResourceErrorNotFound, @"资源已不存在");
        CHECK([A2ResourceErrorString(notFound) isEqualToString:@"资源已不存在"], @"自造错误取本地化描述");
        CHECK([A2ResourceErrorString(nil) isEqualToString:@"操作失败"], @"nil 错误给通用文案");
        NSError *unsupported = A2ResourceMakeError(A2ResourceErrorUnsupported, @"不支持");
        CHECK([A2ResourceErrorString(unsupported) isEqualToString:@"不支持"], @"Unsupported 文案");

        // ---------- ③ options.txt ----------
        NSString *dir = MakeTempDir();
        NSString *optionsPath = [dir stringByAppendingPathComponent:@"options.txt"];
        NSString *seed = @"resourcePacks:[\"vanilla\",\"file/a.zip\"]\n"
                          "pauseOnLostFocus:true\n"
                          "fov:0.5\n";
        [seed writeToFile:optionsPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];

        NSError *optError = nil;
        A2OptionsFile *options = [A2OptionsFile optionsAtPath:optionsPath error:&optError];
        CHECK(options != nil, @"options 读取失败: %@", optError);
        CHECK([[options stringForKey:@"pauseOnLostFocus"] isEqualToString:@"true"], @"字符串键");
        NSArray<NSString *> *packs = [options stringListForKey:@"resourcePacks"];
        CHECK(packs.count == 2, @"列表长度应为 2，实际 %lu", (unsigned long)packs.count);
        CHECK([packs.firstObject isEqualToString:@"vanilla"], @"列表首项");
        CHECK([packs.lastObject isEqualToString:@"file/a.zip"], @"列表次项");

        [options setStringList:@[@"file/a.zip", @"file/b.zip"] forKey:@"resourcePacks"];
        [options setString:@"false" forKey:@"pauseOnLostFocus"];
        NSString *writePath = [dir stringByAppendingPathComponent:@"options.out.txt"];
        CHECK([options writeToPath:writePath error:&optError], @"写回失败: %@", optError);

        A2OptionsFile *reloaded = [A2OptionsFile optionsAtPath:writePath error:&optError];
        CHECK(reloaded != nil, @"回读失败: %@", optError);
        CHECK([reloaded stringListForKey:@"resourcePacks"].count == 2, @"回读列表长度");
        CHECK([[reloaded stringListForKey:@"resourcePacks"].lastObject isEqualToString:@"file/b.zip"], @"回读列表末项");
        CHECK([[reloaded stringForKey:@"pauseOnLostFocus"] isEqualToString:@"false"], @"回读字符串");
        CHECK([[reloaded stringForKey:@"fov"] isEqualToString:@"0.5"], @"未知键必须保留");

        A2OptionsFile *missingOptions =
            [A2OptionsFile optionsAtPath:[dir stringByAppendingPathComponent:@"nope.txt"] error:&optError];
        CHECK(missingOptions != nil, @"文件不存在应为空配置而非失败");
        CHECK([missingOptions stringForKey:@"anything"] == nil, @"空配置取值为 nil");
        CHECK([missingOptions stringListForKey:@"anything"].count == 0, @"空配置列表为空");

        // ---------- ④ Mod Provider ----------
        NSString *modsDir = [dir stringByAppendingPathComponent:@"mods"];
        [fm createDirectoryAtPath:modsDir withIntermediateDirectories:YES attributes:nil error:NULL];

        A2ModResourceProvider *modProvider = [[A2ModResourceProvider alloc] initWithModsDirectory:modsDir];
        CHECK(modProvider.kind == A2ResourceKindMod, @"Mod Provider kind");
        CHECK((modProvider.capabilities & A2ResourceCapabilityToggle) != 0, @"模组应有 Toggle");
        CHECK((modProvider.capabilities & A2ResourceCapabilityDelete) != 0, @"模组应有 Delete");

        NSError *modError = nil;
        NSArray<A2ResourceItem *> *emptyMods = [modProvider loadItems:&modError];
        CHECK(emptyMods != nil && emptyMods.count == 0, @"空目录应为空列表");

        NSString *brokenPath = [modsDir stringByAppendingPathComponent:@"broken.jar"];
        [@"" writeToFile:brokenPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];

        NSArray<A2ResourceItem *> *items = [modProvider loadItems:&modError];
        CHECK(items.count == 1, @"坏包也应列出，实际 %lu", (unsigned long)items.count);
        A2ResourceItem *broken = items.firstObject;
        CHECK(broken != nil && !broken.isValid, @"坏包 valid 应为 NO");
        CHECK(broken.displayName.length > 0, @"坏包展示名不应为空");
        CHECK([broken.identifier isEqualToString:@"broken.jar"], @"identifier 应是文件名");

        CHECK([modProvider toggleItemWithIdentifier:@"broken.jar" enabled:NO error:&modError],
              @"禁用失败: %@", modError);
        CHECK([fm fileExistsAtPath:[modsDir stringByAppendingPathComponent:@"broken.jar.disabled"]],
              @"禁用应改名为 .disabled");

        NSArray<A2ResourceItem *> *disabledItems = [modProvider loadItems:&modError];
        CHECK(disabledItems.count == 1 && !disabledItems.firstObject.isEnabled, @"禁用态应反映在模型");

        CHECK([modProvider toggleItemWithIdentifier:@"broken.jar.disabled" enabled:YES error:&modError],
              @"重新启用失败: %@", modError);
        CHECK([fm fileExistsAtPath:brokenPath], @"重新启用应去掉 .disabled");

        CHECK([modProvider deleteItemWithIdentifier:@"broken.jar" error:&modError], @"删除失败: %@", modError);
        CHECK(![fm fileExistsAtPath:brokenPath], @"删除后文件应消失");

        A2ModResourceProvider *missingMods =
            [[A2ModResourceProvider alloc] initWithModsDirectory:[dir stringByAppendingPathComponent:@"no-mods"]];
        CHECK([missingMods loadItems:&modError].count == 0, @"目录缺失应为空列表");

        // ---------- ⑤ ResourcePack Provider（P3：靠 options.txt 启停 / 排序） ----------
        NSString *packsDir = [dir stringByAppendingPathComponent:@"resourcepacks"];
        NSString *gameDir = [dir stringByAppendingPathComponent:@"game"];
        [fm createDirectoryAtPath:packsDir withIntermediateDirectories:YES attributes:nil error:NULL];
        [fm createDirectoryAtPath:gameDir withIntermediateDirectories:YES attributes:nil error:NULL];
        [fm createDirectoryAtPath:[packsDir stringByAppendingPathComponent:@"packA"]
      withIntermediateDirectories:YES
                       attributes:nil
                            error:NULL];
        [fm createDirectoryAtPath:[packsDir stringByAppendingPathComponent:@"packB"]
      withIntermediateDirectories:YES
                       attributes:nil
                            error:NULL];

        // ⑤-1 游戏运行中（不可写）：不给开关/排序入口，强行调用返回 ReadOnly。
        A2ResourcePackResourceProvider *readOnlyProvider =
            [[A2ResourcePackResourceProvider alloc] initWithResourcePacksDirectory:packsDir
                                                                    gameDirectory:gameDir
                                                                  optionsWritable:NO];
        CHECK(readOnlyProvider.kind == A2ResourceKindResourcePack, @"Pack Provider kind");
        CHECK((readOnlyProvider.capabilities & A2ResourceCapabilityToggle) == 0,
              @"不可写时不应给开关");
        CHECK((readOnlyProvider.capabilities & A2ResourceCapabilityReorder) == 0,
              @"不可写时不应给排序");
        CHECK((readOnlyProvider.capabilities & A2ResourceCapabilityDelete) != 0, @"资源包应有 Delete");

        NSError *readOnlyError = nil;
        CHECK(![readOnlyProvider toggleItemWithIdentifier:@"packA" enabled:YES error:&readOnlyError],
              @"不可写时 toggle 应失败");
        CHECK(readOnlyError.code == A2ResourceErrorReadOnly, @"应返回 ReadOnly，实际 %ld",
              (long)readOnlyError.code);

        // ⑤-2 可写：Toggle | Reorder 出现在能力位里。
        A2ResourcePackResourceProvider *packProvider =
            [[A2ResourcePackResourceProvider alloc] initWithResourcePacksDirectory:packsDir
                                                                    gameDirectory:gameDir
                                                                  optionsWritable:YES];
        CHECK((packProvider.capabilities & A2ResourceCapabilityToggle) != 0, @"可写时应有 Toggle");
        CHECK((packProvider.capabilities & A2ResourceCapabilityReorder) != 0, @"可写时应有 Reorder");

        NSString *packOptionsPath = [gameDir stringByAppendingPathComponent:@"options.txt"];
        NSError *packError = nil;
        NSArray<A2ResourceItem *> *packItems = [packProvider loadItems:&packError];
        CHECK(packItems.count == 2, @"应列出 2 个资源包，实际 %lu", (unsigned long)packItems.count);
        for (A2ResourceItem *item in packItems) {
            CHECK(!item.isEnabled, @"没有 options.txt 时应全部未启用");
            CHECK(!item.isValid, @"无 pack.mcmeta 应判无效");
            CHECK((item.capabilities & A2ResourceCapabilityReorder) == 0,
                  @"未启用的包不应提供排序（优先级对它没有意义）");
        }

        // ⑤-3 启用：写进 options.txt，且首次写入要补 vanilla 基线。
        CHECK([packProvider toggleItemWithIdentifier:@"packA" enabled:YES error:&packError],
              @"启用 packA 失败: %@", packError);
        A2OptionsFile *written = [A2OptionsFile optionsAtPath:packOptionsPath error:&packError];
        NSArray<NSString *> *writtenList = [written stringListForKey:@"resourcePacks"];
        CHECK(writtenList.count == 2, @"列表应有 baseline + packA，实际 %@", writtenList);
        CHECK([writtenList[0] isEqualToString:@"vanilla"], @"应补 vanilla 基线，实际 %@", writtenList.firstObject);
        CHECK([writtenList[1] isEqualToString:@"file/packA"], @"本地包应带 file/ 前缀");

        packItems = [packProvider loadItems:NULL];
        CHECK(packItems.firstObject.isEnabled, @"启用后排在最前");
        CHECK([packItems.firstObject.identifier isEqualToString:@"packA"], @"最前应是 packA");
        CHECK((packItems.firstObject.capabilities & A2ResourceCapabilityReorder) != 0,
              @"已启用的包应有排序能力");

        // ⑤-4 再启用 packB：后启用 = 更高优先级 = 显示在最上面。
        CHECK([packProvider toggleItemWithIdentifier:@"packB" enabled:YES error:&packError],
              @"启用 packB 失败: %@", packError);
        packItems = [packProvider loadItems:NULL];
        CHECK([packItems.firstObject.identifier isEqualToString:@"packB"], @"后启用的应排最上，实际 %@",
              packItems.firstObject.identifier);

        // ⑤-5 排序：把 packB 下移一位 ⇒ packA 回到最上，内置锚点位置不动。
        CHECK([packProvider moveItemWithIdentifier:@"packB" toIndex:1 error:&packError],
              @"排序失败: %@", packError);
        packItems = [packProvider loadItems:NULL];
        CHECK([packItems.firstObject.identifier isEqualToString:@"packA"], @"下移后最上应是 packA，实际 %@",
              packItems.firstObject.identifier);

        written = [A2OptionsFile optionsAtPath:packOptionsPath error:NULL];
        writtenList = [written stringListForKey:@"resourcePacks"];
        CHECK(writtenList.count == 3, @"排序不应改变条目数量，实际 %@", writtenList);
        CHECK([writtenList.firstObject isEqualToString:@"vanilla"], @"内置锚点位置必须保持原样");
        CHECK([writtenList[2] isEqualToString:@"file/packA"], @"最后一位应是 packA（下移后成为最高优先级），实际 %@", writtenList);

        // ⑤-6 禁用：从列表里移除，文件本身保留。
        CHECK([packProvider toggleItemWithIdentifier:@"packB" enabled:NO error:&packError],
              @"禁用 packB 失败: %@", packError);
        written = [A2OptionsFile optionsAtPath:packOptionsPath error:NULL];
        writtenList = [written stringListForKey:@"resourcePacks"];
        CHECK(writtenList.count == 2 && ![writtenList containsObject:@"file/packB"],
              @"禁用后应从列表移除，实际 %@", writtenList);
        CHECK([fm fileExistsAtPath:[packsDir stringByAppendingPathComponent:@"packB"]],
              @"禁用不是删除：文件必须还在");

        // ⑤-7 删除仍然可用（真删目录）。
        CHECK([packProvider deleteItemWithIdentifier:@"packB" error:&packError], @"资源包删除失败: %@", packError);
        CHECK(![fm fileExistsAtPath:[packsDir stringByAppendingPathComponent:@"packB"]], @"删除后目录应消失");

        // ---------- ⑥ A2ResourcePackSelection 的锚点与顺序契约 ----------
        NSString *anchorsPath = [dir stringByAppendingPathComponent:@"anchors.txt"];
        NSString *anchorsSeed = @"resourcePacks:[\"vanilla\",\"fabric\",\"file/a.zip\"]\npauseOnLostFocus:false\n";
        [anchorsSeed writeToFile:anchorsPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];

        NSError *selError = nil;
        A2ResourcePackSelection *selection =
            [A2ResourcePackSelection selectionAtOptionsPath:anchorsPath error:&selError];
        CHECK(selection != nil, @"selection 读取失败: %@", selError);
        CHECK([selection isEnabledPackNamed:@"a.zip"], @"a.zip 应判为已启用");
        CHECK(![selection movePackNamed:@"a.zip" toDisplayIndex:1],
              @"只有一个已启用包时排序应返回「无改动」");

        CHECK([selection applyPackNamed:@"b.zip" enabled:YES], @"启用 b.zip 应产生改动");
        CHECK([[selection enabledPackNamesByPriority] isEqualToArray:(@[@"b.zip", @"a.zip"])],
              @"后启用的应排在显示顺序第一位，实际 %@", [selection enabledPackNamesByPriority]);
        CHECK(![selection applyPackNamed:@"a.zip" enabled:YES], @"重复启用应返回「无改动」（不写盘）");

        CHECK([selection movePackNamed:@"b.zip" toDisplayIndex:1], @"下移 b.zip 应成功");
        CHECK([selection save:&selError], @"写回失败: %@", selError);

        A2OptionsFile *afterSave = [A2OptionsFile optionsAtPath:anchorsPath error:NULL];
        NSArray<NSString *> *afterList = [afterSave stringListForKey:@"resourcePacks"];
        CHECK(afterList.count == 4, @"内置锚点数量不应变化，实际 %@", afterList);
        CHECK([afterList[0] isEqualToString:@"vanilla"] && [afterList[1] isEqualToString:@"fabric"],
              @"内置锚点位置不应变化，实际 %@", afterList);
        CHECK([afterList[2] isEqualToString:@"file/b.zip"] && [afterList[3] isEqualToString:@"file/a.zip"],
              @"应按「低→高优先级」写回（a.zip 在最上 = 最高），实际 %@", afterList);
        CHECK([[afterSave stringForKey:@"pauseOnLostFocus"] isEqualToString:@"false"],
              @"其它键必须原样保留");

        // ---------- ⑦ Store ----------
        A2ResourceStore *store = [[A2ResourceStore alloc] initWithProviders:@[modProvider, packProvider]];
        CHECK([store hasProviderForKind:A2ResourceKindMod], @"Store 应装配 Mod");
        CHECK([store hasProviderForKind:A2ResourceKindResourcePack], @"Store 应装配 ResourcePack");
        CHECK(![store hasProviderForKind:A2ResourceKindWorld], @"Store 不应装配 World");
        CHECK([store capabilitiesForKind:A2ResourceKindWorld] == A2ResourceCapabilityNone, @"未装配 Kind 能力为 None");
        CHECK([store itemsForKind:A2ResourceKindWorld error:NULL].count == 0, @"未装配 Kind 返回空列表");
        CHECK([store availableKinds].count == 2, @"可用 Kind 应有 2 个");

        [fm removeItemAtPath:dir error:NULL];

        printf("__A2RES_CHECKS=%ld\n", (long)gChecks);
        printf("__A2RES_FAILURES=%ld\n", (long)gFailures);
    }
    return gFailures == 0 ? 0 : 1;
}
