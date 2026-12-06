//
//  A2ResourceKind.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2ResourceKind.h"

NSString *A2ResourceKindDisplayName(A2ResourceKind kind) {
    switch (kind) {
        case A2ResourceKindMod:          return @"模组";
        case A2ResourceKindResourcePack: return @"资源包";
        case A2ResourceKindShaderPack:   return @"光影";
        case A2ResourceKindWorld:        return @"存档";
        case A2ResourceKindScreenshot:   return @"截图";
        case A2ResourceKindCount:        return @"";
    }
    return @"";
}

NSString *A2ResourceKindDirectoryName(A2ResourceKind kind) {
    switch (kind) {
        case A2ResourceKindMod:          return @"mods";
        case A2ResourceKindResourcePack: return @"resourcepacks";
        case A2ResourceKindShaderPack:   return @"shaderpacks";
        case A2ResourceKindWorld:        return @"saves";
        case A2ResourceKindScreenshot:   return @"screenshots";
        case A2ResourceKindCount:        return @"";
    }
    return @"";
}
