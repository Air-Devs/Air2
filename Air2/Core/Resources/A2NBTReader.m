//
//  A2NBTReader.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2NBTReader.h"
#import "A2ResourceError.h"
#import <zlib.h>

/// NBT 标签类型（协议规定，数值不可改）。
typedef NS_ENUM(uint8_t, A2NBTTag) {
    A2NBTTagEnd = 0,
    A2NBTTagByte = 1,
    A2NBTTagShort = 2,
    A2NBTTagInt = 3,
    A2NBTTagLong = 4,
    A2NBTTagFloat = 5,
    A2NBTTagDouble = 6,
    A2NBTTagByteArray = 7,
    A2NBTTagString = 8,
    A2NBTTagList = 9,
    A2NBTTagCompound = 10,
    A2NBTTagIntArray = 11,
    A2NBTTagLongArray = 12,
};

/// 递归深度上限：正常 level.dat 只有 3~4 层，超过这个数的文件一定是坏的或恶意构造的。
static const NSUInteger A2NBTMaxDepth = 64;
/// 解压后的上限（64 MB）：防止 zip 炸弹把内存吃光。
static const NSUInteger A2NBTMaxInflatedBytes = 64u * 1024u * 1024u;

typedef struct {
    const uint8_t *bytes;
    NSUInteger length;
    NSUInteger offset;
    BOOL failed;
} A2NBTCursor;

static BOOL A2NBTCanRead(A2NBTCursor *cursor, NSUInteger count) {
    if (cursor->failed) {
        return NO;
    }
    if (cursor->offset + count > cursor->length) {
        cursor->failed = YES;
        return NO;
    }
    return YES;
}

static uint64_t A2NBTReadBigEndian(A2NBTCursor *cursor, NSUInteger byteCount) {
    if (!A2NBTCanRead(cursor, byteCount)) {
        return 0;
    }
    uint64_t value = 0;
    for (NSUInteger i = 0; i < byteCount; i++) {
        value = (value << 8) | cursor->bytes[cursor->offset + i];
    }
    cursor->offset += byteCount;
    return value;
}

static NSString * _Nullable A2NBTReadString(A2NBTCursor *cursor) {
    uint64_t length = A2NBTReadBigEndian(cursor, 2);
    if (cursor->failed || !A2NBTCanRead(cursor, (NSUInteger)length)) {
        return nil;
    }
    NSString *string = [[NSString alloc] initWithBytes:cursor->bytes + cursor->offset
                                                length:(NSUInteger)length
                                              encoding:NSUTF8StringEncoding];
    cursor->offset += (NSUInteger)length;
    if (string == nil) {
        // 非 UTF-8 的键/值（改过名字的老存档）不该让整个文件解析失败：
        // 用「替换非法字节」的方式保住其余字段。
        string = [[NSString alloc] initWithBytes:cursor->bytes + cursor->offset - (NSUInteger)length
                                          length:(NSUInteger)length
                                        encoding:NSISOLatin1StringEncoding];
    }
    return string;
}

static id _Nullable A2NBTReadPayload(A2NBTCursor *cursor, A2NBTTag tag, NSUInteger depth);

static NSArray * _Nullable A2NBTReadList(A2NBTCursor *cursor, NSUInteger depth) {
    uint8_t elementType = (uint8_t)A2NBTReadBigEndian(cursor, 1);
    int64_t count = (int64_t)A2NBTReadBigEndian(cursor, 4);
    if (cursor->failed || count < 0) {
        return nil;
    }
    // 每个元素至少 1 字节：用剩余长度先挡掉「声称一亿个元素」的畸形文件。
    if ((uint64_t)count > (cursor->length - cursor->offset) + 1) {
        return nil;
    }

    NSMutableArray *items = [NSMutableArray arrayWithCapacity:(NSUInteger)MIN(count, 1024)];
    for (int64_t i = 0; i < count; i++) {
        id element = A2NBTReadPayload(cursor, (A2NBTTag)elementType, depth + 1);
        if (element == nil) {
            // TAG_End 元素的空列表会走到这里：按空数组处理。
            if (elementType == A2NBTTagEnd) {
                break;
            }
            return nil;
        }
        [items addObject:element];
    }
    return items;
}

static NSDictionary * _Nullable A2NBTReadCompound(A2NBTCursor *cursor, NSUInteger depth) {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    while (YES) {
        uint8_t tag = (uint8_t)A2NBTReadBigEndian(cursor, 1);
        if (cursor->failed) {
            return nil;
        }
        if (tag == A2NBTTagEnd) {
            return dict;
        }
        NSString *name = A2NBTReadString(cursor);
        if (name == nil) {
            return nil;
        }
        id value = A2NBTReadPayload(cursor, (A2NBTTag)tag, depth + 1);
        if (value == nil) {
            return nil;
        }
        dict[name] = value;
    }
}

