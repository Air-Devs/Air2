//
//  A2ShaderPackOptionsWriter.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2ShaderPackOptionsWriter.h"
#import "A2ZipReader.h"
#import "A2ZipWriter.h"
#import <errno.h>
#import <math.h>
#import <stdarg.h>
#import <stdio.h>
#import <string.h>

static const unsigned long long kMaxZipBytes = 128ull * 1024 * 1024;
static const unsigned long long kMaxTotalBytes = 256ull * 1024 * 1024;
static const unsigned long long kMaxEntryBytes = 64ull * 1024 * 1024;
static const NSUInteger kMaxEntryCount = 6000;

@interface A2ShaderEdit : NSObject
@property (nonatomic, strong) A2ShaderOption *option;
@property (nonatomic, strong) A2ShaderOptionLocation *location;
@end

@implementation A2ShaderEdit
@end

static NSError *A2SPWriteError(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    return [NSError errorWithDomain:A2ShaderPackOptionsErrorDomain
                               code:A2ShaderPackOptionsErrorWriteFailed
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"写光影包副本失败"}];
}

static BOOL A2LineStartsWithComment(NSString *line, NSUInteger *slashPosition) {
    NSUInteger i = 0;
    while (i < line.length) {
        unichar c = [line characterAtIndex:i];
        if (c == ' ' || c == '\t') { i++; continue; }
        if (c == '/' && i + 1 < line.length && [line characterAtIndex:i + 1] == '/') {
            if (slashPosition) *slashPosition = i;
            return YES;
        }
        return NO;
    }
    return NO;
}

static NSString *A2UncommentLine(NSString *line) {
    NSUInteger slash = 0;
    if (!A2LineStartsWithComment(line, &slash)) return line;
    NSMutableString *out = [line mutableCopy];
    [out deleteCharactersInRange:NSMakeRange(slash, 2)];
    return out;
}

static NSString *A2CommentLine(NSString *line) {
    NSUInteger slash = 0;
    if (A2LineStartsWithComment(line, &slash)) return line;
    NSUInteger i = 0;
    while (i < line.length && ([line characterAtIndex:i] == ' ' || [line characterAtIndex:i] == '\t')) i++;
    NSMutableString *out = [line mutableCopy];
    [out insertString:@"//" atIndex:i];
    return out;
}

static NSRange A2RangeAfterString(NSString *line, NSString *needle, NSUInteger from) {
    if (from >= line.length) return NSMakeRange(NSNotFound, 0);
    NSRange search = NSMakeRange(from, line.length - from);
    NSRange r = [line rangeOfString:needle options:0 range:search];
    return r;
}

static NSString *A2ReplaceRange(NSString *line, NSRange range, NSString *replacement) {
    if (range.location == NSNotFound || NSMaxRange(range) > line.length) return line;
    return [line stringByReplacingCharactersInRange:range withString:replacement];
}

/// `#define NAME ...` 中 NAME 之后的值范围（不含前导空白）。
static NSRange A2DefineValueRange(NSString *line, NSString *name) {
    NSRange define = [line rangeOfString:@"#define"];
    if (define.location == NSNotFound) return NSMakeRange(NSNotFound, 0);
    NSRange nameRange = A2RangeAfterString(line, name, NSMaxRange(define));
    if (nameRange.location == NSNotFound) return NSMakeRange(NSNotFound, 0);
    NSUInteger pos = NSMaxRange(nameRange);
    while (pos < line.length) {
        unichar c = [line characterAtIndex:pos];
        if (c == ' ' || c == '\t') pos++;
        else break;
    }
    if (pos >= line.length) return NSMakeRange(NSNotFound, 0);
    if ([line characterAtIndex:pos] == '/') return NSMakeRange(NSNotFound, 0);
    NSUInteger end = pos;
    while (end < line.length) {
        unichar c = [line characterAtIndex:end];
        if (c == ' ' || c == '\t' || c == '/') break;
        end++;
    }
    return NSMakeRange(pos, end - pos);
}

/// `const TYPE NAME = ...;` 中赋值表达式范围（不含两侧空白）。
static BOOL A2LineIsConstDeclaration(NSString *line, NSString *name) {
    NSString *escaped = [NSRegularExpression escapedPatternForString:name];
    NSString *pattern = [NSString stringWithFormat:
        @"^\\s*(?://\\s*)?const\\s+(?:int|float|bool)\\s+%@\\s*=", escaped];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pattern
                                                                        options:0 error:NULL];
    return [re firstMatchInString:line options:0 range:NSMakeRange(0, line.length)] != nil;
}

