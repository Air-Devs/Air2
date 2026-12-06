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
#import "A2NBTReader.h"
#import "A2World.h"
#import "A2WorldScanner.h"
#import "A2WorldResourceProvider.h"
#import "A2ScreenshotResourceProvider.h"
#import <zlib.h>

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

// ---------- NBT 夹具构造（只为测试，够用即可） ----------

static void A2AppendU8(NSMutableData *d, uint8_t v) {
    [d appendBytes:&v length:1];
}

static void A2AppendU16(NSMutableData *d, uint16_t v) {
    uint8_t b[2] = { (uint8_t)(v >> 8), (uint8_t)(v & 0xff) };
    [d appendBytes:b length:2];
}

static void A2AppendI32(NSMutableData *d, int32_t v) {
    uint32_t u = (uint32_t)v;
    uint8_t b[4] = { (uint8_t)(u >> 24), (uint8_t)(u >> 16), (uint8_t)(u >> 8), (uint8_t)u };
    [d appendBytes:b length:4];
}

static void A2AppendI64(NSMutableData *d, int64_t v) {
    uint64_t u = (uint64_t)v;
    uint8_t b[8];
    for (int i = 0; i < 8; i++) {
        b[i] = (uint8_t)(u >> (56 - 8 * i));
    }
    [d appendBytes:b length:8];
}

static void A2AppendString(NSMutableData *d, NSString *string) {
    NSData *utf8 = [string dataUsingEncoding:NSUTF8StringEncoding];
    A2AppendU16(d, (uint16_t)utf8.length);
    [d appendData:utf8];
}

static void A2AppendHeader(NSMutableData *d, uint8_t tag, NSString *name) {
    A2AppendU8(d, tag);
    A2AppendString(d, name);
}

/// 造一份最小的 level.dat 结构（与真实文件同形，只是字段少）。
static NSData *A2MakeLevelDat(NSString *levelName,
                              int64_t lastPlayedMs,
                              int32_t gameType,
                              NSString *versionName,
                              BOOL hardcore) {
    NSMutableData *d = [NSMutableData data];
    A2AppendU8(d, 10);                 // TAG_Compound（根）
    A2AppendString(d, @"");            // 根名为空串（MC 惯例）
    A2AppendHeader(d, 10, @"Data");
    A2AppendHeader(d, 8, @"LevelName");
    A2AppendString(d, levelName);
    A2AppendHeader(d, 4, @"LastPlayed");
    A2AppendI64(d, lastPlayedMs);
    A2AppendHeader(d, 3, @"GameType");
    A2AppendI32(d, gameType);
    A2AppendHeader(d, 1, @"hardcore");
    A2AppendU8(d, hardcore ? 1 : 0);
    A2AppendHeader(d, 10, @"Version");
    A2AppendHeader(d, 8, @"Name");
    A2AppendString(d, versionName);
    A2AppendU8(d, 0);                  // Version 结束
    A2AppendU8(d, 0);                  // Data 结束
    A2AppendU8(d, 0);                  // 根结束
    return d;
}

/// gzip 压缩（走 zlib 的 gzip 封装，正是 level.dat 的真实形态）。
static NSData *A2Gzip(NSData *data) {
    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    if (deflateInit2(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 15 + 16, 8,
                     Z_DEFAULT_STRATEGY) != Z_OK) {
        return nil;
    }
    NSMutableData *out = [NSMutableData dataWithLength:data.length + 1024];
    stream.next_in = (Bytef *)data.bytes;
    stream.avail_in = (uInt)data.length;
    stream.next_out = (Bytef *)out.mutableBytes;
    stream.avail_out = (uInt)out.length;

    int status = deflate(&stream, Z_FINISH);
    if (status != Z_STREAM_END) {
        deflateEnd(&stream);
        return nil;
    }
    out.length = (NSUInteger)stream.total_out;
    deflateEnd(&stream);
    return out;
}