static id _Nullable A2NBTReadPayload(A2NBTCursor *cursor, A2NBTTag tag, NSUInteger depth) {
    if (cursor->failed || depth > A2NBTMaxDepth) {
        return nil;
    }

    switch (tag) {
        case A2NBTTagByte:
            return @((int8_t)A2NBTReadBigEndian(cursor, 1));
        case A2NBTTagShort:
            return @((int16_t)A2NBTReadBigEndian(cursor, 2));
        case A2NBTTagInt:
            return @((int32_t)A2NBTReadBigEndian(cursor, 4));
        case A2NBTTagLong:
            return @((int64_t)A2NBTReadBigEndian(cursor, 8));
        case A2NBTTagFloat: {
            uint32_t raw = (uint32_t)A2NBTReadBigEndian(cursor, 4);
            float value;
            memcpy(&value, &raw, sizeof(value));
            return @(value);
        }
        case A2NBTTagDouble: {
            uint64_t raw = A2NBTReadBigEndian(cursor, 8);
            double value;
            memcpy(&value, &raw, sizeof(value));
            return @(value);
        }
        case A2NBTTagByteArray: {
            int64_t count = (int64_t)A2NBTReadBigEndian(cursor, 4);
            if (cursor->failed || count < 0 || !A2NBTCanRead(cursor, (NSUInteger)count)) {
                return nil;
            }
            NSData *data = [NSData dataWithBytes:cursor->bytes + cursor->offset length:(NSUInteger)count];
            cursor->offset += (NSUInteger)count;
            return data;
        }
        case A2NBTTagString:
            return A2NBTReadString(cursor);
        case A2NBTTagList:
            return A2NBTReadList(cursor, depth);
        case A2NBTTagCompound:
            return A2NBTReadCompound(cursor, depth);
        case A2NBTTagIntArray: {
            int64_t count = (int64_t)A2NBTReadBigEndian(cursor, 4);
            if (cursor->failed || count < 0 || !A2NBTCanRead(cursor, (NSUInteger)count * 4)) {
                return nil;
            }
            NSMutableArray *values = [NSMutableArray arrayWithCapacity:(NSUInteger)MIN(count, 1024)];
            for (int64_t i = 0; i < count; i++) {
                [values addObject:@((int32_t)A2NBTReadBigEndian(cursor, 4))];
            }
            return values;
        }
        case A2NBTTagLongArray: {
            int64_t count = (int64_t)A2NBTReadBigEndian(cursor, 4);
            if (cursor->failed || count < 0 || !A2NBTCanRead(cursor, (NSUInteger)count * 8)) {
                return nil;
            }
            NSMutableArray *values = [NSMutableArray arrayWithCapacity:(NSUInteger)MIN(count, 1024)];
            for (int64_t i = 0; i < count; i++) {
                [values addObject:@((int64_t)A2NBTReadBigEndian(cursor, 8))];
            }
            return values;
        }
        case A2NBTTagEnd:
        default:
            return nil;
    }
}

@implementation A2NBTReader

#pragma mark - 解压

/// 解压 gzip / zlib；不是压缩流返回 nil（调用方按裸 NBT 再试一次）。
+ (nullable NSData *)inflateData:(NSData *)data {
    if (data.length < 2) {
        return nil;
    }
    const uint8_t *head = data.bytes;
    BOOL looksGzip = (head[0] == 0x1f && head[1] == 0x8b);
    BOOL looksZlib = ((head[0] & 0x0f) == 0x08);       // CM = deflate
    if (!looksGzip && !looksZlib) {
        return nil;
    }

    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    if (inflateInit2(&stream, 15 + 32) != Z_OK) {      // 15+32 = 自动识别 gzip / zlib 头
        return nil;
    }

    stream.next_in = (Bytef *)data.bytes;
    stream.avail_in = (uInt)data.length;

    NSMutableData *out = [NSMutableData dataWithLength:256 * 1024];
    int status = Z_OK;
    while (status == Z_OK) {
        if (out.length - (NSUInteger)stream.total_out < 64 * 1024) {
            if (out.length >= A2NBTMaxInflatedBytes) {
                inflateEnd(&stream);
                return nil;
            }
            [out increaseLengthBy:256 * 1024];
        }
        stream.next_out = (Bytef *)out.mutableBytes + stream.total_out;
        stream.avail_out = (uInt)(out.length - (NSUInteger)stream.total_out);
        status = inflate(&stream, Z_NO_FLUSH);
    }

    NSUInteger produced = (NSUInteger)stream.total_out;
    inflateEnd(&stream);

    if (status != Z_STREAM_END) {
        return nil;
    }
    out.length = produced;
    return out;
}

#pragma mark - 解析

+ (nullable NSDictionary<NSString *, id> *)compoundFromData:(NSData *)data error:(NSError **)error {
    if (data.length == 0) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorInvalidContent, @"文件为空");
        }
        return nil;
    }

    NSData *payload = [self inflateData:data] ?: data;
    A2NBTCursor cursor = { .bytes = payload.bytes, .length = payload.length, .offset = 0, .failed = NO };

    uint8_t tag = (uint8_t)A2NBTReadBigEndian(&cursor, 1);
    if (cursor.failed || tag != A2NBTTagCompound) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorInvalidContent, @"不是 NBT 复合标签");
        }
        return nil;
    }
    (void)A2NBTReadString(&cursor);                   // 根标签名（MC 里是空串）
    NSDictionary *root = A2NBTReadCompound(&cursor, 0);
    if (root == nil) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorInvalidContent, @"NBT 结构损坏");
        }
        return nil;
    }
    return root;
}

+ (nullable NSDictionary<NSString *, id> *)compoundAtPath:(NSString *)path error:(NSError **)error {
    NSError *readError = nil;
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&readError];
    if (data == nil) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorIO,
                                         readError.localizedDescription ?: @"读取失败");
        }
        return nil;
    }
    return [self compoundFromData:data error:error];
}

@end
