# ============================================================
# Air2 — Java 侧构建（启动核心 + LWJGL 补丁类）
#
# 两个产物（★两件事，互不混同★）：
#   build/air2-launch.jar         自研启动核心（src/launcher/）—— 消费启动计划、派发主类
#   build/air2-lwjgl-patch.jar    org.lwjgl.* 补丁类（src/lwjgl/）—— 层 2，按需逐片落位
# 随 app bundle 交付：scripts/gen_xcodeproj.py 生成的
#   「Build Java Launch Core」脚本阶段会 make 一次并把两个 jar 拷进
#   Air2.app/Java/（IPA 内路径 Payload/Air2.app/Java/…）。
#
# 为什么钉死 Java 8：iOS 内嵌 JRE 是 OpenJDK 8/17/21，class 文件必须能被
# 最低那档读（-source 8 -target 8 ⇒ major 52）。BOOTJDK 缺省取
# /usr/libexec/java_home -v 1.8；在 Windows 上没这个可执行文件也没关系，
# 有 javac 在 PATH 即可（调用方显式传 BOOTJDK 时优先用它）。
#
# 依赖：只依赖 JDK（javac/jar）。
#   · 启动核心（src/launcher/**）**不引入任何第三方库** ⇒ 不用 -cp。
#   · LWJGL 补丁类（src/lwjgl/**）★必须★以「被它覆盖的官方 LWJGL jar」为编译期 -cp：
#     这些类按官方签名覆写 org.lwjgl.*（如本仓 GLFW.java 引用官方 GLFWImage、
#     MemoryUtil、libffi 等），没有 -cp 则 javac 报 "package org.lwjgl does not exist"。
#     该 jar 集已在本仓登记（docs/DEPENDENCIES.md「Java 库 · LWJGL」）且随包
#     （Libraries/Jars/lwjgl-341/）⇒ 这不是新增依赖，只是编译期可见性。
# ============================================================
SOURCEDIR := src/launcher
OUTPUTDIR := build
JARNAME   := air2-launch

# LWJGL 补丁类（★决策：org.lwjgl.* 补丁放 Java 侧、独立 jar★）
LWJGL_SRCDIR  := src/lwjgl
LWJGL_JARNAME := air2-lwjgl-patch

# ★编译期★ classpath：官方 LWJGL jar（补丁类覆盖它们，必须能看到官方签名）。
# 运行期不用它 —— 运行期 classpath 由启动计划给出（libs/lwjgl-<ver>/*）。
LWJGL_CP := ../Libraries/Jars/lwjgl-341

BOOTJDK ?= $(shell /usr/libexec/java_home -v 1.8 2>/dev/null || echo "")
JAVAC   := $(if $(BOOTJDK),$(BOOTJDK)/bin/javac,javac)
JARTOOL := $(if $(BOOTJDK),$(BOOTJDK)/bin/jar,jar)

SOURCES := $(shell find $(SOURCEDIR) -name '*.java' 2>/dev/null)
CLASSES := $(OUTPUTDIR)/classes
TARGET  := $(OUTPUTDIR)/$(JARNAME).jar

LWJGL_SOURCES := $(shell find $(LWJGL_SRCDIR) -name '*.java' 2>/dev/null)
LWJGL_CLASSES := $(OUTPUTDIR)/lwjgl-classes
LWJGL_TARGET  := $(OUTPUTDIR)/$(LWJGL_JARNAME).jar

.PHONY: all lwjgl clean verify verify-lwjgl ownglfw verify-ownglfw overlay verify-overlay pojav verify-pojav

all: $(TARGET) lwjgl

$(TARGET): $(SOURCES)
	@test -n "$(SOURCES)" || { echo "错误：$(SOURCEDIR) 下没有 .java"; exit 1; }
	@rm -rf $(CLASSES) && mkdir -p $(CLASSES)
	@echo "==> javac $(JAVAC)"
	@$(JAVAC) -source 8 -target 8 -encoding UTF-8 -Xlint:-options -d $(CLASSES) $(SOURCES)
	@echo "==> jar -> $@"
	@rm -f $(TARGET)
	@$(JARTOOL) cf $(TARGET) -C $(CLASSES) .
	@$(JARTOOL) tf $(TARGET) | wc -l | tr -d ' ' | sed 's/^/    条目数: /'

# 包内自证：jar 里不得出现任何 Pojav / Boardwalk 传承的类。
# 命中非 0 即失败 —— 这条是「Java 侧已换成自研」的机器判据，不靠人眼。
verify: $(TARGET)
	@echo "==> 包内自证：扫 net/kdt/pojavlaunch 与 Boardwalk"
	@hits=$$( $(JARTOOL) tf $(TARGET) | grep -cE 'net/kdt/pojavlaunch|Boardwalk' || true ); \
	 echo "    命中 = $$hits"; \
	 [ "$$hits" = "0" ] || { echo "错误：jar 内仍有 Pojav/Boardwalk 传承类"; exit 1; }