static A2World *worldForDirectory(NSArray<A2World *> *worlds, NSString *name) {
    for (A2World *world in worlds) {
        if ([world.directoryName isEqualToString:name]) {
            return world;
        }
    }
    return nil;
}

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

        // ---------- ⑦ 世界：NBT 读取 / 扫描 / Provider ----------
        NSData *levelDat = A2MakeLevelDat(@"我的世界", 1700000000000LL, 1, @"1.20.4", YES);
        CHECK(levelDat.length > 0, @"夹具构造失败");

        NSError *nbtError = nil;
        NSDictionary *rawRoot = [A2NBTReader compoundFromData:levelDat error:&nbtError];
        CHECK(rawRoot != nil, @"裸 NBT 解析失败: %@", nbtError);
        NSDictionary *dataDict = rawRoot[@"Data"];
        CHECK([dataDict[@"LevelName"] isEqualToString:@"我的世界"], @"LevelName 解析错");
        CHECK([dataDict[@"LastPlayed"] longLongValue] == 1700000000000LL, @"LastPlayed 解析错");
        CHECK([dataDict[@"GameType"] intValue] == 1, @"GameType 解析错");
        CHECK([dataDict[@"hardcore"] boolValue], @"hardcore 解析错");
        CHECK([dataDict[@"Version"][@"Name"] isEqualToString:@"1.20.4"], @"嵌套复合标签解析错");

        NSData *gzipped = A2Gzip(levelDat);
        CHECK(gzipped.length > 0, @"gzip 夹具构造失败");
        NSDictionary *gzipRoot = [A2NBTReader compoundFromData:gzipped error:&nbtError];
        CHECK(gzipRoot != nil, @"gzip NBT 解析失败: %@", nbtError);
        CHECK([[gzipRoot[@"Data"] objectForKey:@"LevelName"] isEqualToString:@"我的世界"],
              @"gzip 路径应解出同一份内容");

        NSError *badError = nil;
        CHECK([A2NBTReader compoundFromData:[@"not nbt at all" dataUsingEncoding:NSUTF8StringEncoding]
                                      error:&badError] == nil, @"垃圾数据必须解析失败");
        CHECK(badError.code == A2ResourceErrorInvalidContent, @"应返回 InvalidContent");

        // ⑦-1 扫描：一个正常世界 + 一个缺 level.dat 的残骸 + 一个散文件（应被跳过）
        NSString *savesDir = [dir stringByAppendingPathComponent:@"saves"];
        [fm createDirectoryAtPath:savesDir withIntermediateDirectories:YES attributes:nil error:NULL];
        NSString *worldA = [savesDir stringByAppendingPathComponent:@"worldA"];
        [fm createDirectoryAtPath:worldA withIntermediateDirectories:YES attributes:nil error:NULL];
        CHECK([gzipped writeToFile:[worldA stringByAppendingPathComponent:@"level.dat"] atomically:YES],
              @"写 level.dat 失败");
        [[@"PNG" dataUsingEncoding:NSUTF8StringEncoding]
            writeToFile:[worldA stringByAppendingPathComponent:@"icon.png"] atomically:YES];
        [fm createDirectoryAtPath:[savesDir stringByAppendingPathComponent:@"brokenWorld"]
      withIntermediateDirectories:YES
                       attributes:nil
                            error:NULL];
        [[@"x" dataUsingEncoding:NSUTF8StringEncoding]
            writeToFile:[savesDir stringByAppendingPathComponent:@"stray.txt"] atomically:YES];

        A2WorldScanner *scanner = [[A2WorldScanner alloc] initWithSavesDirectory:savesDir];
        NSError *scanErr = nil;
        NSArray<A2World *> *worlds = [scanner scanWorlds:&scanErr];
        CHECK(worlds != nil, @"扫描失败: %@", scanErr);
        CHECK(worlds.count == 2, @"应扫出 2 个世界（散文件跳过），实际 %lu", (unsigned long)worlds.count);

        A2World *goodWorld = worldForDirectory(worlds, @"worldA");
        CHECK(goodWorld != nil, @"worldA 缺失");
        CHECK(goodWorld.isValid, @"worldA 应判有效");
        CHECK([goodWorld.levelName isEqualToString:@"我的世界"], @"世界名应取自 level.dat");
        CHECK(goodWorld.gameMode == A2WorldGameModeCreative, @"游戏模式应为创造");
        CHECK(goodWorld.isHardcore, @"应识别极限模式");
        CHECK([goodWorld.versionName isEqualToString:@"1.20.4"], @"版本名解析错");
        CHECK(goodWorld.iconPath != nil, @"应找到 icon.png");
        CHECK([[A2WorldGameModeDisplayName(goodWorld.gameMode) description] isEqualToString:@"创造"],
              @"模式中文名错");

        A2World *brokenWorld = worldForDirectory(worlds, @"brokenWorld");
        CHECK(brokenWorld != nil, @"残骸目录也必须列出（否则用户以为存档被吞了）");
        CHECK(!brokenWorld.isValid, @"缺 level.dat 应判无效");
        CHECK([brokenWorld.levelName isEqualToString:@"brokenWorld"], @"无效世界应回落目录名");

        // ⑦-2 排序：有时间戳的在前
        CHECK([worlds.firstObject.directoryName isEqualToString:@"worldA"], @"最近玩过的应排最上");

        // ⑦-3 Provider：能力位 / 复制 / 删除
        A2WorldResourceProvider *worldProvider =
            [[A2WorldResourceProvider alloc] initWithSavesDirectory:savesDir];
        CHECK(worldProvider.kind == A2ResourceKindWorld, @"World Provider kind");
        CHECK((worldProvider.capabilities & A2ResourceCapabilityToggle) == 0, @"存档不应有开关");
        CHECK((worldProvider.capabilities & A2ResourceCapabilityDuplicate) != 0, @"存档应可复制");

        NSError *worldErr = nil;
        NSArray<A2ResourceItem *> *worldItems = [worldProvider loadItems:&worldErr];
        CHECK(worldItems.count == 2, @"Provider 应列出 2 个，实际 %lu", (unsigned long)worldItems.count);
        for (A2ResourceItem *item in worldItems) {
            CHECK((item.capabilities & A2ResourceCapabilityToggle) == 0, @"存档条目不应有开关能力");
            if ([item.identifier isEqualToString:@"worldA"]) {
                CHECK(item.isValid, @"正常世界条目应有效");
                CHECK((item.capabilities & A2ResourceCapabilityDuplicate) != 0, @"有效世界应可复制");
            } else {
                CHECK(!item.isValid, @"残骸条目应无效");
                CHECK((item.capabilities & A2ResourceCapabilityDuplicate) == 0,
                      @"坏存档不应提供复制（复制坏存档没有意义）");
                CHECK((item.capabilities & A2ResourceCapabilityDelete) != 0, @"坏存档必须可删");
            }
        }

        CHECK(![worldProvider toggleItemWithIdentifier:@"worldA" enabled:NO error:&worldErr],
              @"存档 toggle 应失败");
        CHECK(worldErr.code == A2ResourceErrorUnsupported, @"应返回 Unsupported");

        NSError *dupErr = nil;
        NSString *copyName = [worldProvider duplicateItemWithIdentifier:@"worldA" error:&dupErr];
        CHECK([copyName isEqualToString:@"worldA 副本"], @"首次复制名错: %@", copyName);
        CHECK([fm fileExistsAtPath:[savesDir stringByAppendingPathComponent:@"worldA 副本"]],
              @"复制出的目录应存在");
        NSString *secondName = [worldProvider duplicateItemWithIdentifier:@"worldA" error:&dupErr];
        CHECK([secondName isEqualToString:@"worldA 副本 2"], @"再次复制应递增命名，实际 %@", secondName);

        CHECK([worldProvider deleteItemWithIdentifier:@"worldA 副本" error:&worldErr],
              @"删除复制体失败: %@", worldErr);
        CHECK(![fm fileExistsAtPath:[savesDir stringByAppendingPathComponent:@"worldA 副本"]],
              @"删除后应消失");
        CHECK([fm fileExistsAtPath:worldA], @"删副本不应动到原件");

        // ---------- ⑧ 截图：只列图片、按时间倒序、可删可预览 ----------
        NSString *shotsDir = [dir stringByAppendingPathComponent:@"screenshots"];
        [fm createDirectoryAtPath:shotsDir withIntermediateDirectories:YES attributes:nil error:NULL];

        NSString *oldShot = [shotsDir stringByAppendingPathComponent:@"2024-01-01_10.00.00.png"];
        NSString *newShot = [shotsDir stringByAppendingPathComponent:@"2024-02-02_11.00.00.png"];
        [@"PNG1" writeToFile:oldShot atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        [@"PNG2" writeToFile:newShot atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        [@"x" writeToFile:[shotsDir stringByAppendingPathComponent:@"notes.txt"]
               atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        [fm setAttributes:@{ NSFileModificationDate: [NSDate dateWithTimeIntervalSince1970:1700000000] }
             ofItemAtPath:oldShot error:NULL];
        [fm setAttributes:@{ NSFileModificationDate: [NSDate dateWithTimeIntervalSince1970:1710000000] }
             ofItemAtPath:newShot error:NULL];

        A2ScreenshotResourceProvider *shotProvider =
            [[A2ScreenshotResourceProvider alloc] initWithScreenshotsDirectory:shotsDir];
        CHECK(shotProvider.kind == A2ResourceKindScreenshot, @"Screenshot Provider kind");
        CHECK((shotProvider.capabilities & A2ResourceCapabilityDelete) != 0, @"截图应可删");
        CHECK((shotProvider.capabilities & A2ResourceCapabilityPreview) != 0, @"截图应可预览");
        CHECK((shotProvider.capabilities & A2ResourceCapabilityToggle) == 0, @"截图不应有开关");

        NSError *shotError = nil;
        NSArray<A2ResourceItem *> *shots = [shotProvider loadItems:&shotError];
        CHECK(shots.count == 2, @"只应列出 2 张图片（.txt 跳过），实际 %lu", (unsigned long)shots.count);
        CHECK([shots.firstObject.identifier isEqualToString:@"2024-02-02_11.00.00.png"],
              @"新截图应排最上，实际 %@", shots.firstObject.identifier);
        CHECK([shots.firstObject.displayName isEqualToString:@"2024-02-02_11.00.00"],
              @"显示名应去掉扩展名");
        CHECK([shots.firstObject.iconPath isEqualToString:newShot], @"iconPath 应指向原图");
        CHECK(shots.firstObject.subtitle.length > 0, @"应有大小信息");

        NSError *shotToggleError = nil;
        CHECK(![shotProvider toggleItemWithIdentifier:shots.firstObject.identifier
                                              enabled:NO
                                                error:&shotToggleError],
              @"截图 toggle 应失败");
        CHECK(shotToggleError.code == A2ResourceErrorUnsupported, @"应返回 Unsupported");

        CHECK([shotProvider deleteItemWithIdentifier:shots.lastObject.identifier error:&shotError],
              @"删除截图失败: %@", shotError);
        CHECK(![fm fileExistsAtPath:oldShot], @"删除后文件应消失");
        CHECK([fm fileExistsAtPath:newShot], @"不应误删另一张");
        CHECK([fm fileExistsAtPath:[shotsDir stringByAppendingPathComponent:@"notes.txt"]],
              @"非图片文件不应被 Provider 动到");

        // ---------- ⑨ Store ----------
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
