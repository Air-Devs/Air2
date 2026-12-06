//
//  A2NBTReader.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  最小 NBT 读取器 —— 只为「读懂 level.dat」而存在。
//
//  ★为什么自己写★
//    存档列表要显示世界名、最后游玩时间、游戏模式、版本，这些全在 saves/<世界>/level.dat
//    （gzip 压缩的 NBT 二进制）。仓库里没有 NBT 依赖，也不该为了四个字段拖进一个库。
//    读取器只做「解析成 Foundation 对象」，不做写入 —— 写回 level.dat 需要完整的
//    NBT 序列化与重新压缩，风险远大于收益（改错了就是玩家存档报废），不在本期范围。
//
//  ★映射规则★
//    TAG_Compound → NSDictionary      TAG_List     → NSArray
//    TAG_String   → NSString          TAG_Byte     → NSNumber(char)
//    TAG_Short/Int/Long/Float/Double → NSNumber
//    TAG_Byte_Array → NSData          TAG_Int_Array / TAG_Long_Array → NSArray<NSNumber *>
//
//  ★安全★
//    · 全程带边界检查，任何越界只返回 nil + error，不读脏内存；
//    · 递归深度上限（防畸形文件把栈打爆）；
//    · 压缩流用 zlib，且解压后大小上限 64 MB（level.dat 通常只有几十 KB）。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface A2NBTReader : NSObject

/// 读文件并解析根复合标签（自动识别 gzip / zlib / 未压缩）。
+ (nullable NSDictionary<NSString *, id> *)compoundAtPath:(NSString *)path error:(NSError **)error;

/// 从内存数据解析根复合标签（测试用）。
+ (nullable NSDictionary<NSString *, id> *)compoundFromData:(NSData *)data error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
