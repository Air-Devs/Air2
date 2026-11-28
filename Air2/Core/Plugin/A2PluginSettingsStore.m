//
//  A2PluginSettingsStore.m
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

#import "A2PluginSettingsStore.h"

#import "A2PluginManifest.h"
#import "A2PluginRegistry.h"

NSString *const A2PluginSettingsErrorDomain = @"dev.airdevs.air2.plugin.settings";
const NSUInteger A2PluginSettingsMaxKeysPerPlugin = 64;

static const NSUInteger kA2PluginSettingsFileMaxBytes = 64 * 1024;
static const NSInteger kA2PluginSettingsFormatVersion = 1;

static NSError *A2PSSettingsError(A2PluginSettingsError code, NSString *format, ...)
    NS_FORMAT_FUNCTION(2, 3);

static NSError *A2PSSettingsError(A2PluginSettingsError code, NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    return [NSError errorWithDomain:A2PluginSettingsErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"插件设置存储错误"}];
}

static BOOL A2PSSettingsValidKey(NSString *key) {
    if (![key isKindOfClass:NSString.class]) return NO;
    if (key.length == 0 || key.length > 128) return NO;
    unichar first = [key characterAtIndex:0];
    if (first < 'a' || first > 'z') return NO;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
                               @"abcdefghijklmnopqrstuvwxyz0123456789_.-"];
    for (NSUInteger i = 0; i < key.length; i++) {
        if (![allowed characterIsMember:[key characterAtIndex:i]]) return NO;
    }
    return YES;
}

@interface A2PluginSettingsStore ()
@property (nonatomic, copy, readwrite) NSString *settingsPath;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSNumber *> *> *values;
@property (nonatomic, assign) BOOL loaded;
@end

@implementation A2PluginSettingsStore

/// 头文件标了 NS_UNAVAILABLE；实现保留只为满足声明/实现一致性检查。
- (instancetype)init {
    return [self initWithPluginsDirectory:nil];
}

- (instancetype)initWithPluginsDirectory:(nullable NSString *)pluginsDirectory {
    self = [super init];
    if (self) {
        NSString *directory = pluginsDirectory;
        if (directory.length == 0) directory = A2PluginRegistry.defaultPluginsDirectory;
        if (directory.length == 0) {
            directory = [NSTemporaryDirectory() stringByAppendingPathComponent:@"Air2Plugins"];
        }
        _settingsPath = [[directory copy] stringByAppendingPathComponent:@"plugin-settings.json"];
        _values = [NSMutableDictionary dictionary];
        _loaded = NO;
    }
    return self;
}

- (BOOL)loadWithError:(NSError **)error {
    @synchronized(self) {
        if (self.loaded) return YES;

        NSFileManager *fileManager = NSFileManager.defaultManager;
        BOOL isDirectory = NO;
        if (![fileManager fileExistsAtPath:self.settingsPath isDirectory:&isDirectory] || isDirectory) {
            self.loaded = YES;
            self.values = [NSMutableDictionary dictionary];
            return YES;
        }
        NSData *data = [NSData dataWithContentsOfFile:self.settingsPath options:0 error:NULL];
        if (data.length == 0 || data.length > kA2PluginSettingsFileMaxBytes) {
            if (error) {
                *error = A2PSSettingsError(A2PluginSettingsErrorRead,
                                           @"插件设置文件读不出来或超过 64 KB");
            }
            return NO;
        }
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if (![json isKindOfClass:NSDictionary.class]) {
            if (error) {
                *error = A2PSSettingsError(A2PluginSettingsErrorFormat,
                                           @"插件设置文件不是合法 JSON 对象");
            }
            return NO;
        }
        NSDictionary *root = (NSDictionary *)json;
        NSNumber *formatVersion = root[@"formatVersion"];
        if (![formatVersion isKindOfClass:NSNumber.class] ||
            formatVersion.integerValue != kA2PluginSettingsFormatVersion) {
            if (error) {
                *error = A2PSSettingsError(A2PluginSettingsErrorFormat,
                                           @"插件设置文件 formatVersion 不支持");
            }
            return NO;
        }
        id pluginsValue = root[@"plugins"];
        if (pluginsValue != nil && ![pluginsValue isKindOfClass:NSDictionary.class]) {
            if (error) {
                *error = A2PSSettingsError(A2PluginSettingsErrorFormat,
                                           @"插件设置文件 plugins 必须是对象");
            }
            return NO;
        }

        NSDictionary *plugins = pluginsValue == nil ? @{} : (NSDictionary *)pluginsValue;
        NSMutableDictionary *parsed = [NSMutableDictionary dictionary];
        for (id pluginIdValue in plugins) {
            if (![pluginIdValue isKindOfClass:NSString.class] ||
                !A2PluginIsValidIdentifier((NSString *)pluginIdValue)) {
                if (error) {
                    *error = A2PSSettingsError(A2PluginSettingsErrorFormat,
                                               @"插件设置文件里出现非法 pluginId");
                }
                return NO;
            }
            id valuesValue = plugins[pluginIdValue];
            if (![valuesValue isKindOfClass:NSDictionary.class]) {
                if (error) {
                    *error = A2PSSettingsError(A2PluginSettingsErrorFormat,
                                               @"插件 %@ 的设置值必须是对象", pluginIdValue);
                }
                return NO;
            }
            NSDictionary *rawValues = (NSDictionary *)valuesValue;
            if (rawValues.count > A2PluginSettingsMaxKeysPerPlugin) {
                if (error) {
                    *error = A2PSSettingsError(A2PluginSettingsErrorFormat,
                                               @"插件 %@ 的设置键超过 64 个", pluginIdValue);
                }
                return NO;
            }
            NSMutableDictionary<NSString *, NSNumber *> *safeValues = [NSMutableDictionary dictionary];
            for (id keyValue in rawValues) {
                if (![keyValue isKindOfClass:NSString.class] ||
                    !A2PSSettingsValidKey((NSString *)keyValue)) {
                    if (error) {
                        *error = A2PSSettingsError(A2PluginSettingsErrorFormat,
                                                   @"插件 %@ 的设置键不合法", pluginIdValue);
                    }
                    return NO;
                }
                id value = rawValues[keyValue];
                if (![value isKindOfClass:NSNumber.class] ||
                    CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID()) {
                    if (error) {
                        *error = A2PSSettingsError(A2PluginSettingsErrorFormat,
                                                   @"插件 %@ 的设置值必须是布尔", pluginIdValue);
                    }
                    return NO;
                }
                safeValues[keyValue] = @([value boolValue]);
            }
            parsed[pluginIdValue] = safeValues;
        }

        self.values = parsed;
        self.loaded = YES;
        return YES;
    }
}

