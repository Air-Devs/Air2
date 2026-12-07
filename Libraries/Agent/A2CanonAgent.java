package a2;

import java.lang.instrument.ClassFileTransformer;
import java.lang.instrument.Instrumentation;
import java.security.ProtectionDomain;

import org.objectweb.asm.ClassReader;
import org.objectweb.asm.ClassVisitor;
import org.objectweb.asm.ClassWriter;
import org.objectweb.asm.MethodVisitor;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.tree.ClassNode;
import org.objectweb.asm.tree.InsnList;
import org.objectweb.asm.tree.InsnNode;
import org.objectweb.asm.tree.LdcInsnNode;
import org.objectweb.asm.tree.MethodInsnNode;
import org.objectweb.asm.tree.MethodNode;

/**
 * Air2:
 *  1) 1.12.2 FolderResourcePack 的 cek.a(File,String) 把每个资源文件
 *     File.getCanonicalPath() 走一次 native realpath；启动期 50%+ 时间耗在这里。
 *  2) Minecraft.getSystemTime() = Sys.getTime()*1000/getTimerResolution()，
 *     而 Sys.getTime() 返回纳秒、resolution=1000 ⇒ 游戏时钟快 100 万倍：
 *     全景疯转、光标疯闪、tick 全乱。把 Sys.getTime() 改成毫秒。
 *  3) LWJGLX Sync.getTime() 也依赖同一套错误单位；直接改成 System.nanoTime()。
 */
public final class A2CanonAgent implements ClassFileTransformer {

    public static void premain(String args, Instrumentation inst) {
        try {
            A2IosCompatAgent.premain(args, inst);
        } catch (Throwable t) {
            System.out.println("[A2-CANON] original agent failed: " + t);
            t.printStackTrace();
        }
        inst.addTransformer(new A2CanonAgent());
        inst.addTransformer(new A2FontAtlasAgent());
        System.out.println("[A2-CANON] installed (cek path + game clock + font atlas)");
    }

    @Override
    public byte[] transform(ClassLoader loader, String className, Class<?> classBeingRedefined,
                            ProtectionDomain protectionDomain, byte[] classfileBuffer) {
        try {
            if ("cek".equals(className)) {
                return patchCek(classfileBuffer);
            }
            if ("org/lwjgl/Sys".equals(className)) {
                return patchSys(classfileBuffer);
            }
            if ("org/lwjgl/opengl/Sync".equals(className)) {
                return patchSync(classfileBuffer);
            }
        } catch (Throwable t) {
            System.out.println("[A2-CANON] transform " + className + " failed: " + t);
            t.printStackTrace();
        }
        return null;
    }

    private static byte[] patchCek(byte[] classfileBuffer) {
        ClassReader cr = new ClassReader(classfileBuffer);
        ClassWriter cw = new ClassWriter(0);
        ClassVisitor cv = new ClassVisitor(Opcodes.ASM9, cw) {
            @Override
            public MethodVisitor visitMethod(int access, String name, String desc,
                                             String signature, String[] exceptions) {
                MethodVisitor mv = super.visitMethod(access, name, desc, signature, exceptions);
                if (!"a".equals(name) || !"(Ljava/io/File;Ljava/lang/String;)Z".equals(desc)) {
                    return mv;
                }
                System.out.println("[A2-CANON] patching cek.a(File,String)");
                return new MethodVisitor(Opcodes.ASM9, mv) {
                    @Override
                    public void visitMethodInsn(int opcode, String owner, String name2,
                                                String desc2, boolean isInterface) {
                        if (opcode == Opcodes.INVOKEVIRTUAL
                                && "java/io/File".equals(owner)
                                && "getCanonicalPath".equals(name2)
                                && "()Ljava/lang/String;".equals(desc2)) {
                            super.visitMethodInsn(opcode, owner, "getAbsolutePath",
                                                  desc2, isInterface);
                        } else {
                            super.visitMethodInsn(opcode, owner, name2, desc2, isInterface);
                        }
                    }
                };
            }
        };
        cr.accept(cv, 0);
        return cw.toByteArray();
    }

    private static byte[] patchSys(byte[] classfileBuffer) {
        ClassNode cn = new ClassNode();
        new ClassReader(classfileBuffer).accept(cn, 0);
        boolean found = false;
        for (MethodNode mn : cn.methods) {
            if ("getTime".equals(mn.name) && "()J".equals(mn.desc)) {
                InsnList il = new InsnList();
                il.add(new MethodInsnNode(Opcodes.INVOKESTATIC, "java/lang/System",
                                          "nanoTime", "()J", false));
                il.add(new LdcInsnNode(Long.valueOf(1000000L)));
                il.add(new InsnNode(Opcodes.LDIV));
                il.add(new InsnNode(Opcodes.LRETURN));
                replace(mn, il, 4);
                found = true;
                System.out.println("[A2-SYNC] patching Sys.getTime -> ms");
            }
        }
        if (!found) System.out.println("[A2-SYNC] Sys.getTime not found");
        ClassWriter cw = new ClassWriter(0);
        cn.accept(cw);
        return cw.toByteArray();
    }

    private static byte[] patchSync(byte[] classfileBuffer) {
        ClassNode cn = new ClassNode();
        new ClassReader(classfileBuffer).accept(cn, 0);
        boolean found = false;
        for (MethodNode mn : cn.methods) {
            if ("getTime".equals(mn.name) && "()J".equals(mn.desc)) {
                InsnList il = new InsnList();
                il.add(new MethodInsnNode(Opcodes.INVOKESTATIC, "java/lang/System",
                                          "nanoTime", "()J", false));
                il.add(new InsnNode(Opcodes.LRETURN));
                replace(mn, il, 2);
                found = true;
                System.out.println("[A2-SYNC] patching Sync.getTime -> System.nanoTime()");
            }
        }
        if (!found) System.out.println("[A2-SYNC] Sync.getTime not found");
        ClassWriter cw = new ClassWriter(0);
        cn.accept(cw);
        return cw.toByteArray();
    }

    private static void replace(MethodNode mn, InsnList il, int maxStack) {
        mn.instructions.clear();
        mn.tryCatchBlocks.clear();
        mn.localVariables = null;
        mn.visibleLocalVariableAnnotations = null;
        mn.invisibleLocalVariableAnnotations = null;
        mn.maxStack = maxStack;
        mn.maxLocals = 0;
        mn.instructions.add(il);
    }
}
