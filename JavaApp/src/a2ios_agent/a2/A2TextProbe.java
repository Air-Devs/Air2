package a2;

/// 1.16.5 字体探针：只打印，不改状态。
public final class A2TextProbe {
    private static int n = 0;
    private A2TextProbe() {}
    public static void log(float r, float g, float b, float a) {
        n++;
        if (n <= 30 || (n % 500) == 0) {
            System.out.println("[A2-FONT-PROBE] #" + n + " rgba=" + r + "," + g + "," + b + "," + a);
        }
    }
}