- (NSDictionary<NSString *, NSNumber *> *)valuesForPluginId:(NSString *)pluginId {
    @synchronized(self) {
        if (pluginId.length == 0) return @{};
        return [self.values[pluginId] copy] ?: @{};
    }
}

- (BOOL)boolForPluginId:(NSString *)pluginId
                    key:(NSString *)key
           defaultValue:(BOOL)defaultValue {
    id value = [self valueForPluginId:pluginId key:key];
    if (value == nil) return defaultValue;
    return [value boolValue];
}

- (nullable id)valueForPluginId:(NSString *)pluginId key:(NSString *)key {
    @synchronized(self) {
        if (!self.loaded) {
            NSError *loadError = nil;
            if (![self loadWithError:&loadError]) return nil;
        }
        if (!A2PluginIsValidIdentifier(pluginId) || !A2PSSettingsValidKey(key)) return nil;
        NSNumber *value = self.values[pluginId][key];
        return value ?: nil;
    }
}

- (BOOL)applyBoolValue:(BOOL)value
    forPluginId:(NSString *)pluginId
            key:(NSString *)key
          error:(NSError **)error {
    if (!A2PluginIsValidIdentifier(pluginId)) {
        if (error) {
            *error = A2PSSettingsError(A2PluginSettingsErrorInvalidKey, @"pluginId 不合法");
        }
        return NO;
    }
    if (!A2PSSettingsValidKey(key)) {
        if (error) {
            *error = A2PSSettingsError(A2PluginSettingsErrorInvalidKey,
                                       @"设置键必须是 1～128 字符的小写标识符");
        }
        return NO;
    }

    @synchronized(self) {
        if (!self.loaded) {
            NSError *loadError = nil;
            if (![self loadWithError:&loadError]) {
                if (error) *error = loadError;
                return NO;
            }
        }
        NSMutableDictionary<NSString *, NSNumber *> *current = self.values[pluginId];
        if (current == nil) current = [NSMutableDictionary dictionary];
        if (current[key] == nil && current.count >= A2PluginSettingsMaxKeysPerPlugin) {
            if (error) {
                *error = A2PSSettingsError(A2PluginSettingsErrorInvalidKey,
                                           @"单个插件最多保存 64 个设置键");
            }
            return NO;
        }

        NSMutableDictionary *candidateValues = [self.values mutableCopy];
        NSMutableDictionary *candidatePluginValues = [current mutableCopy];
        candidatePluginValues[key] = @(value);
        candidateValues[pluginId] = candidatePluginValues;

        NSError *jsonError = nil;
        NSData *data = [NSJSONSerialization dataWithJSONObject:@{
            @"formatVersion": @(kA2PluginSettingsFormatVersion),
            @"plugins": candidateValues,
        } options:NSJSONWritingSortedKeys error:&jsonError];
        if (data == nil || data.length > kA2PluginSettingsFileMaxBytes) {
            if (error) {
                *error = A2PSSettingsError(A2PluginSettingsErrorFormat,
                                           @"插件设置文件无法序列化或超过 64 KB：%@",
                                           jsonError.localizedDescription ?: @"容量超限");
            }
            return NO;
        }

        NSError *directoryError = nil;
        NSString *directory = self.settingsPath.stringByDeletingLastPathComponent;
        if (![NSFileManager.defaultManager createDirectoryAtPath:directory
                                     withIntermediateDirectories:YES
                                                      attributes:nil
                                                           error:&directoryError]) {
            if (error) {
                *error = A2PSSettingsError(A2PluginSettingsErrorWrite,
                                           @"创建插件设置目录失败：%@",
                                           directoryError.localizedDescription ?: @"未知原因");
            }
            return NO;
        }
        NSError *writeError = nil;
        if (![data writeToFile:self.settingsPath options:NSDataWritingAtomic error:&writeError]) {
            if (error) {
                *error = A2PSSettingsError(A2PluginSettingsErrorWrite,
                                           @"写插件设置失败：%@",
                                           writeError.localizedDescription ?: @"未知原因");
            }
            return NO;
        }
        self.values = candidateValues;
        return YES;
    }
}

