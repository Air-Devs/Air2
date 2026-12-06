package a2;

public final class A2SyncLog {
    private static int count = 0;

    private A2SyncLog() {}

    public static void once(int fps) {
        if (count++ < 8) {
            System.out.println("[A2-SYNC] Display.sync fps=" + fps
                + " now=" + System.nanoTime());
        }
    }
}