static NSRange A2ConstValueRange(NSString *line, NSString *name) {
    NSRange nameRange = [line rangeOfString:name];
    if (nameRange.location == NSNotFound) return NSMakeRange(NSNotFound, 0);
    NSRange eq = A2RangeAfterString(line, @"=", NSMaxRange(nameRange));
    if (eq.location == NSNotFound) return NSMakeRange(NSNotFound, 0);
    NSRange semi = A2RangeAfterString(line, @";", NSMaxRange(eq));
    if (semi.location == NSNotFound) return NSMakeRange(NSNotFound, 0);
    NSUInteger start = NSMaxRange(eq);
    NSUInteger end = semi.location;
    while (start < end && ([line characterAtIndex:start] == ' ' || [line characterAtIndex:start] == '\t')) start++;
    while (end > start && ([line characterAtIndex:end - 1] == ' ' || [line characterAtIndex:end - 1] == '\t')) end--;
    return NSMakeRange(start, end - start);
}

static NSString *A2EditedLine(A2ShaderOption *option, NSString *line, BOOL *applied) {
    if (applied) *applied = NO;
    NSString *value = option.value ?: @"";
    BOOL lineIsConst = A2LineIsConstDeclaration(line, option.name);

    if (option.kind == A2ShaderOptionKindBoolean) {
        BOOL on = option.booleanValue;
        if (lineIsConst) {
            NSString *work = A2UncommentLine(line);
            NSRange range = A2ConstValueRange(work, option.name);
            if (range.location == NSNotFound) return line;
            if (applied) *applied = YES;
            return A2ReplaceRange(work, range, on ? @"true" : @"false");
        }
        if (option.booleanHasExplicitValue || option.isConstDeclaration) {
            NSString *work = A2UncommentLine(line);
            NSRange range = A2DefineValueRange(work, option.name);
            if (range.location != NSNotFound) {
                if (applied) *applied = YES;
                return A2ReplaceRange(work, range, on ? @"true" : @"false");
            }
            // 同名声明在不同文件里可能一份带值、一份只有 `#define NAME`。
            // 这种不一致时退回到注释/取消注释，效果仍是布尔开关。
        }
        if (applied) *applied = YES;
        return on ? A2UncommentLine(line) : A2CommentLine(line);
    }

    // 数值 / 枚举：先确保声明没有被注释；再替换值。声明形式按**这一行**判断，
    // 不能只看主声明的 flags（SEUS 同名声明可能一份 const、一份 #define）。
    NSString *work = A2UncommentLine(line);
    NSRange range = lineIsConst
        ? A2ConstValueRange(work, option.name)
        : A2DefineValueRange(work, option.name);
    if (range.location == NSNotFound) {
        if (!lineIsConst) {
            // `#define NAME` 原本没有值，现在要写入一个值：插到名字后面。
            NSRange define = [work rangeOfString:@"#define"];
            NSRange nameRange = define.location == NSNotFound
                ? NSMakeRange(NSNotFound, 0)
                : A2RangeAfterString(work, option.name, NSMaxRange(define));
            if (nameRange.location == NSNotFound) return line;
            NSMutableString *inserted = [work mutableCopy];
            [inserted insertString:[@" " stringByAppendingString:value]
                           atIndex:NSMaxRange(nameRange)];
            if (applied) *applied = YES;
            return inserted;
        }
        return line;
    }
    if (applied) *applied = YES;
    return A2ReplaceRange(work, range, value);
}

static BOOL A2LineLooksLikeOption(NSString *line, NSString *name) {
    NSString *escaped = [NSRegularExpression escapedPatternForString:name];
    NSString *pattern = [NSString stringWithFormat:
        @"^\\s*(?://\\s*)?(#define\\s+%@\\b|const\\s+(?:int|float|bool)\\s+%@\\s*=)",
        escaped, escaped];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pattern
                                                                        options:0 error:NULL];
    return [re firstMatchInString:line options:0 range:NSMakeRange(0, line.length)] != nil;
}

