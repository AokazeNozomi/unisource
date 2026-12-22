package unisource.tachi

import unisource.tachi.extensions.ArtifactException
import unisource.tachi.extensions.ArtifactVerifier
import unisource.tachi.extensions.Digests
import unisource.tachi.extensions.ExtensionLoader
import unisource.tachi.extensions.ExtensionManifest
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.assertThrows
import java.io.File
import java.io.RandomAccessFile
import java.util.zip.ZipEntry
import java.util.zip.ZipFile
import java.util.zip.ZipOutputStream

/**
 * Artifact verification and loading against raw-source fixture JARs compiled by
 * Gradle before tests run and signed on the fly by [TestSigning].
 */
class ArtifactPathTest {
    @Test
    fun `source-compiled fixture JARs verify against the test signer`() {
        for (name in TestSupport.ALL_FIXTURES) {
            val signed = TestSupport.signedFixtureJar(name)
            val v = ArtifactVerifier.verifyJar(signed, setOf(TestSupport.FIXTURE_SIGNER))
            assertEquals(TestSupport.FIXTURE_SIGNER, v.signerSha256)
        }
    }

    @Test
    fun `signed fixture JARs load manifest and sources cleanly`() {
        val staged = TestSupport.stagedFixtureJar("multi")
        val manifest = ExtensionManifest.read(staged)
        assertEquals("fixture.multi", manifest.packageName)
        assertEquals("1.6", manifest.libVersion)
        ZipFile(staged).use { zip ->
            assertNotNull(zip.getEntry("AndroidManifest.xml"))
        }
        val pkg = ExtensionLoader.load(staged, TestSupport.environment("fixture.multi"), Digests.sha256(staged))
        try {
            assertTrue(pkg.sources.size >= 2, "expected multi-source fixture")
        } finally {
            pkg.close()
        }
    }

    @Test
    fun `a tampered signed JAR is refused`() {
        val src = TestSupport.signedFixtureJar("a")
        flipByteInsideEntry(src, "AndroidManifest.xml")
        assertThrows<ArtifactException> { ArtifactVerifier.verifyJar(src, setOf(TestSupport.FIXTURE_SIGNER)) }
    }

    @Test
    fun `a signed JAR with one appended unsigned class is refused`() {
        val src = TestSupport.signedFixtureJar("a")
        val out = File(TestSupport.tempDir("append"), "appended.jar")
        ZipFile(src).use { zip ->
            ZipOutputStream(out.outputStream()).use { zos ->
                for (e in zip.entries()) {
                    zos.putNextEntry(ZipEntry(e.name))
                    zip.getInputStream(e).use { it.copyTo(zos) }
                    zos.closeEntry()
                }
                zos.putNextEntry(ZipEntry("fixture/Injected.class"))
                zos.write(byteArrayOf(0xCA.toByte(), 0xFE.toByte(), 0xBA.toByte(), 0xBE.toByte()))
                zos.closeEntry()
            }
        }
        val e = assertThrows<ArtifactException> { ArtifactVerifier.verifyJar(out, setOf(TestSupport.FIXTURE_SIGNER)) }
        assertTrue(e.message!!.contains("fixture/Injected.class"), e.message)
    }

    @Test
    fun `a JAR signed by an untrusted key is refused`() {
        val signed = TestSupport.signedFixtureJar("a")
        val v = ArtifactVerifier.verifyJar(signed, setOf(TestSigning.certificateSha256))
        assertEquals(TestSigning.certificateSha256, v.signerSha256)
        assertThrows<ArtifactException> { ArtifactVerifier.verifyJar(signed, setOf("ab".repeat(32))) }
    }

    @Test
    fun `no trusted signer means no admission`() {
        val signed = TestSupport.signedFixtureJar("a")
        assertThrows<ArtifactException> { ArtifactVerifier.verifyJar(signed, emptySet()) }
    }

    /** Flips one byte in the stored data of [entryName] without touching ZIP structure. */
    private fun flipByteInsideEntry(file: File, entryName: String) {
        val offset = ZipFile(file).use { zip ->
            val entry = zip.getEntry(entryName)!!
            localDataOffset(file, entry) + entry.compressedSize / 2
        }
        RandomAccessFile(file, "rw").use { raf ->
            raf.seek(offset)
            val b = raf.read()
            raf.seek(offset)
            raf.write(b xor 0xFF)
        }
    }

    private fun localDataOffset(file: File, entry: ZipEntry): Long {
        RandomAccessFile(file, "r").use { raf ->
            val len = raf.length()
            val name = entry.name.toByteArray()
            val buf = ByteArray(len.toInt())
            raf.readFully(buf)
            var i = 0
            while (i < buf.size - 30) {
                if (buf[i] == 0x50.toByte() && buf[i + 1] == 0x4b.toByte() && buf[i + 2] == 3.toByte() && buf[i + 3] == 4.toByte()) {
                    val nameLen = (buf[i + 26].toInt() and 0xff) or ((buf[i + 27].toInt() and 0xff) shl 8)
                    val extraLen = (buf[i + 28].toInt() and 0xff) or ((buf[i + 29].toInt() and 0xff) shl 8)
                    if (nameLen == name.size && buf.copyOfRange(i + 30, i + 30 + nameLen).contentEquals(name)) {
                        return (i + 30 + nameLen + extraLen).toLong()
                    }
                }
                i++
            }
            error("local header for ${entry.name} not found")
        }
    }
}