- (BOOL)removeValuesForPluginId:(NSString *)pluginId error:(NSError **)error {
    if (!A2PluginIsValidIdentifier(pluginId)) {
        if (error) {
            *error = A2PSSettingsError(A2PluginSettingsErrorInvalidKey, @"pluginId 不合法");
        }
        return NO;
    }
    @synchronized(self) {
        if (!self.loaded) {
            NSError *loadError = nil;
            if (![self loadWithError:&loadError]) {
                if (error) *error = loadError;
                return NO;
            }
        }
        if (self.values[pluginId] == nil) return YES;

        NSMutableDictionary *candidate = [self.values mutableCopy];
        [candidate removeObjectForKey:pluginId];
        NSError *jsonError = nil;
        NSData *data = [NSJSONSerialization dataWithJSONObject:@{
            @"formatVersion": @(kA2PluginSettingsFormatVersion),
            @"plugins": candidate,
        } options:NSJSONWritingSortedKeys error:&jsonError];
        if (data == nil || data.length > kA2PluginSettingsFileMaxBytes) {
            if (error) {
                *error = A2PSSettingsError(A2PluginSettingsErrorFormat,
                                           @"删除插件设置后无法序列化：%@",
                                           jsonError.localizedDescription ?: @"容量超限");
            }
            return NO;
        }
        NSString *directory = self.settingsPath.stringByDeletingLastPathComponent;
        [[NSFileManager defaultManager] createDirectoryAtPath:directory
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:NULL];
        NSError *writeError = nil;
        if (![data writeToFile:self.settingsPath options:NSDataWritingAtomic error:&writeError]) {
            if (error) {
                *error = A2PSSettingsError(A2PluginSettingsErrorWrite,
                                           @"写插件设置失败：%@",
                                           writeError.localizedDescription ?: @"未知原因");
            }
            return NO;
        }
        self.values = candidate;
        return YES;
    }
}

- (BOOL)pruneToPluginIds:(NSSet<NSString *> *)pluginIds error:(NSError **)error {
    @synchronized(self) {
        if (!self.loaded) {
            NSError *loadError = nil;
            if (![self loadWithError:&loadError]) {
                if (error) *error = loadError;
                return NO;
            }
        }
        NSMutableDictionary *candidate = [self.values mutableCopy];
        NSMutableArray<NSString *> *remove = [NSMutableArray array];
        for (NSString *pluginId in candidate) {
            if (![pluginIds containsObject:pluginId]) [remove addObject:pluginId];
        }
        if (remove.count == 0) return YES;
        [candidate removeObjectsForKeys:remove];

        NSData *data = [NSJSONSerialization dataWithJSONObject:@{
            @"formatVersion": @(kA2PluginSettingsFormatVersion),
            @"plugins": candidate,
        } options:NSJSONWritingSortedKeys error:NULL];
        if (data == nil || data.length > kA2PluginSettingsFileMaxBytes) {
            if (error) {
                *error = A2PSSettingsError(A2PluginSettingsErrorFormat,
                                           @"清理后的插件设置文件无法序列化");
            }
            return NO;
        }
        NSError *writeError = nil;
        if (![data writeToFile:self.settingsPath options:NSDataWritingAtomic error:&writeError]) {
            if (error) {
                *error = A2PSSettingsError(A2PluginSettingsErrorWrite,
                                           @"写插件设置失败：%@",
                                           writeError.localizedDescription ?: @"未知原因");
            }
            return NO;
        }
        self.values = candidate;
        return YES;
    }
}

@end
