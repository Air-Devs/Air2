/*
 * Air2 — org.lwjgl.opengl.DisplayMode 补丁层（1.12.2）
 *
 * 背景：LWJGLX 的 org.lwjgl.opengl.Display 把 Minecraft 传进来的
 * `new DisplayMode(854, 480)` 直接写进 displayWidth/displayHeight；
 * 而 iOS 的 drawable 是 2622x1206 物理像素。结果 Mojang 启动画面按
 * 854x480 布局，只占左下 1/3，直到窗口尺寸事件才被拉回全屏。
 *
 * 老 Air 的 GLFW 路径从第一帧就用物理像素。这里只改 DisplayMode 的
 * 初始 854x480 这一种情况：读取启动计划下发的 -Dglfw.windowSize。
 * 其它分辨率（全屏模式列表等）保持原值。
 */
package org.lwjgl.opengl;

public final class DisplayMode {
    static {
        System.out.println("[A2-DM] DisplayMode patch loaded: glfw.windowSize="
                + System.getProperty("glfw.windowSize"));
    }

    private final int width;
    private final int height;
    private final int bpp;
    private final int freq;
    private final boolean fullscreen;

    public DisplayMode(int width, int height) {
        this(width, height, 0, 0);
    }

    DisplayMode(int width, int height, int bpp, int freq) {
        this(width, height, bpp, freq, false);
    }

    private DisplayMode(int width, int height, int bpp, int freq, boolean fullscreen) {
        int w = width;
        int h = height;
        if ((width == 854 && height == 480) || (width == 874 && height == 402)) {
            String ws = System.getProperty("glfw.windowSize");
            if (ws != null) {
                String[] p = ws.split("x");
                if (p.length == 2) {
                    try {
                        int pw = Integer.parseInt(p[0].trim());
                        int ph = Integer.parseInt(p[1].trim());
                        if (pw > 0 && ph > 0) {
                            w = pw;
                            h = ph;
                        }
                    } catch (NumberFormatException ignored) {
                    }
                }
            }
        }
        this.width = w;
        this.height = h;
        this.bpp = bpp;
        this.freq = freq;
        this.fullscreen = fullscreen;
    }

    public boolean isFullscreenCapable() {
        return fullscreen;
    }

    public int getWidth() {
        return width;
    }

    public int getHeight() {
        return height;
    }

    public int getBitsPerPixel() {
        return bpp;
    }

    public int getFrequency() {
        return freq;
    }

    @Override
    public boolean equals(Object obj) {
        if (this == obj) return true;
        if (!(obj instanceof DisplayMode)) return false;
        DisplayMode m = (DisplayMode) obj;
        return width == m.width && height == m.height && bpp == m.bpp && freq == m.freq;
    }

    @Override
    public int hashCode() {
        int r = width;
        r = 31 * r + height;
        r = 31 * r + bpp;
        r = 31 * r + freq;
        return r;
    }

    @Override
    public String toString() {
        return width + " x " + height + " x " + bpp + " @" + freq + "Hz";
    }
}
