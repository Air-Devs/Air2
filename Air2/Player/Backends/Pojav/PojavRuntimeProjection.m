//
//  PojavRuntimeProjection.m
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

#import "PojavRuntimeProjection.h"

/// 实例名的缺省值。与上游 `ameVIInstanceName()` 的 fallback 一致（`utils.m`）。
static NSString *const kPojavDefaultInstanceName = @"default";

/// 上游 `POJAV_GAME_DIR` 的缺省叶子名（`init_setupMultiDir()` 里写死 `minecraft`）。
/// 本仓是多游戏目录，正常路径下用不到；只有调用方没给 gameDir 时才用。
static NSString *const kPojavDefaultGameDirLeaf = @"minecraft";

@interface PojavRuntimeProjection ()
// 只声明私有 init，不重复声明 ivar —— 头里的 readonly 属性会自动合成 `_xxx`，
// 再写一遍同名 ivar 是 duplicate instance variable。
- (instancetype)initWithGameDir:(nullable NSString *)gameDir
                      pojavHome:(nullable NSString *)pojavHome
                       javaHome:(nullable NSString *)javaHome
                      javaMajor:(NSInteger)javaMajor
                     rendererID:(nullable NSString *)rendererID
                   instanceName:(nullable NSString *)instanceName
                          flags:(PojavRuntimeFlags)flags;
@end

@implementation PojavRuntimeProjection

+ (instancetype)projectionWithGameDir:(NSString *)gameDir
                            pojavHome:(NSString *)pojavHome
                             javaHome:(NSString *)javaHome
                            javaMajor:(NSInteger)javaMajor
                           rendererID:(NSString *)rendererID
                         instanceName:(NSString *)instanceName
                                flags:(PojavRuntimeFlags)flags {
    return [[self alloc] initWithGameDir:gameDir
                               pojavHome:pojavHome
                                javaHome:javaHome
                               javaMajor:javaMajor
                              rendererID:rendererID
                            instanceName:instanceName
                                   flags:flags];
}

