package a2;

/**
 * ★[A2-FBO] 1.16.5 专用 FBO 上屏入口★
 *
 * <p>为什么需要：1.16.5 的 {@code Framebuffer.blitToScreen} 走 Tesselator 客户端顶点数组，
 * MobileGlues 的 {@code glVertexPointer/glTexCoordPointer/glColorPointer/glEnableClientState}
 * 是空桩 ⇒ 主 FBO 已画好、默认 FBO 仍恒黑。本类只做一件事：把主 FBO 的颜色纹理交给
 * native 的 GLSL/VBO 上屏器，完全不碰固定管线。
 *
 * <p>调用点唯一：{@code A2IosCompatAgent} 把 {@code deg.c(IIZ)V} 的方法体替换成对本方法的调用。
 * 只在 {@code -Da2.fbo.blit=1}（1.16.5 + MobileGlues）时注入。
 */
public final class A2FboBlit {

    private static boolean sNativeFailed;

    static {
        // ★为什么在类里再 load 一次★
        // A2Entry 的 System.load 只把主二进制注册到「加载 A2Entry 的那个类加载器」。
        // 本类从 patchios_agent.jar 加载，可能落在另一个类加载器上；JNI 的 native 查找
        // 按「定义本类的加载器」查库，找不到就 UnsatisfiedLinkError（真机 lastlog.old-2）。
        // 这里按 CodeSource 反推 App.app/Air2，把同一镜像注册到本类的加载器。
        try {
            java.security.CodeSource cs = A2FboBlit.class.getProtectionDomain().getCodeSource();
            if (cs != null && cs.getLocation() != null) {
                java.io.File jar = new java.io.File(cs.getLocation().toURI());
                java.io.File app = new java.io.File(jar.getParentFile().getParentFile(), "Air2");
                if (app.isFile()) {
                    System.load(app.getAbsolutePath());
                    System.out.println("[A2-FBO] A2FboBlit 已注册 nativeLibrary: " + app);
                } else {
                    System.out.println("[A2-FBO] ★找不到 nativeLibrary★: " + app);
                }
            }
        } catch (Throwable t) {
            // 已加载到别的 loader 时 System.load 会抛；保留已有映射，继续尝试 native 调用。
            System.out.println("[A2-FBO] nativeLibrary 注册异常（继续尝试已有映射）: " + t);
        }
    }

    private A2FboBlit() {
    }

    /**
     * 把 {@code tex} 这张 FBO 颜色纹理画到默认 FBO（屏幕）。
     *
     * <p>只做一层 Java 包装：native 未注册时只记录一次并返回，绝不让 Minecraft 因
     * UnsatisfiedLinkError 直接崩掉；画面保持黑，但日志能继续取证。
     */
    public static void blit(int fbo, int tex, int width, int height, boolean disableBlend) {
        if (sNativeFailed) return;
        try {
            blitNative(fbo, tex, width, height, disableBlend);
        } catch (UnsatisfiedLinkError e) {
            sNativeFailed = true;
            System.out.println("[A2-FBO] ★native 未注册★（不再重试，保留黑屏不崩）: " + e);
        }
    }

    private static native void blitNative(int fbo, int tex, int width, int height, boolean disableBlend);
}