static NSString *A2RewriteText(NSString *text, NSArray<A2ShaderEdit *> *edits,
                               NSUInteger *editedCount) {
    NSString *normalized = [text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    BOOL crlf = ![normalized isEqualToString:text];
    normalized = [normalized stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    NSMutableArray<NSString *> *lines = [[normalized componentsSeparatedByString:@"\n"] mutableCopy];

    NSUInteger edited = 0;
    for (A2ShaderEdit *edit in edits) {
        A2ShaderOption *option = edit.option;
        NSUInteger target = NSNotFound;
        if (edit.location.sourceLine < lines.count &&
            A2LineLooksLikeOption(lines[edit.location.sourceLine], option.name)) {
            target = edit.location.sourceLine;
        } else {
            for (NSUInteger i = 0; i < lines.count; i++) {
                if (A2LineLooksLikeOption(lines[i], option.name)) { target = i; break; }
            }
        }
        if (target == NSNotFound) continue;
        BOOL applied = NO;
        lines[target] = A2EditedLine(option, lines[target], &applied);
        if (applied) edited++;
    }

    if (editedCount) *editedCount = edited;
    NSString *joined = [lines componentsJoinedByString:crlf ? @"\r\n" : @"\n"];
    return joined;
}

@implementation A2ShaderPackOptionsWriter

+ (NSString *)defaultOutputPathForPackPath:(NSString *)packPath {
    NSString *dir = packPath.stringByDeletingLastPathComponent;
    NSString *base = packPath.lastPathComponent.stringByDeletingPathExtension;
    if ([base.lowercaseString hasSuffix:@"-a2opts"]) {
        base = [base substringToIndex:base.length - @"-a2opts".length];
    }
    if (base.length == 0) base = @"shaderpack";

    // ★输出绝不能是原包★。如果用户选中的就是 `*-a2opts.zip`，把后缀剥掉后
    // 候选名会等于原路径；这时自动改用 `-a2opts-2.zip`，再逐次加尾号。
    NSString *candidate = [dir stringByAppendingPathComponent:
                           [base stringByAppendingString:@"-a2opts.zip"]];
    NSInteger suffix = 2;
    while ([candidate.stringByStandardizingPath isEqualToString:packPath.stringByStandardizingPath]) {
        NSString *name = [NSString stringWithFormat:@"%@-a2opts-%ld.zip", base, (long)suffix++];
        candidate = [dir stringByAppendingPathComponent:name];
    }
    return candidate;
}

+ (BOOL)writeDocument:(A2ShaderPackOptionsDocument *)document
               toPath:(NSString *)outputPath
                error:(NSError **)error {
    if (![document isKindOfClass:A2ShaderPackOptionsDocument.class] ||
        document.packPath.length == 0 || outputPath.length == 0) {
        if (error) *error = A2SPWriteError(@"缺少光影包路径或输出路径");
        return NO;
    }

    // 原包与输出是同一个文件时没有任何“失败可回退”的余地：一次错误的原地
    // 截断就会毁掉用户的光影包。直接拒绝，不做任何文件操作。
    NSString *packStandard = document.packPath.stringByStandardizingPath;
    NSString *outputStandard = outputPath.stringByStandardizingPath;
    if ([packStandard isEqualToString:outputStandard] ||
        [packStandard.stringByResolvingSymlinksInPath isEqualToString:
         outputStandard.stringByResolvingSymlinksInPath]) {
        if (error) *error = A2SPWriteError(@"输出路径不能与原光影包相同（原包必须保留）");
        return NO;
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *attrs = [fm attributesOfItemAtPath:document.packPath error:NULL];
    unsigned long long fileSize = [attrs[NSFileSize] unsignedLongLongValue];
    if (fileSize > kMaxZipBytes) {
        if (error) *error = A2SPWriteError(@"光影包超过 %llu MB，暂不重打包（原包未改动）",
                                           kMaxZipBytes / 1024 / 1024);
        return NO;
    }

    A2ZipReader *zip = [[A2ZipReader alloc] initWithPath:document.packPath];
    if (!zip) {
        if (error) *error = A2SPWriteError(@"原光影包已不可读（可能被移动）");
        return NO;
    }
    if (zip.entryInfos.count > kMaxEntryCount) {
        if (error) *error = A2SPWriteError(@"zip 条目过多（%lu），暂不重打包",
                                           (unsigned long)zip.entryInfos.count);
        return NO;
    }
    unsigned long long total = 0;
    for (A2ZipEntryInfo *info in zip.entryInfos) {
        if (info.isDirectory || info.isSymbolicLink) continue;
        if (info.uncompressedSize > kMaxEntryBytes) {
            if (error) *error = A2SPWriteError(@"包内单文件过大：%@", info.name);
            return NO;
        }
        total += info.uncompressedSize;
        if (total > kMaxTotalBytes) {
            if (error) *error = A2SPWriteError(@"解压后总大小超过 %llu MB，暂不重打包",
                                               kMaxTotalBytes / 1024 / 1024);
            return NO;
        }
    }

    NSMutableDictionary<NSString *, NSMutableArray<A2ShaderEdit *> *> *edits = [NSMutableDictionary dictionary];
    for (A2ShaderOption *option in [document modifiedOptions]) {
        NSArray<A2ShaderOptionLocation *> *locations = option.locations;
        if (locations.count == 0 && option.sourceEntry.length > 0) {
            A2ShaderOptionLocation *fallback = [[A2ShaderOptionLocation alloc] init];
            fallback.sourceEntry = option.sourceEntry;
            fallback.sourceLine = option.sourceLine;
            locations = @[fallback];
        }
        for (A2ShaderOptionLocation *location in locations) {
            if (location.sourceEntry.length == 0) continue;
            NSMutableArray<A2ShaderEdit *> *list = edits[location.sourceEntry];
            if (!list) {
                list = [NSMutableArray array];
                edits[location.sourceEntry] = list;
            }
            A2ShaderEdit *edit = [[A2ShaderEdit alloc] init];
            edit.option = option;
            edit.location = location;
            [list addObject:edit];
        }
    }

    NSString *outputDir = outputPath.stringByDeletingLastPathComponent;
    if (outputDir.length > 0) {
        [fm createDirectoryAtPath:outputDir withIntermediateDirectories:YES attributes:nil error:NULL];
    }
    NSString *tempPath = [outputDir stringByAppendingPathComponent:
        [NSString stringWithFormat:@".a2opts-%@.zip", NSUUID.UUID.UUIDString]];
    [fm removeItemAtPath:tempPath error:NULL];

    BOOL ok = NO;
    NSString *failure = nil;
    if (edits.count == 0) {
        // 没有改动：复制原包即可（仍然产出副本，调用方可以把路径切过去）。
        NSError *copyError = nil;
        if ([fm copyItemAtPath:document.packPath toPath:tempPath error:&copyError]) ok = YES;
        else failure = copyError.localizedDescription ?: @"复制原包失败";
    } else {
        A2ZipWriter *writer = [[A2ZipWriter alloc] initWithPath:tempPath];
        if (!writer) {
            failure = @"创建临时 zip 失败";
        } else {
            BOOL writeOK = YES;
            for (NSString *entry in zip.entryNames) {
                if ([entry hasPrefix:@"__MACOSX/"] || [entry hasSuffix:@"/"]) continue;
                NSData *data = [zip dataForEntry:entry maxBytes:kMaxEntryBytes];
                if (!data) {
                    failure = [NSString stringWithFormat:@"读取条目失败：%@", entry];
                    writeOK = NO;
                    break;
                }
                if (data.length > kMaxEntryBytes) {
                    failure = [NSString stringWithFormat:@"条目过大：%@", entry];
                    writeOK = NO;
                    break;
                }
                NSArray<A2ShaderEdit *> *entryEdits = edits[entry];
                if (entryEdits.count > 0) {
                    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                    if (!text) text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
                    if (!text) {
                        failure = [NSString stringWithFormat:@"无法按文本改写：%@", entry];
                        writeOK = NO;
                        break;
                    }
                    NSUInteger editedCount = 0;
                    NSString *rewritten = A2RewriteText(text, entryEdits, &editedCount);
                    if (editedCount != entryEdits.count) {
                        failure = [NSString stringWithFormat:
                                   @"条目 %@ 有 %lu 项找不到声明行，未写入（原包未改动）",
                                   entry, (unsigned long)(entryEdits.count - editedCount)];
                        writeOK = NO;
                        break;
                    }
                    data = [rewritten dataUsingEncoding:NSUTF8StringEncoding];
                    if (!data) {
                        failure = [NSString stringWithFormat:@"编码改写结果失败：%@", entry];
                        writeOK = NO;
                        break;
                    }
                }
                if (![writer addData:data entryName:entry]) {
                    failure = [NSString stringWithFormat:@"写入条目失败：%@", entry];
                    writeOK = NO;
                    break;
                }
            }
            if (writeOK && ![writer finish]) {
                failure = @"收尾 zip 中央目录失败";
                writeOK = NO;
            }
            ok = writeOK;
        }
    }

    if (!ok) {
        [fm removeItemAtPath:tempPath error:NULL];
        if (error) *error = A2SPWriteError(@"%@", failure ?: @"写光影包副本失败");
        return NO;
    }

    // POSIX rename 在同一个目录/文件系统内是原子替换：成功 = 旧文件已被新文件
    // 原子顶替；失败 = 旧文件原封不动。绝不再先 removeItemAtPath 旧副本。
    int renameResult = rename(tempPath.fileSystemRepresentation, outputPath.fileSystemRepresentation);
    if (renameResult != 0) {
        int savedErrno = errno;
        [fm removeItemAtPath:tempPath error:NULL];
        if (error) {
            *error = A2SPWriteError(@"替换输出失败（旧副本保留）：%s",
                                    strerror(savedErrno));
        }
        return NO;
    }
    return YES;
}

@end
