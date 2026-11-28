//
//  A2PluginPageBinding.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2PluginPageBinding.h"

static BOOL A2PageBindingIsASCIIName(NSString *text, NSUInteger maxLength) {
    if (![text isKindOfClass:NSString.class] || text.length == 0 || text.length > maxLength) return NO;
    for (NSUInteger index = 0; index < text.length; index++) {
        unichar c = [text characterAtIndex:index];
        BOOL alpha = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
        BOOL digit = (c >= '0' && c <= '9');
        if (alpha || digit || c == '.' || c == '_' || c == '-') continue;
        return NO;
    }
    return YES;
}

static BOOL A2PageBindingIsDottedPath(NSString *text) {
    if (![text isKindOfClass:NSString.class] || text.length == 0 || text.length > 128) return NO;
    for (NSString *segment in [text componentsSeparatedByString:@"."]) {
        if (!A2PageBindingIsASCIIName(segment, 64)) return NO;
    }
    return YES;
}

@implementation A2PluginPageBinding

+ (BOOL)isValidBinding:(NSString *)binding {
    if (![binding isKindOfClass:NSString.class] || binding.length == 0) return NO;
    if ([binding isEqualToString:@"air2.plugin.version"] ||
        [binding isEqualToString:@"air2.currentVersion.name"]) {
        return YES;
    }
    if ([self settingsKeyForBinding:binding] != nil) return YES;
    if ([binding hasPrefix:@"state."] || [binding hasPrefix:@"item."]) {
        return A2PageBindingIsDottedPath(binding);
    }
    return NO;
}

+ (NSString *)settingsKeyForBinding:(NSString *)binding {
    NSString *prefix = @"air2.settings.get(";
    if (![binding isKindOfClass:NSString.class] || ![binding hasPrefix:prefix] ||
        ![binding hasSuffix:@")"]) {
        return nil;
    }
    NSString *key = [binding substringWithRange:NSMakeRange(prefix.length,
                                                            binding.length - prefix.length - 1)];
    if (!A2PageBindingIsASCIIName(key, 64)) return nil;
    return key;
}

+ (id)resolveBinding:(NSString *)binding
            pluginId:(NSString *)pluginId
       pluginVersion:(NSString *)pluginVersion
settingsValueProvider:(A2PluginPageSettingsValueProvider)provider
   currentVersionName:(NSString *)currentVersionName {
    NSString *settingsKey = [self settingsKeyForBinding:binding];
    if (settingsKey.length > 0) {
        return provider != nil ? provider(pluginId ?: @"", settingsKey) : nil;
    }
    if ([binding isEqualToString:@"air2.plugin.version"]) return pluginVersion;
    if ([binding isEqualToString:@"air2.currentVersion.name"]) return currentVersionName;
    return nil;   // state.* / item.*：静态页没有运行时 state，按文档显示空值。
}

+ (NSString *)displayStringForValue:(id)value {
    if (value == nil || value == NSNull.null) return @"";
    if ([value isKindOfClass:NSNumber.class]) {
        NSNumber *number = (NSNumber *)value;
        if ([number isEqual:@YES]) return @"开";
        if ([number isEqual:@NO]) return @"关";
    }
    return [value description] ?: @"";
}

@end
