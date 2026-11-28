// 源码：Air2 Java agent —— GL 缓冲区映射的影子实现
// 作用：MC 的 BufferUploader 走 glMapBuffer / glMapBufferRange 上传顶点，
//       而 MG(DirectGLES) 在真机上返回 null ⇒ "Failed to map GL buffer" 崩溃。
//       这里把 map 换成"自己的影子缓冲"，unmap 时用 glBufferSubData 一次性上传。
// 触发：A2IosCompatAgent 的规则 J（把任意类里对 GL15.glMapBuffer / GL30.glMapBufferRange /
//       GL15.glUnmapBuffer 的**调用点**改到本类）。1.16.5 正式版没有 map 调用 ⇒ 规则 J 不命中；
//       1.17+ 的 BufferUploader 被混淆也能命中（不再依赖类名）。
package a2;

import java.lang.reflect.Method;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.concurrent.ConcurrentHashMap;

public final class A2BufferMap {

    /// 影子缓冲：除了数据本体，还要记住这块数据在目标 GL 缓冲里的**起始偏移**。
    /// ★2026-11-13★ 旧版 mapRange 忽略了 offset，unmap 一律按 0 上传 ⇒ 分段映射会写错位置。
    private static final class Shadow {
        final ByteBuffer buf;
        final long offset;

        Shadow(ByteBuffer buf, long offset) {
            this.buf = buf;
            this.offset = offset;
        }
    }

    // 每个 target 当前只保留一个影子缓冲（MC 是串行使用的）
    private static final ConcurrentHashMap<Integer, Shadow> SHADOW = new ConcurrentHashMap<Integer, Shadow>();

    private static Method mMapBuffer;
    private static Method mMapBufferRange;
    private static Method mUnmapBuffer;
    private static Method mGetBufferParameteri;
    private static Method mBufferSubData;
    private static boolean inited = false;
    private static boolean shadowLogged = false;

    private static synchronized void init() {
        if (inited) return;
        inited = true;
        try {
            Class<?> gl15 = Class.forName("org.lwjgl.opengl.GL15");
            mMapBuffer = gl15.getMethod("glMapBuffer", int.class, int.class);
            mUnmapBuffer = gl15.getMethod("glUnmapBuffer", int.class);
            mGetBufferParameteri = gl15.getMethod("glGetBufferParameteri", int.class, int.class);
            mBufferSubData = gl15.getMethod("glBufferSubData", int.class, long.class, ByteBuffer.class);
            try {
                Class<?> gl30 = Class.forName("org.opengl.placeholder.GL30".replace("org.opengl.placeholder", "org.lwjgl.opengl"));
                mMapBufferRange = gl30.getMethod("glMapBufferRange", int.class, long.class, long.class, int.class);
            } catch (Throwable ignored) {
                mMapBufferRange = null;
            }
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] A2BufferMap 初始化失败：" + t);
        }
    }

    private static void noteOnce(String how) {
        if (shadowLogged) return;
        shadowLogged = true;
        System.out.println("[A2IOS-AGENT] GL 缓冲映射已改写为影子缓冲：真机 map 返回 null，改用 "
                + how + " + glBufferSubData 上传");
    }

    /** 对应 GL15.glMapBuffer(target, access)。返回影子缓冲，MC 往里写。 */
    public static ByteBuffer map(int target, int access) {
        init();
        if (mMapBuffer != null) {
            try {
                Object r = mMapBuffer.invoke(null, target, access);
                if (r != null) return (ByteBuffer) r;      // 真映射成功 ⇒ 行为不变（先真后假）
            } catch (Throwable ignored) {
            }
        }
        try {
            int size = (Integer) mGetBufferParameteri.invoke(null, target, 0x8764 /* GL_BUFFER_SIZE */);
            if (size <= 0) size = 65536;              // 拿不到大小就按 64KB 兜底
            ByteBuffer bb = ByteBuffer.allocateDirect(size).order(ByteOrder.nativeOrder());
            SHADOW.put(target, new Shadow(bb, 0L));
            noteOnce("glMapBuffer");
            return bb;
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] A2BufferMap.map 失败：" + t);
            ByteBuffer bb = ByteBuffer.allocateDirect(65536).order(ByteOrder.nativeOrder());
            SHADOW.put(target, new Shadow(bb, 0L));
            return bb;
        }
    }

    /** 对应 GL30.glMapBufferRange(target, offset, length, access)。 */
    public static ByteBuffer mapRange(int target, long offset, long length, int access) {
        init();
        if (mMapBufferRange != null) {
            try {
                Object r = mMapBufferRange.invoke(null, target, offset, length, access);
                if (r != null) return (ByteBuffer) r;
            } catch (Throwable ignored) {
            }
        }
        try {
            int size = (int) Math.max(1, length > 0 ? length : 65536);
            ByteBuffer bb = ByteBuffer.allocateDirect(size).order(ByteOrder.nativeOrder());
            SHADOW.put(target, new Shadow(bb, offset < 0 ? 0L : offset));
            noteOnce("glMapBufferRange");
            return bb;
        } catch (Throwable t) {
            ByteBuffer bb = ByteBuffer.allocateDirect(65536).order(ByteOrder.nativeOrder());
            SHADOW.put(target, new Shadow(bb, offset < 0 ? 0L : offset));
            return bb;
        }
    }

    /** 对应 GL15.glUnmapBuffer(target)：把影子内容真正写进 GL 缓冲（按 map 时的偏移）。 */
    public static boolean unmap(int target) {
        init();
        Shadow sh = SHADOW.remove(target);
        if (sh == null) {
            if (mUnmapBuffer != null) {
                try {
                    Object r = mUnmapBuffer.invoke(null, target);
                    return !(r instanceof Boolean) || (Boolean) r;
                } catch (Throwable ignored) {
                }
            }
            return true;
        }
        if (mBufferSubData == null) {
            return true;
        }
        try {
            sh.buf.flip();
            mBufferSubData.invoke(null, target, Long.valueOf(sh.offset), sh.buf);
        } catch (Throwable t) {
            System.out.println("[A2IOS-AGENT] A2BufferMap.unmap 上传失败：" + t);
        }
        return true;
    }

    private A2BufferMap() {
    }
}
