package a2;

import java.lang.reflect.Method;

/// 1.16.5 字体纹理：把采样 RGB 映射到 alpha，绕开后端丢 RGB。
public final class A2FontSwizzle {
    private static boolean applied = false;
    private A2FontSwizzle() {}
    public static void apply() {
        try {
            Class<?> gl11 = Class.forName("org.lwjgl.opengl.GL11");
            Method p = gl11.getMethod("glTexParameteri", int.class, int.class, int.class);
            // GL_TEXTURE_2D=3553; GL_TEXTURE_SWIZZLE_R/G/B=0x8E42/43/44; GL_ALPHA=6406
            p.invoke(null, 3553, 0x8E42, 6406);
            p.invoke(null, 3553, 0x8E43, 6406);
            p.invoke(null, 3553, 0x8E44, 6406);
            if (!applied) {
                applied = true;
                System.out.println("[A2-FONT-SWIZZLE] RGB=ALPHA 已设置");
            }
        } catch (Throwable t) {
            System.out.println("[A2-FONT-SWIZZLE] 失败: " + t);
        }
    }
}