# LWJGL 补丁 jar：类 + META-INF 清单（清单让「哪几片已落」在包内可判）。
# ★源目录里可能暂时一个 .java 都没有★（补丁逐片落位）⇒ 不报错，只出空壳 + 清单。
lwjgl: $(LWJGL_TARGET)

$(LWJGL_TARGET): $(LWJGL_SOURCES)
	@rm -rf $(LWJGL_CLASSES) && mkdir -p $(LWJGL_CLASSES)
	@echo "==> LWJGL 补丁 jar -> $@（$(words $(LWJGL_SOURCES)) 个 .java）"
	@if [ -n "$(LWJGL_SOURCES)" ]; then \
	  $(JAVAC) -source 8 -target 8 -encoding UTF-8 -Xlint:-options -cp "$(LWJGL_CP)/*" -d $(LWJGL_CLASSES) $(LWJGL_SOURCES); \
	fi
	@rm -f $(LWJGL_TARGET)
	@$(JARTOOL) cf $(LWJGL_TARGET) -C $(LWJGL_CLASSES) . -C $(LWJGL_SRCDIR) META-INF
	@$(JARTOOL) tf $(LWJGL_TARGET) | sed 's/^/    /'

# 补丁 jar 两条判据：
#   ① 不得带 Pojav/Boardwalk 包名（老树 overlay 是 org.lwjgl.*，复用不引入这两个包）；
#   ② ★已落类★必须真在 jar 内（复用的 9 个覆盖类 + 1 个编译期注解补丁）—— 防「以为落了」。
verify-lwjgl: $(LWJGL_TARGET)
	@echo "==> 包内自证（LWJGL 补丁 jar）：扫 net/kdt/pojavlaunch 与 Boardwalk"
	@hits=$$( $(JARTOOL) tf $(LWJGL_TARGET) | grep -cE 'net/kdt/pojavlaunch|Boardwalk' || true ); \
	 echo "    命中 = $$hits"; \
	 [ "$$hits" = "0" ] || { echo "错误：补丁 jar 内仍有 Pojav/Boardwalk 传承类"; exit 1; }
	@echo "==> 复核：应落 9 个 org.lwjgl.* 覆盖类 + javax/annotation/Nullable.class"
	@for c in org/lwjgl/glfw/GLFW.class org/lwjgl/glfw/Callbacks.class \
	          org/lwjgl/glfw/GLFWNativeCocoa.class org/lwjgl/glfw/GLFWNativeEGL.class \
	          org/lwjgl/glfw/CallbackBridge.class org/lwjgl/glfw/GLFWWindowProperties.class \
	          org/lwjgl/stb/STBImageResize.class org/lwjgl/system/Callback.class \
	          org/lwjgl/system/CallbackI.class javax/annotation/Nullable.class ; do \
	   $(JARTOOL) tf $(LWJGL_TARGET) | grep -qx "$$c" || { echo "错误：补丁 jar 缺 $$c"; exit 1; }; \
	 done; \
	 echo "    已落 10 个类（含编译期注解补丁）"

# ------------------------------------------------------------------
# [A2-OWNGLFW-1] 自研 org.lwjgl.glfw.* 最小集（净室线，独立于上面的复用线补丁 jar）。
# 与复用线的 air2-lwjgl-patch.jar 并存但互不混同：本 jar 用于日后「整块替换」。
# 编译期需要官方 jar 提供 SPI/Struct 类型；运行时由 libs/lwjgl-<ver>/* 提供。
ownglfw: verify-ownglfw

verify-ownglfw:
	@echo "==> 自研 GLFW 自证（编译 + 薄 JNI 符号对齐 + 包内自证）"
	@python3 scripts/ownglfw_verify.py

# ------------------------------------------------------------------
# [A2-GLFW-OVERLAY-1] 复用线覆盖层（src/lwjgl/**）的 native 对端自证。
# 与上面自研线互不混同：本 target 校验的是「复用线 Java 声明 ↔ Natives/Input/
# a2_glfw_overlay_bridge.m 的实现」逐名对齐 + pojav* 契约 + 渲染器解耦 + 判据锚点。
# 纯文本校验，不需要 javac ⇒ 任何机器可跑。
# ------------------------------------------------------------------
overlay: verify-overlay

verify-overlay:
	@echo "==> 复用线 GLFW 覆盖层 native 自证（JNI 逐名对齐 + pojav* 契约 + 解耦）"
	@python3 ../scripts/verify_glfw_overlay_native.py

clean:
	rm -rf $(OUTPUTDIR)

