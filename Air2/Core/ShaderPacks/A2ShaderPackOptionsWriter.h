//
//  A2ShaderPackOptionsWriter.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  把用户改动写成**光影包副本**，绝不碰原 zip。
//
//  输出：同目录 `<原名>-a2opts.zip`。
//  只重写声明了被改选项的那几个条目（BSL 是 shaders/lib/settings.glsl，
//  Complementary 是 shaders/lib/common.glsl），其它条目原样搬运。
//

#import <Foundation/Foundation.h>
#import "A2ShaderPackOptionsDocument.h"

NS_ASSUME_NONNULL_BEGIN

@interface A2ShaderPackOptionsWriter : NSObject

/// `BSL_v10.1.8.zip` -> `BSL_v10.1.8-a2opts.zip`；已经是 `-a2opts` 的包保持同名。
+ (NSString *)defaultOutputPathForPackPath:(NSString *)packPath;

/// 写副本。没有任何改动时复制原 zip（同样返回 YES）。
/// 先写同目录临时文件，再用 POSIX rename 原子替换目标；失败时旧副本保持原样。
/// outputPath 等于 document.packPath 时直接拒绝，绝不原地改写原包。
+ (BOOL)writeDocument:(A2ShaderPackOptionsDocument *)document
               toPath:(NSString *)outputPath
                error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
