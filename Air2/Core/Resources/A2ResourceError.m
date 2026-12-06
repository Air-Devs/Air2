//
//  A2ResourceError.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2ResourceError.h"

NSString *const A2ResourceErrorDomain = @"A2ResourceErrorDomain";

NSError *A2ResourceMakeError(A2ResourceErrorCode code, NSString *description) {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    if (description.length > 0) {
        info[NSLocalizedDescriptionKey] = description;
    }
    return [NSError errorWithDomain:A2ResourceErrorDomain code:code userInfo:info];
}

NSString *A2ResourceErrorString(NSError *error) {
    if (error == nil) {
        return @"操作失败";
    }

    NSString *localized = error.userInfo[NSLocalizedDescriptionKey];
    if ([localized isKindOfClass:[NSString class]] && localized.length > 0) {
        return localized;
    }

    switch (error.code) {
        case A2ResourceErrorUnsupported:
            return @"该资源不支持此操作";
        case A2ResourceErrorNotFound:
            return @"资源已不存在，请刷新后重试";
        case A2ResourceErrorReadOnly:
            return @"当前状态不允许修改";
        case A2ResourceErrorInvalidName:
            return @"名称不合法";
        case A2ResourceErrorIO:
            return @"读写失败";
        case A2ResourceErrorInvalidContent:
            return @"文件内容无法解析";
        default:
            return @"操作失败";
    }
}