- (instancetype)initWithGameDir:(NSString *)gameDir
                      pojavHome:(NSString *)pojavHome
                       javaHome:(NSString *)javaHome
                      javaMajor:(NSInteger)javaMajor
                     rendererID:(NSString *)rendererID
                   instanceName:(NSString *)instanceName
                          flags:(PojavRuntimeFlags)flags {
    self = [super init];
    if (self == nil) return nil;

    NSMutableArray<NSString *> *errors = [NSMutableArray array];
    NSMutableArray<NSString *> *warnings = [NSMutableArray array];

    // ---- ① POJAV_HOME：整条链的根，没有它后面全部作废 ----
    if (pojavHome.length == 0) {
        [errors addObject:@"pojavHome 缺失：无法确定 POJAV_HOME，"
                          @"JVM 的 -Duser.home 会拿到 (null)，"
                          @"MobileGlues 的 MG_DIR_PATH 会变成 (null)/MG"];
    } else if (!pojavHome.isAbsolutePath) {
        [errors addObject:[NSString stringWithFormat:
                           @"pojavHome 不是绝对路径（%@）："
                           @"上游拿它做 chdir 与 -Duser.home，相对路径会随 CWD 漂移",
                           pojavHome]];
    } else {
        _pojavHome = [pojavHome copy];
    }

    // ---- ② javaHome：只有它决定 JLI 候选与 -Djava.home ----
    if (javaHome.length == 0) {
        [errors addObject:@"javaHome 缺失：无法定位 libjli，dlopen 会失败"];
    } else if (!javaHome.isAbsolutePath) {
        [errors addObject:[NSString stringWithFormat:
                           @"javaHome 不是绝对路径（%@）", javaHome]];
    } else {
        _javaHome = [javaHome copy];
    }

    _javaMajor = javaMajor;
    if (javaMajor <= 0) {
        [warnings addObject:@"javaMajor 未提供：JLI 候选按 java 11+ 的布局排（lib/libjli.dylib 优先）"];
    }

    // ---- ③ 实例名：上游语义是「取最后一段」防穿越，这里保持一致但不静默 ----
    NSString *inst = instanceName;
    if (inst.length == 0) {
        inst = kPojavDefaultInstanceName;
        [warnings addObject:[NSString stringWithFormat:
                             @"instanceName 为空，已用 %@ —— "
                             @"多个版本的渲染器偏好会共用同一个 instances/%@/MG",
                             kPojavDefaultInstanceName, kPojavDefaultInstanceName]];
    } else if ([inst rangeOfString:@"/"].location != NSNotFound) {
        NSString *leaf = inst.lastPathComponent;
        [warnings addObject:[NSString stringWithFormat:
                             @"instanceName 含路径分隔符（%@），已按上游语义取最后一段 %@",
                             inst, leaf.length > 0 ? leaf : @"(空)"]];
        inst = leaf;
        if (inst.length == 0) inst = kPojavDefaultInstanceName;
    }
    _instanceName = [inst copy];

    // ---- ④ gameDir：本仓是多游戏目录，缺它只能退回上游默认并明确告知 ----
    if (gameDir.length == 0) {
        if (_pojavHome != nil) {
            _gameDir = [[_pojavHome stringByAppendingPathComponent:kPojavDefaultGameDirLeaf] copy];
            [warnings addObject:[NSString stringWithFormat:
                                 @"gameDir 未提供，已退回上游默认 %@ —— "
                                 @"若本仓选中的游戏目录不在这里，JVM 会满屏 FileNotFoundException",
                                 _gameDir]];
        } else {
            [errors addObject:@"gameDir 缺失且 pojavHome 也不可用：无法确定游戏根目录"];
        }
    } else if (!gameDir.isAbsolutePath) {
        [errors addObject:[NSString stringWithFormat:
                           @"gameDir 不是绝对路径（%@）：chdir 与 assets 查找都会失败",
                           gameDir]];
    } else {
        _gameDir = [gameDir copy];
    }

    _rendererID = rendererID.length > 0 ? [rendererID copy] : nil;
    if (_rendererID == nil) {
        [warnings addObject:@"rendererID 未提供：不注入 AMETHYST_RENDERER，"
                          @"上游会走它自己的默认渲染器，可能与用户所选不一致"];
    }

    _flags = flags;

    // ---- ⑤ 派生路径：只在根齐了才算 ----
    if (_pojavHome != nil) {
        _instanceRoot = [[[_pojavHome stringByAppendingPathComponent:@"instances"]
                          stringByAppendingPathComponent:_instanceName] copy];
        _instanceLogsDir = [[_instanceRoot stringByAppendingPathComponent:@"logs"] copy];
        _instanceMGDir = [[_instanceRoot stringByAppendingPathComponent:@"MG"] copy];
        _latestLogPath = [[_pojavHome stringByAppendingPathComponent:@"latestlog.txt"] copy];
    }

    // ---- ⑥ JLI 候选：java 8 与 11+ 的布局不同，这是唯一实现处 ----
    if (_javaHome != nil) {
        NSArray<NSString *> *relative = (javaMajor == 8)
            ? @[ @"lib/jli/libjli.dylib",
                 @"lib/server/libjli.dylib",
                 @"lib/libjli.dylib",
                 @"jre/lib/libjli.dylib" ]
            : @[ @"lib/libjli.dylib",
                 @"lib/server/libjli.dylib",
                 @"lib/jli/libjli.dylib",
                 @"jre/lib/libjli.dylib" ];
        NSMutableArray<NSString *> *cands = [NSMutableArray arrayWithCapacity:relative.count];
        for (NSString *rel in relative) {
            [cands addObject:[_javaHome stringByAppendingPathComponent:rel]];
        }
        _jliPathCandidates = [cands copy];
    } else {
        _jliPathCandidates = @[];
    }

    // ---- ⑦ 环境字典：只放「纯数据能确定」的键 ----
    NSMutableDictionary<NSString *, NSString *> *env = [NSMutableDictionary dictionary];
    if (_pojavHome != nil)  env[@"POJAV_HOME"] = _pojavHome;
    if (_gameDir != nil)    env[@"POJAV_GAME_DIR"] = _gameDir;
    if (_instanceMGDir)     env[@"MG_DIR_PATH"] = _instanceMGDir;
    if (_rendererID != nil) env[@"AMETHYST_RENDERER"] = _rendererID;
    if ((flags & PojavRuntimeFlagDisableVSync) != 0) env[@"POJAV_DISABLE_VSYNC"] = @"1";
    _environmentVariables = [env copy];

    _errors = [errors copy];
    _warnings = [warnings copy];

    return self;
}

- (BOOL)isUsable {
    return _errors.count == 0;
}

- (NSString *)criterionLine {
    return [NSString stringWithFormat:
            @"[POJAV-PROJ] home=%@ game=%@ inst=%@ java=%@ renderer=%@ usable=%d warn=%lu",
            _pojavHome ?: @"(nil)",
            _gameDir ?: @"(nil)",
            _instanceName ?: @"(nil)",
            _javaHome ?: @"(nil)",
            _rendererID ?: @"(nil)",
            self.isUsable ? 1 : 0,
            (unsigned long)_warnings.count];
}

@end
