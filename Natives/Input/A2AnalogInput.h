// ============================================================================
//  Natives/Input/A2AnalogInput.h
//  Air2 —— 无极摇杆的 native → Java 共享区
// ----------------------------------------------------------------------------
//  · 摇杆只负责产生连续向量；真正的「轴」由 Java agent 在
//    KeyboardInput.tick 之后写进游戏的 moveVector。
//  · native 与 Java 之间不新增 JNI 依赖，沿用着色器桥同一套做法：
//    Documents/a2_analog_input.bin，mmap + seqlock。
//  · 这份共享区只读给 Java；写方只有本文件的 publish（主线程）。
//
//  ★为什么不用 JNI★
//    agent 类可能落在另一个类加载器上，JNI 注册/查找在真机上已经踩过坑；
//    mmap 文件没有类加载器概念，路径由启动器统一下发。
// ============================================================================
#ifndef A2_ANALOG_INPUT_H
#define A2_ANALOG_INPUT_H

#ifdef __cplusplus
extern "C" {
#endif

/// 创建/映射共享区并清零。启动器在建 VM 之前调用一次。
/// 失败只记一行日志，不阻塞启动；摇杆仍走原来的 8 向按键兜底。
void a2_analog_input_prepare(void);

/// 发布一帧摇杆轴。
/// @param left   左为正（与 Minecraft 的 leftImpulse 同号）
/// @param forward 前为正（与 Minecraft 的 forwardImpulse 同号）
/// @param active 0 = 松开/无效；1 = 有效
void a2_analog_input_publish(double left, double forward, int active);

/// 退回中位（结束会话 / 切到 D-pad 时用）。
void a2_analog_input_reset(void);

#ifdef __cplusplus
}
#endif

#endif /* A2_ANALOG_INPUT_H */
