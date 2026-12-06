//
//  A2ResourceStore.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2ResourceStore.h"

@interface A2ResourceStore ()
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, id<A2ResourceProvider>> *providers;
@end

@implementation A2ResourceStore

- (instancetype)init {
    // 与头文件 NS_UNAVAILABLE 对应：必须走 initWithProviders:。
    return nil;
}

- (instancetype)initWithProviders:(NSArray<id<A2ResourceProvider>> *)providers {
    self = [super init];
    if (self) {
        _providers = [NSMutableDictionary dictionaryWithCapacity:providers.count];
        for (id<A2ResourceProvider> provider in providers) {
            if (provider == nil) {
                continue;
            }
            _providers[@(provider.kind)] = provider;
        }
    }
    return self;
}

- (BOOL)hasProviderForKind:(A2ResourceKind)kind {
    return self.providers[@(kind)] != nil;
}

- (nullable id<A2ResourceProvider>)providerForKind:(A2ResourceKind)kind {
    return self.providers[@(kind)];
}

- (A2ResourceCapabilities)capabilitiesForKind:(A2ResourceKind)kind {
    id<A2ResourceProvider> provider = self.providers[@(kind)];
    return provider ? provider.capabilities : A2ResourceCapabilityNone;
}

- (nullable NSArray<A2ResourceItem *> *)itemsForKind:(A2ResourceKind)kind error:(NSError **)error {
    id<A2ResourceProvider> provider = self.providers[@(kind)];
    if (provider == nil) {
        return @[];
    }
    return [provider loadItems:error];
}

- (NSArray<NSNumber *> *)availableKinds {
    return [self.providers.allKeys sortedArrayUsingSelector:@selector(compare:)];
}

@end
