package unisource.tachi

import unisource.tachi.extensions.ApkConverter
import unisource.tachi.extensions.DeterministicDex2jar
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNotSame
import org.junit.jupiter.api.Test
import org.objectweb.asm.ClassReader
import org.objectweb.asm.ClassVisitor
import org.objectweb.asm.ClassWriter
import org.objectweb.asm.MethodVisitor
import org.objectweb.asm.Opcodes

/**
 * Verifies dex2jar class-loader isolation and deterministic insertion-ordered
 * collection bytecode rewriting using synthetically generated class bytecode
 * (no committed binary APK fixtures).
 */
class DeterministicConversionTest {
    @Test
    fun `each conversion gets its own dex2jar loader with insertion-ordered collections`() {
        val a = DeterministicDex2jar.newTranslator()
        val b = DeterministicDex2jar.newTranslator()
        assertNotSame(a.javaClass.classLoader, b.javaClass.classLoader, "no dex2jar static state carries over")
        assertNotSame(ApkConverter::class.java.classLoader, a.javaClass.classLoader)

        // A class that extends HashMap and builds HashSets, the shapes the rewrite must cover.
        val w = ClassWriter(ClassWriter.COMPUTE_MAXS)
        w.visit(Opcodes.V21, Opcodes.ACC_PUBLIC, "x/M", null, "java/util/HashMap", null)
        val mv: MethodVisitor = w.visitMethod(Opcodes.ACC_PUBLIC, "<init>", "()V", null, null)
        mv.visitCode()
        mv.visitVarInsn(Opcodes.ALOAD, 0)
        mv.visitMethodInsn(Opcodes.INVOKESPECIAL, "java/util/HashMap", "<init>", "()V", false)
        mv.visitTypeInsn(Opcodes.NEW, "java/util/HashSet")
        mv.visitInsn(Opcodes.DUP)
        mv.visitMethodInsn(Opcodes.INVOKESPECIAL, "java/util/HashSet", "<init>", "()V", false)
        mv.visitInsn(Opcodes.POP)
        mv.visitInsn(Opcodes.RETURN)
        mv.visitMaxs(0, 0)
        mv.visitEnd()
        w.visitEnd()
        val seen = ArrayList<String>()
        var superName: String? = null
        ClassReader(DeterministicDex2jar.rewrite(w.toByteArray())).accept(object : ClassVisitor(Opcodes.ASM9) {
            override fun visit(version: Int, access: Int, name: String, signature: String?, s: String?, interfaces: Array<out String>?) {
                superName = s
            }

            override fun visitMethod(access: Int, name: String, descriptor: String, signature: String?, exceptions: Array<out String>?) =
                object : MethodVisitor(Opcodes.ASM9) {
                    override fun visitTypeInsn(opcode: Int, type: String) {
                        seen += "new $type"
                    }

                    override fun visitMethodInsn(opcode: Int, owner: String, name: String, descriptor: String, isInterface: Boolean) {
                        seen += "$owner.$name"
                    }
                }
        }, 0)
        assertEquals("java/util/LinkedHashMap", superName)
        assertEquals(listOf("java/util/LinkedHashMap.<init>", "new java/util/LinkedHashSet", "java/util/LinkedHashSet.<init>"), seen)
    }
}
