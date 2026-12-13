package a2;

import java.lang.reflect.Method;
import java.nio.ByteBuffer;
import java.util.HashSet;
import java.util.Set;

/// 1.16.5 字体专用层：把 FontTexture 的 RGBA 子图上传改成「整图重建」。
/// 已知后端在子图上传时把 RGB 丢成 0，只剩 alpha；整图 glTexImage2D 路径正常。
public final class A2FontAtlas {
    private static final Set<Integer> FONT_TEX = new HashSet<Integer>();
    private static boolean loggedMark = false;
    private static int replayCount = 0;
    private static int pendingW = 0;
    private static int pendingH = 0;
    private A2FontAtlas() {}

    public static void markCurrent() {
        try {
            Class<?> gl11 = Class.forName("org.lwjgl.opengl.GL11");
            Method getInteger = gl11.getMethod("glGetInteger", int.class);
            Integer id = (Integer) getInteger.invoke(null, 0x8069); // GL_TEXTURE_BINDING_2D
            if (id != null && id.intValue() != 0) {
                FONT_TEX.add(id);
                if (!loggedMark) {
                    loggedMark = true;
                    System.out.println("[A2-FONT-ATLAS] 已标记字体纹理 id=" + id);
                }
            }
        } catch (Throwable t) {
            System.out.println("[A2-FONT-ATLAS] mark 失败: " + t);
        }
    }

    public static void beforeUpload(int width, int height) {
        pendingW = width;
        pendingH = height;
    }

    public static void afterUpload() {
        int width = pendingW;
        int height = pendingH;
        try {
            Class<?> gl11 = Class.forName("org.lwjgl.opengl.GL11");
            Method getInteger = gl11.getMethod("glGetInteger", int.class);
            Integer idObj = (Integer) getInteger.invoke(null, 0x8069);
            if (idObj == null || !FONT_TEX.contains(idObj)) {
                return;
            }
            int id = idObj.intValue();
            int w = 256, h = 256;
            ByteBuffer buf = ByteBuffer.allocateDirect(w * h * 4);
            Method getImage = gl11.getMethod("glGetTexImage", int.class, int.class, int.class, int.class, ByteBuffer.class);
            Method texImage2D = gl11.getMethod("glTexImage2D", int.class, int.class, int.class, int.class, int.class, int.class, int.class, int.class, ByteBuffer.class);
            getImage.invoke(null, 0x0DE1, 0, 0x1908, 0x1401, buf); // GL_TEXTURE_2D,RGBA,UBYTE
            int alphaPx = 0;
            for (int i = 0; i < w * h; i++) {
                int a = buf.get(i * 4 + 3) & 0xFF;
                if (a != 0) {
                    buf.put(i * 4, (byte) 0xFF);
                    buf.put(i * 4 + 1, (byte) 0xFF);
                    buf.put(i * 4 + 2, (byte) 0xFF);
                    alphaPx++;
                }
            }
            texImage2D.invoke(null, 0x0DE1, 0, 0x1908, w, h, 0, 0x1908, 0x1401, buf);
            if (replayCount < 8 || (replayCount % 200) == 0) {
                System.out.println("[A2-FONT-ATLAS] tex=" + id + " glyph=" + width + "x" + height
                        + " alphaPx=" + alphaPx + " replay#" + replayCount);
            }
            replayCount++;
        } catch (Throwable t) {
            System.out.println("[A2-FONT-ATLAS] replay 失败: " + t);
        }
    }
}
