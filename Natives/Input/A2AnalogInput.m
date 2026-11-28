//
//  A2AnalogInput.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  无极摇杆共享区实现。布局与 JavaApp/src/a2ios_agent/a2/A2AnalogInput.java
//  必须逐字节一致：magic / version / seq / active / left / forward。
//

#import "A2AnalogInput.h"

#import <Foundation/Foundation.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdarg.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#import "a2_log.h"

/// 共享区约定（小端；Java 侧用 LITTLE_ENDIAN 读）。
static const uint32_t kA2AnalogMagic = 0x41324158u;   // 'A2AX'
static const uint32_t kA2AnalogVersion = 1u;
static const size_t kA2AnalogFileBytes = 4096;

typedef struct {
    uint32_t magic;
    uint32_t version;
    uint32_t seq;
    uint32_t active;
    float left;
    float forward;
    uint32_t reserved;
} A2AnalogHeader;

static A2AnalogHeader *gA2AnalogMap = NULL;
static uint32_t gA2AnalogSeq = 0;
static int gA2AnalogLogged = 0;
static int gA2AnalogFailed = 0;

static NSString *a2_analog_path(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                         NSUserDomainMask, YES).firstObject;
    return docs.length ? [docs stringByAppendingPathComponent:@"a2_analog_input.bin"] : nil;
}

static void a2_analog_log_once(NSString *format, ...) {
    if (gA2AnalogLogged) return;
    gA2AnalogLogged = 1;
    va_list args;
    va_start(args, format);
    NSString *text = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    a2_log_criterion(@"[A2-ANALOG] %@", text ?: @"");
}

static void a2_analog_map(void) {
    if (gA2AnalogMap != NULL || gA2AnalogFailed) return;

    NSString *path = a2_analog_path();
    if (path.length == 0) {
        gA2AnalogFailed = 1;
        a2_analog_log_once(@"Documents 路径拿不到 ⇒ 无极摇杆禁用（8 向兜底）");
        return;
    }

    int fd = open(path.fileSystemRepresentation, O_RDWR | O_CREAT, 0644);
    if (fd < 0) {
        gA2AnalogFailed = 1;
        a2_analog_log_once(@"打开共享区失败（errno=%d）⇒ 无极摇杆禁用（8 向兜底）", errno);
        return;
    }

    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < (off_t)sizeof(A2AnalogHeader)) {
        if (ftruncate(fd, (off_t)kA2AnalogFileBytes) != 0) {
            close(fd);
            gA2AnalogFailed = 1;
            a2_analog_log_once(@"共享区扩容失败（errno=%d）⇒ 无极摇杆禁用（8 向兜底）", errno);
            return;
        }
    }

    void *map = mmap(NULL, kA2AnalogFileBytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (map == MAP_FAILED) {
        gA2AnalogFailed = 1;
        a2_analog_log_once(@"mmap 共享区失败（errno=%d）⇒ 无极摇杆禁用（8 向兜底）", errno);
        return;
    }

    gA2AnalogMap = (A2AnalogHeader *)map;
    gA2AnalogMap->magic = kA2AnalogMagic;
    gA2AnalogMap->version = kA2AnalogVersion;
    gA2AnalogMap->seq = 0;
    gA2AnalogMap->active = 0;
    gA2AnalogMap->left = 0.0f;
    gA2AnalogMap->forward = 0.0f;
    gA2AnalogMap->reserved = 0;
    gA2AnalogSeq = 0;

    a2_analog_log_once(@"共享区就绪：%@", path);
}

void a2_analog_input_prepare(void) {
    a2_analog_map();
    a2_analog_input_reset();
}

void a2_analog_input_publish(double left, double forward, int active) {
    a2_analog_map();
    if (gA2AnalogMap == NULL) return;

    if (!isfinite(left)) left = 0.0;
    if (!isfinite(forward)) forward = 0.0;
    if (left < -1.0) left = -1.0;
    if (left > 1.0) left = 1.0;
    if (forward < -1.0) forward = -1.0;
    if (forward > 1.0) forward = 1.0;
    if (active == 0 || (fabs(left) < 0.001 && fabs(forward) < 0.001)) {
        active = 0;
        left = 0.0;
        forward = 0.0;
    }

    // seqlock：奇数 = 正在写；偶数 = 稳定。Java 侧读前读后序号相同才采用。
    uint32_t seq = gA2AnalogSeq + 1;
    gA2AnalogMap->seq = seq;
    __sync_synchronize();
    gA2AnalogMap->active = active ? 1u : 0u;
    gA2AnalogMap->left = (float)left;
    gA2AnalogMap->forward = (float)forward;
    __sync_synchronize();
    gA2AnalogMap->seq = seq + 1;
    gA2AnalogSeq = seq + 1;
}

void a2_analog_input_reset(void) {
    if (gA2AnalogMap == NULL) {
        // reset 也可能在建图之前被调用（启动早期）：此时只需保证下一次 publish 是 0。
        return;
    }
    a2_analog_input_publish(0.0, 0.0, 0);
}
