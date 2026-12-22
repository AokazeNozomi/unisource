package unisource.tachi

import kotlinx.serialization.json.JsonObject
import unisource.tachi.extensions.ArtifactVerifier
import unisource.tachi.host.HostInjekt
import unisource.tachi.host.HostSettings
import unisource.tachi.host.HostTransport
import unisource.tachi.host.PackageEnvironment
import java.io.File
import java.nio.file.Files

/**
 * Paths and helpers shared by the JVM tests. Every fixture archive is compiled
 * from raw Kotlin source (`src/fixtureExt`, `src/fixtureExtB`, `src/fixtureCommon`)
 * by Gradle before the test task runs, and signed on the fly with [TestSigning].
 * Tests never rely on checked-in binaries or contact external servers.
 */
object TestSupport {
    /** Throwaway test-key SHA-256 fingerprint for signed fixture JARs. */
    val FIXTURE_SIGNER: String get() = TestSigning.certificateSha256

    val fixtures: File = File(System.getProperty("tachi.fixtures") ?: error("tachi.fixtures not set"))
    val fixtureJars: File = File(System.getProperty("tachi.fixtureJars") ?: error("tachi.fixtureJars not set"))

    /** All Gradle-compiled raw-source fixture packages. */
    val ALL_FIXTURES: List<String> = listOf("a", "b", "multi", "busy", "webview", "legacy", "prefs", "cloudflare")

    fun fixtureJar(name: String): File = File(fixtureJars, "fixture-$name.jar")

    /** Returns a copy of Gradle-compiled `fixture-<name>.jar` signed with [TestSigning]. */
    fun signedFixtureJar(name: String): File {
        val out = File(tempDir("signed-$name"), "fixture-$name-signed.jar")
        TestSigning.resign(fixtureJar(name), out)
        return out
    }

    /** Verifies and stages a signed source-compiled fixture JAR the way `artifact.prepare` does. */
    fun stagedFixtureJar(name: String): File {
        val out = signedFixtureJar(name)
        ArtifactVerifier.verifyJar(out, setOf(FIXTURE_SIGNER))
        return out
    }

    fun tempDir(prefix: String): File = Files.createTempDirectory("tsr-$prefix").toFile()

    fun environment(
        packageId: String,
        transport: HostTransport = HostTransport.LIVE,
        settings: HostSettings = HostSettings.EMPTY,
    ): PackageEnvironment {
        HostInjekt.install()
        return PackageEnvironment(packageId, tempDir("state"), transport, "TestAgent/1.0", settings)
    }
}

/** A string field of a reply, or null when absent (test reading; the worker decodes with typed payloads). */
fun JsonObject.optStr(key: String): String? =
    (this[key] as? kotlinx.serialization.json.JsonPrimitive)?.takeIf { it.isString }?.content
