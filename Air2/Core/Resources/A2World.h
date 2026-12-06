//
//  A2World.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  本地存档（saves 目录下的一个世界）—— level.dat 的解析结果。
//
//  只描述「读出来的事实」，不做格式化：显示成什么样由 Provider 决定，
//  UI 不再二次加工。
//
//  ★为什么没有 rename★
//    世界名有两个来源：目录名与 level.dat 里的 `Data.LevelName`，游戏读的是后者。
//    只改目录名会让「启动器里叫新名、游戏里还是旧名」。正确做法要写回 NBT
//    （重新序列化 + gzip），一旦写错就是玩家存档报废 —— 本期不做，
//    也不提供「假装能改名」的入口。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, A2WorldGameMode) {
    A2WorldGameModeUnknown = -1,
    A2WorldGameModeSurvival = 0,
    A2WorldGameModeCreative = 1,
    A2WorldGameModeAdventure = 2,
    A2WorldGameModeSpectator = 3,
};

/// 游戏模式的中文名（未知返回 nil）。
FOUNDATION_EXPORT NSString * _Nullable A2WorldGameModeDisplayName(A2WorldGameMode mode);

@interface A2World : NSObject

/// 磁盘目录名（删除 / 复制时用它定位，原样保留）。
@property (nonatomic, copy, readonly) NSString *directoryName;

/// level.dat 里的世界名；解析不到时回落为目录名。
@property (nonatomic, copy, readonly) NSString *levelName;

/// 最后游玩时间（level.dat 的 LastPlayed，毫秒时间戳）；缺失为 nil。
@property (nonatomic, strong, readonly, nullable) NSDate *lastPlayed;

/// 游戏模式。
@property (nonatomic, assign, readonly) A2WorldGameMode gameMode;

/// 创建/升级该世界的游戏版本名（如 1.20.4）；缺失为 nil。
@property (nonatomic, copy, readonly, nullable) NSString *versionName;

/// 极限模式。
@property (nonatomic, assign, readonly, getter=isHardcore) BOOL hardcore;

/// 世界图标（saves/<目录>/icon.png），不存在为 nil。
@property (nonatomic, copy, readonly, nullable) NSString *iconPath;

/// level.dat 是否解析成功（失败时仍列出，UI 灰显且不给「复制」以外的动作）。
@property (nonatomic, assign, readonly, getter=isValid) BOOL valid;

/// 解析失败的原因（valid=NO 时有值）。
@property (nonatomic, copy, readonly, nullable) NSString *invalidReason;

- (instancetype)initWithDirectoryName:(NSString *)directoryName
                            levelName:(nullable NSString *)levelName
                           lastPlayed:(nullable NSDate *)lastPlayed
                             gameMode:(A2WorldGameMode)gameMode
                          versionName:(nullable NSString *)versionName
                             hardcore:(BOOL)hardcore
                             iconPath:(nullable NSString *)iconPath
                                valid:(BOOL)valid
                        invalidReason:(nullable NSString *)invalidReason NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
