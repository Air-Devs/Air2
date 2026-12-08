//
//  A2SettingsValue.m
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

#import "A2SettingsValue.h"
#import <math.h>

@implementation A2SettingsValue

+ (BOOL)isJSONSafe:(nullable id)value {
    return [self firstUnsafePathInValue:value] == nil;
}

+ (nullable NSString *)firstUnsafePathInValue:(nullable id)value {
    if (value == nil) return nil;
    return [self pathInValue:value prefix:@"v"];
}

/// 递归找第一个不合法的位置。返回 `v` / `v.0` / `v.a.b` 这类路径。
///
/// ★为什么自己走一遍、而不是只信 `isValidJSONObject:`★
/// 那个 API 在「顶层必须是数组/字典」之外，对 NaN / ±Inf 的判定在历史上
/// **各平台不一致**（有的版本认，有的不认）。而 `dataWithJSONObject:` 一定失败 ——
/// 也就是说「信它」的代价是偶尔放行一个必定导致整次保存丢失的值。
/// 这里按 `dataWithJSONObject:` 的实际接受集合自己判，行为是确定的。
+ (nullable NSString *)pathInValue:(id)value prefix:(NSString *)prefix {
    if (value == nil) return prefix;                     // nil 不该出现在容器里

    if ([value isKindOfClass:[NSString class]] || [value isKindOfClass:[NSNull class]]) {
        return nil;
    }

    if ([value isKindOfClass:[NSNumber class]]) {
        // NaN / ±Inf 是 NSNumber，但 JSON 没有它们（`isValidJSONObject:` 也拒绝）。
        // ★必须单独判★：`@(NAN)` 看上去人畜无害，写进去就是整次保存丢失。
        double d = [(NSNumber *)value doubleValue];
        return (isnan(d) || isinf(d)) ? prefix : nil;
    }

    if ([value isKindOfClass:[NSArray class]]) {
        NSArray *arr = (NSArray *)value;
        for (NSUInteger i = 0; i < arr.count; i++) {
            NSString *sub = [NSString stringWithFormat:@"%@.%lu", prefix, (unsigned long)i];
            NSString *bad = [self pathInValue:arr[i] prefix:sub];
            if (bad) return bad;
        }
        return nil;
    }

    if ([value isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)value;
        for (id key in dict) {
            // JSON 的对象键必须是字符串。`@{@1: @"x"}` 这种看着能存，实际不能。
            if (![key isKindOfClass:[NSString class]]) {
                return [NSString stringWithFormat:@"%@.<非字符串键 %@>",
                        prefix, NSStringFromClass([key class])];
            }
            NSString *sub = [NSString stringWithFormat:@"%@.%@", prefix, key];
            NSString *bad = [self pathInValue:dict[key] prefix:sub];
            if (bad) return bad;
        }
        return nil;
    }

    // NSDate / NSData / NSSet / 自定义对象 … 一律不安全。
    return [NSString stringWithFormat:@"%@.<%@>", prefix, NSStringFromClass([value class])];
}

@end
