//
//  A2ModLoaderInstaller.h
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
//
//  把模组加载器真正装进版本目录。
//
//  各家机制不同：
//
//  **Fabric 系**（Fabric / Quilt / LegacyFabric）
//    从 meta 服务取 profile json，里面含完整的启动配置
//    （mainClass / libraries / arguments）。
//    我们只需：
//      1. 下载 profile json（官方源失败时降级到 BMCLAPI 镜像）
//      2. 与它 inheritFrom 指定的原版 json 严格合并，写出自洽的版本 json
//         （主类 / arguments 两段 / libraries / assetIndex / downloads 全合）
//      3. 按 maven 坐标并发下载依赖（sha1 校验 + 整批重试 + 逐库状态）
//    每一步都打 [A2-LOADER] 日志，真机上按前缀 grep 即可定位卡在哪一环。
//
//  **Forge / NeoForge**
//    官方只提供 installer jar，标准做法是跑 `java -jar installer --installClient`。
//    iOS 上不方便在安装期启动 JVM，我们改为：
//      1. 下载 installer jar
//      2. 从 jar 里读 install_profile.json / version.json
//      3. 按其声明的坐标构造 libraries 列表，直接下 maven 依赖
//      4. 合并生成版本 json
//    跳过需要执行代码的 processors 步骤 —— 那些是给旧版本做字节码
//    修补用的，现代版本多数不需要。
//
//  不支持自动安装的（OptiFine / Babric / LiteLoader 等）
//    这些官方没有稳定的自动化接口，ZL2 也标记为 autoDownloadable = false。
//    我们同样不假装支持，UI 上明确标注需要手动安装。
//

#import <Foundation/Foundation.h>
#import "A2ModLoaderAPI.h"

NS_ASSUME_NONNULL_BEGIN

@interface A2ModLoaderInstaller : NSObject

/// 安装加载器到指定版本。
///
/// @param loader   加载器版本
/// @param mcVersion 对应的原版 MC 版本名（原版必须先装好）
/// @param versionName 目标版本名（如 1.21.5-fabric）
/// @param gameHome 游戏根目录
/// @param progress 进度（0~1, 说明）
/// @param completion 完成回调
- (void)installLoader:(A2ModLoaderVersion *)loader
            mcVersion:(NSString *)mcVersion
          versionName:(NSString *)versionName
             gameHome:(NSString *)gameHome
             progress:(void (^)(double progress, NSString *message))progress
           completion:(void (^)(BOOL success, NSError * _Nullable error))completion;

/// 该加载器是否支持自动安装
+ (BOOL)supportsAutoInstall:(A2ModLoaderType)type;

/// 取消安装。
///
/// 下载阶段的取消由 A2GameInstaller 自己 `cancelAll` 收掉；本方法补的是那件
/// 「取消下载停不下来的事」：Forge 系已经在 **helper appex 进程**里跑起来的官方 installer
/// —— 结束那个进程（它的 JVM 随之销毁），然后按铁律重新拉起一个干净的供 JIT 使用。
/// 真正的收尾（含重启）由请求中断回执驱动，只有一条路径会回调 completion。
- (void)cancel;

@end

NS_ASSUME_NONNULL_END