# ============================================================
# Pojav 后端 Java 核心（★独立源根、独立 jar★ —— ADR-026 / 计划书 §6.5）
#
# 为什么必须独立、不能并进主 jar：
#   主 jar 的 verify 断言「包内 0 处 net/kdt/pojavlaunch」—— 那是「Java 侧已是自研」
#   的机器判据。把 25 个类挪进 src/launcher，这条判据立刻变红，而唯一的修法是把
#   判据删掉。判据一删，就再没有东西挡「自研类被 Pojav 类悄悄顶替」。
#   拆成两个 jar，两条判据同时成立：主 jar 0 命中 / pojav jar 25 类齐全。
#
# 编译期 classpath 三样（缺一样都编不过，逐样实测过）：
#   gson-2.13.1.jar     Pojav 的 JSON 解析（上游就 vendor 在 libs/others/）
#   lwjgl.jar           GLFW / MemoryUtil 等官方签名
#   lwjgl-lwjglx.jar    org.lwjgl.glfw.CallbackBridge 的官方版本
#
# ★运行期还要 air2-lwjgl-patch.jar★：Pojav 的 Java 侧 import 的是
#   org.lwjgl.glfw.CallbackBridge，而 iOS 上能用的那个实现来自本仓补丁 jar
#   （官方版走 native GLFW，iOS 上根本起不来）。所以 pojav 会话的 classpath 是
#       air2-launch.jar : air2-pojav-core.jar : air2-lwjgl-patch.jar
#   —— 计划书 §6.5 原文只写了前两个，漏了第三个。这是实测出来的，已回写文档。
# ============================================================
POJAV_SRCDIR  := src/pojav
POJAV_JARNAME := air2-pojav-core
POJAV_CLASSES := $(OUTPUTDIR)/pojav-classes
POJAV_TARGET  := $(OUTPUTDIR)/$(POJAV_JARNAME).jar

# ★编译期★ classpath（运行期由启动计划给，不依赖这个变量）。
POJAV_CP := libs/others/gson-2.13.1.jar:$(LWJGL_CP)/lwjgl.jar:$(LWJGL_CP)/lwjgl-lwjglx.jar

POJAV_SOURCES := $(shell find $(POJAV_SRCDIR) -name '*.java' 2>/dev/null)

# 期望的顶层类个数（含子包 value/ utils/ uikit/ tools/，不含内部类与匿名类）。
# 上游清单固定 25 个。★注意不是「net/kdt/pojavlaunch/ 这一层 8 个」★ ——
# 子包里的 17 个（launcherprofiles 7 个、value 5 个、utils 2、uikit 2、tools 1）
# 才是主体，写错正则会让判据变成「8 = 8」这种自己骗自己的绿。
POJAV_TOP_CLASSES := 25

pojav: $(POJAV_TARGET)

$(POJAV_TARGET): $(POJAV_SOURCES)
	@test -n "$(POJAV_SOURCES)" || { echo "错误：$(POJAV_SRCDIR) 下没有 .java"; exit 1; }
	@rm -rf $(POJAV_CLASSES) && mkdir -p $(POJAV_CLASSES)
	@echo "==> javac（pojav，$(words $(POJAV_SOURCES)) 个 .java）"
	@$(JAVAC) -source 8 -target 8 -encoding UTF-8 -Xlint:-options \
	  -cp "$(POJAV_CP)" -d $(POJAV_CLASSES) $(POJAV_SOURCES)
	@rm -f $(POJAV_TARGET)
	@$(JARTOOL) cf $(POJAV_TARGET) -C $(POJAV_CLASSES) .
	@$(JARTOOL) tf $(POJAV_TARGET) | wc -l | tr -d ' ' | sed 's/^/    条目数: /'

# 三条判据（任何一条不成立都说明「拆」已经退化了）：
#   ① 25 个顶层类齐全 —— 少于 25 说明有类没编进来，而缺的那个多半是主类
#      PojavLauncher（缺它 ⇒ 运行期 NoClassDefFoundError，且报错在 JVM 深处）
#   ② PojavLauncher 这个主类真在 —— 兜住「① 靠内部类凑数」的情况
#   ③ 不得含 dev/airdevs —— 两个后端的 Java 侧不许互相混入
verify-pojav: $(POJAV_TARGET)
	@echo "==> 包内自证（pojav jar）：25 个 net/kdt 顶层类（含子包）"
	@n=$$( $(JARTOOL) tf $(POJAV_TARGET) | grep -E "^net/kdt/[A-Za-z0-9_/]+[.]class$$" | wc -l | tr -d ' ' ); \
	 echo "    顶层类 = $$n"; \
	 [ "$$n" = "$(POJAV_TOP_CLASSES)" ] || { \
	   echo "错误：期望 $(POJAV_TOP_CLASSES) 个顶层类，实际 $$n"; \
	   $(JARTOOL) tf $(POJAV_TARGET) | grep -E "^net/kdt/" | sed 's/^/      /'; \
	   exit 1; }
	@$(JARTOOL) tf $(POJAV_TARGET) | grep -qx "net/kdt/pojavlaunch/PojavLauncher.class" \
	  || { echo "错误：缺主类 net/kdt/pojavlaunch/PojavLauncher.class"; exit 1; }
	@echo "    主类 PojavLauncher 在"
	@hits=$$( $(JARTOOL) tf $(POJAV_TARGET) | grep -c 'dev/airdevs' || true ); \
	 echo "    dev/airdevs 命中 = $$hits"; \
	 [ "$$hits" = "0" ] || { echo "错误：pojav jar 混入了自研类"; exit 1; }
