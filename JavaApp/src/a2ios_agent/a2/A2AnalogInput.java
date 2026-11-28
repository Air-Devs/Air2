package a2;

import java.lang.reflect.Constructor;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.MappedByteBuffer;
import java.nio.channels.FileChannel;
import java.nio.file.Paths;
import java.nio.file.StandardOpenOption;

/**
 * ★[A2-ANALOG] 无极摇杆的 Java 侧读取器★
 *
 * <p>native 触摸层把连续轴写进 Documents/a2_analog_input.bin（mmap + seqlock），
 * 本类只做三件事：
 * <ul>
 *   <li>按 {@code -Da2.analog.input} 映射共享区；文件还没建好时每秒重试一次。</li>
 *   <li>读取 active / left / forward；序号撕裂或未激活时返回 false。</li>
 *   <li>{@link #overrideMoveVector(Object)} 在 KeyboardInput.tick() 末尾被调用：
 *       未激活原样返回；激活时用当前 Vec2 的类构造一个带力度的新向量。</li>
 * </ul>
 *
 * <p>★为什么不直接引用 Vec2★
 * 本类在 agent jar 的系统类加载器里，Vec2 在游戏类加载器里；编译期不依赖游戏类，
 * 运行时用 {@code current.getClass()} 取构造器，完全不碰类名/混淆。
 *
 * <p>★失败策略★
 * 任何 IO/反射异常都只记一次并退回原向量；绝不让摇杆把游戏 tick 搞崩。
 */
public final class A2AnalogInput {

    /** 与 Natives/Input/A2AnalogInput.m 逐字节一致。 */
    private static final int MAGIC = 0x41324158;      // 'A2AX'
    private static final int VERSION = 1;
    private static final int OFF_MAGIC = 0;
    private static final int OFF_VERSION = 4;
    private static final int OFF_SEQ = 8;
    private static final int OFF_ACTIVE = 12;
    private static final int OFF_LEFT = 16;
    private static final int OFF_FORWARD = 20;
    private static final int MAP_BYTES = 24;

    private static final long RETRY_NANOS = 1_000_000_000L;

    private static MappedByteBuffer sMap;
    private static boolean sMapDisabled;
    private static long sLastTryNanos;
    private static boolean sLoggedMap;
    private static boolean sLoggedMapFailure;
    private static boolean sLoggedActive;
    private static boolean sLoggedOverrideFailure;

    private static volatile float sLeft;
    private static volatile float sForward;
    private static Constructor<?> sVec2Ctor;
    private static Class<?> sVec2Class;

    private A2AnalogInput() {
    }

    /**
     * KeyboardInput.tick() 末尾注入的入口。
     *
     * @param current 游戏本 tick 已经算好的 moveVector（本方法不修改它）
     * @return 摇杆激活时返回新的 Vec2(left, forward)；否则返回 current
     */
    public static Object overrideMoveVector(Object current) {
        if (current == null || !isActive()) {
            return current;
        }
        try {
            Class<?> cls = current.getClass();
            Constructor<?> ctor = sVec2Ctor;
            if (ctor == null || sVec2Class != cls) {
                ctor = cls.getDeclaredConstructor(float.class, float.class);
                ctor.setAccessible(true);
                sVec2Ctor = ctor;
                sVec2Class = cls;
            }
            if (!sLoggedActive) {
                sLoggedActive = true;
                System.out.println("[A2-ANALOG] 模拟轴已接管 moveVector（left/forward 连续值）");
            }
            return ctor.newInstance(sLeft, sForward);
        } catch (Throwable t) {
            if (!sLoggedOverrideFailure) {
                sLoggedOverrideFailure = true;
                System.out.println("[A2-ANALOG] 构造 moveVector 失败，退回键盘向量：" + t);
            }
            return current;
        }
    }

    /** 读共享区；active=0、序号撕裂、文件/魔法不匹配都返回 false。 */
    private static boolean isActive() {
        MappedByteBuffer b = ensureMapped();
        if (b == null) {
            return false;
        }
        // 写方频率 = 触摸事件频率；偶发读到奇数序号时重试两次即可。
        for (int attempt = 0; attempt < 3; attempt++) {
            int seq1 = b.getInt(OFF_SEQ);
            if ((seq1 & 1) != 0) {
                continue;
            }
            int active = b.getInt(OFF_ACTIVE);
            float left = b.getFloat(OFF_LEFT);
            float forward = b.getFloat(OFF_FORWARD);
            int seq2 = b.getInt(OFF_SEQ);
            if (seq1 != seq2) {
                continue;
            }
            if (active == 0) {
                return false;
            }
            if (!Float.isFinite(left) || !Float.isFinite(forward)) {
                return false;
            }
            if (left < -1.0f) left = -1.0f;
            if (left > 1.0f) left = 1.0f;
            if (forward < -1.0f) forward = -1.0f;
            if (forward > 1.0f) forward = 1.0f;
            sLeft = left;
            sForward = forward;
            return true;
        }
        return false;
    }

    private static synchronized MappedByteBuffer ensureMapped() {
        if (sMap != null) {
            return sMap;
        }
        if (sMapDisabled) {
            return null;
        }
        long now = System.nanoTime();
        if (sLastTryNanos != 0L && now - sLastTryNanos < RETRY_NANOS) {
            return null;
        }
        sLastTryNanos = now;

        String path = System.getProperty("a2.analog.input");
        if (path == null || path.length() == 0) {
            sMapDisabled = true;
            System.out.println("[A2-ANALOG] 没有 -Da2.analog.input ⇒ 模拟轴禁用（8 向兜底）");
            return null;
        }

        try {
            FileChannel ch = FileChannel.open(Paths.get(path), StandardOpenOption.READ);
            try {
                MappedByteBuffer m = ch.map(FileChannel.MapMode.READ_ONLY, 0, MAP_BYTES);
                m.order(ByteOrder.LITTLE_ENDIAN);
                if (m.getInt(OFF_MAGIC) != MAGIC || m.getInt(OFF_VERSION) != VERSION) {
                    // native 可能刚创建/正在写头：不永久禁用，下一秒重试。
                    return null;
                }
                sMap = m;
                if (!sLoggedMap) {
                    sLoggedMap = true;
                    System.out.println("[A2-ANALOG] 共享区已映射：" + path);
                }
                return sMap;
            } finally {
                ch.close();
            }
        } catch (Throwable t) {
            if (!sLoggedMapFailure) {
                // 文件还没建好是正常路径（第一次触摸前），只打一次，避免刷屏。
                sLoggedMapFailure = true;
                System.out.println("[A2-ANALOG] 共享区暂不可读（每秒重试）：" + t);
            }
            return null;
        }
    }
}
