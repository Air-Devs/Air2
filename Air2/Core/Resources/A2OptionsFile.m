//
//  A2OptionsFile.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2OptionsFile.h"
#import "A2ResourceError.h"

@interface A2OptionsFile ()
@property (nonatomic, copy) NSString *path;
@property (nonatomic, strong) NSMutableArray<NSString *> *order;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *values;
@end

/// 解析 `["a","b"]` 形式的列表；逐字符处理引号，避免文件名里含逗号时被切错。
static NSArray<NSString *> *A2ParseOptionsList(NSString *raw) {
    NSString *s = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (s.length >= 2 && [s hasPrefix:@"["] && [s hasSuffix:@"]"]) {
        s = [s substringWithRange:NSMakeRange(1, s.length - 2)];
    }

    NSMutableArray<NSString *> *result = [NSMutableArray array];
    NSMutableString *current = [NSMutableString string];
    BOOL inQuote = NO;

    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c == '"') {
            inQuote = !inQuote;
            continue;
        }
        if (c == ',' && !inQuote) {
            NSString *piece = [current stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (piece.length > 0) {
                [result addObject:piece];
            }
            [current setString:@""];
            continue;
        }
        [current appendFormat:@"%C", c];
    }

    NSString *piece = [current stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (piece.length > 0) {
        [result addObject:piece];
    }
    return result;
}

@implementation A2OptionsFile

- (instancetype)init {
    // 与头文件 NS_UNAVAILABLE 对应：必须走 optionsAtPath:。
    return nil;
}

+ (nullable instancetype)optionsAtPath:(NSString *)path error:(NSError **)error {
    if (path.length == 0) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorInvalidName, @"options.txt 路径为空");
        }
        return nil;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) {
        // 首次启动前没有 options.txt 是正常状态：空配置，写回时再创建。
        return [[self alloc] initWithPath:path text:@""];
    }

    NSError *readError = nil;
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&readError];
    if (text == nil) {
        // 老存档可能是 Latin-1；再试一次，仍失败才算错。
        text = [NSString stringWithContentsOfFile:path encoding:NSISOLatin1StringEncoding error:&readError];
    }
    if (text == nil) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorIO, @"读取 options.txt 失败");
        }
        return nil;
    }
    return [[self alloc] initWithPath:path text:text];
}

- (instancetype)initWithPath:(NSString *)path text:(NSString *)text {
    self = [super init];
    if (self) {
        _path = [path copy];
        _order = [NSMutableArray array];
        _values = [NSMutableDictionary dictionary];
        [self parseText:text];
    }
    return self;
}

- (void)parseText:(NSString *)text {
    [text enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
        NSString *cleanLine = [line stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]];
        if (cleanLine.length == 0) {
            return;
        }
        NSRange colon = [cleanLine rangeOfString:@":"];
        if (colon.location == NSNotFound) {
            return;
        }
        NSString *key = [[cleanLine substringToIndex:colon.location]
                         stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (key.length == 0) {
            return;
        }
        NSString *value = [cleanLine substringFromIndex:colon.location + 1];
        if (self.values[key] == nil) {
            [self.order addObject:key];
        }
        self.values[key] = value;
    }];
}

- (nullable NSString *)stringForKey:(NSString *)key {
    if (key.length == 0) {
        return nil;
    }
    return self.values[key];
}

- (void)setString:(nullable NSString *)value forKey:(NSString *)key {
    if (key.length == 0) {
        return;
    }
    if (value == nil) {
        if (self.values[key] != nil) {
            [self.values removeObjectForKey:key];
            [self.order removeObject:key];
        }
        return;
    }
    if (self.values[key] == nil) {
        [self.order addObject:key];
    }
    self.values[key] = value;
}

- (NSArray<NSString *> *)stringListForKey:(NSString *)key {
    NSString *raw = [self stringForKey:key];
    if (raw == nil) {
        return @[];
    }
    return A2ParseOptionsList(raw);
}

- (void)setStringList:(NSArray<NSString *> *)values forKey:(NSString *)key {
    NSMutableArray<NSString *> *quoted = [NSMutableArray arrayWithCapacity:values.count];
    for (NSString *value in values) {
        [quoted addObject:[NSString stringWithFormat:@"\"%@\"", value]];
    }
    NSString *raw = [NSString stringWithFormat:@"[%@]", [quoted componentsJoinedByString:@","]];
    [self setString:raw forKey:key];
}

- (BOOL)write:(NSError **)error {
    return [self writeToPath:self.path error:error];
}

- (BOOL)writeToPath:(NSString *)path error:(NSError **)error {
    if (path.length == 0) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorInvalidName, @"写入路径为空");
        }
        return NO;
    }

    NSMutableString *text = [NSMutableString string];
    for (NSString *key in self.order) {
        NSString *value = self.values[key];
        if (value == nil) {
            continue;
        }
        [text appendFormat:@"%@:%@\n", key, value];
    }

    NSString *tmpPath = [path stringByAppendingString:@".a2tmp"];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:tmpPath error:NULL];

    NSError *writeError = nil;
    if (![text writeToFile:tmpPath atomically:YES encoding:NSUTF8StringEncoding error:&writeError]) {
        [fm removeItemAtPath:tmpPath error:NULL];
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorIO, @"写入 options.txt 失败");
        }
        return NO;
    }

    BOOL ok = NO;
    NSError *opError = nil;
    if ([fm fileExistsAtPath:path]) {
        ok = [fm replaceItemAtURL:[NSURL fileURLWithPath:path]
                    withItemAtURL:[NSURL fileURLWithPath:tmpPath]
                   backupItemName:nil
                          options:0
                 resultingItemURL:NULL
                            error:&opError];
    } else {
        ok = [fm moveItemAtPath:tmpPath toPath:path error:&opError];
    }

    // 兜底：某些文件系统上 replace 会失败，改为「删目标 + 移动」仍可保证不留半截文件。
    if (!ok) {
        [fm removeItemAtPath:path error:NULL];
        ok = [fm moveItemAtPath:tmpPath toPath:path error:&opError];
    }
    if (!ok) {
        [fm removeItemAtPath:tmpPath error:NULL];
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorIO, @"替换 options.txt 失败");
        }
        return NO;
    }
    return YES;
}

@end
