package unisource.tachi

import kotlinx.serialization.json.jsonPrimitive
import unisource.tachi.extensions.Digests
import unisource.tachi.host.HostSettings
import unisource.tachi.host.InMemorySharedPreferences
import unisource.tachi.protocol.ArtifactBinding
import unisource.tachi.protocol.ArtifactPrepareRequest
import unisource.tachi.protocol.DisposeRequest
import unisource.tachi.protocol.ErrorCode
import unisource.tachi.protocol.ProtocolViolation
import unisource.tachi.protocol.SettingValue
import unisource.tachi.protocol.SettingsPayload
import unisource.tachi.protocol.SettingsUpdateRequest
import unisource.tachi.protocol.SourceSettingsScope
import unisource.tachi.protocol.StringList
import unisource.tachi.protocol.Wire
import unisource.tachi.protocol.WorkerError
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.assertThrows
import java.io.File

class ExtensionHostTest {
    @Test
    fun `artifact prepare stages verified source-compiled fixture JARs and the worker loads them`() {
        WorkerHarness().use { h ->
            for (name in listOf("a", "multi", "prefs")) {
                val input = TestSupport.signedFixtureJar(name)
                val (binding, staged) = h.prepare("fixture.$name", input, "jar", "1.6.1")
                val loaded = h.load("fixture.$name", staged, binding)
                assertTrue(loaded.sources.isNotEmpty(), "fixture.$name produced no sources")
                val caps = loaded.sources.first().capabilities
                assertEquals(listOf("tachi-1.6"), caps.apiFamilies)
            }
        }
    }

    @Test
    fun `prepare refuses a digest mismatch or untrusted signer and leaves no output behind`() {
        WorkerHarness().use { h ->
            val input = TestSupport.signedFixtureJar("a")
            val out = File(TestSupport.tempDir("refuse"), "out.jar")
            val e = assertThrows<WorkerError> {
                h.client.call(
                    "artifact.prepare",
                    "fixture.a",
                    Wire.encode(
                        ArtifactPrepareRequest(
                            artifact = ArtifactBinding("00".repeat(32), "jar", "1.6.1"),
                            inputPath = input.absolutePath,
                            outputPath = out.absolutePath,
                            trustedSigners = listOf(TestSupport.FIXTURE_SIGNER),
                        ),
                    ),
                )
            }
            assertEquals(ErrorCode.ARTIFACT_INCOMPATIBLE, e.code)
            assertFalse(out.exists())
            val e2 = assertThrows<WorkerError> { h.prepare("fixture.a", input, "jar", "1.6.1", listOf("ab".repeat(32))) }
            assertEquals(ErrorCode.ARTIFACT_INCOMPATIBLE, e2.code)
        }
    }

    @Test
    fun `prepare trusts only the request's signers - absent, empty or other signers are refused with no fallback`() {
        WorkerHarness().use { h ->
            val input = TestSupport.signedFixtureJar("a")
            for (signers in listOf(null, emptyList(), listOf("ab".repeat(32)))) {
                val out = File(TestSupport.tempDir("trust"), "out.jar")
                val e = assertThrows<WorkerError>("jar with $signers") {
                    h.client.call("artifact.prepare", "fixture.a", Wire.encode(h.prepareRequest(input, "jar", "1.6.1", out, signers)))
                }
                assertEquals(ErrorCode.ARTIFACT_INCOMPATIBLE, e.code, "jar with $signers")
                assertFalse(out.exists())
            }
            // The same artifact passes with the pinned signer, in upper case or not.
            h.prepare("fixture.a", input, "jar", "1.6.1", listOf(TestSupport.FIXTURE_SIGNER.uppercase()))
        }
    }

    @Test
    fun `package load re-verifies the staged digest`() {
        WorkerHarness().use { h ->
            val staged = File(TestSupport.fixtureJars, "fixture-a.jar")
            val e = assertThrows<WorkerError> { h.load("fixture.a", staged, ArtifactBinding("ab".repeat(32), "jar", "1")) }
            assertEquals(ErrorCode.ARTIFACT_INCOMPATIBLE, e.code)
            val e2 = assertThrows<WorkerError> { h.load("fixture.a", staged, ArtifactBinding(Digests.sha256(staged), "apk", "1")) }
            assertEquals(ErrorCode.ARTIFACT_INCOMPATIBLE, e2.code)
        }
    }

    @Test
    fun `an extensions-lib 1_5 source runs through the legacy Rx adapter`() {
        val site = unisource.tachi.host.replay.LoopbackTransport { _, url, _, _ ->
            val body = if (url.encodedPath == "/search") "/l/1|Legacy hit" else "Legacy Title"
            mockwebserver3.MockResponse.Builder().code(200).body(body).build()
        }
        WorkerHarness(site).use { h ->
            val pkg = h.loadFixture("legacy")
            assertEquals(listOf("tachi-1.5"), pkg.sources.first().capabilities.apiFamilies)
            val hit = h.hits(h.search(pkg, "x")).single()
            val details = h.details(pkg, hit)
            assertEquals("Legacy Title", details.metadata.title)
            assertEquals("Chapter 1", details.chapters[0].title)
        }
    }

    @Test
    fun `unsupported APIs, the missing JS engine and a missing artifact package are distinct errors`() {
        WorkerHarness().use { h ->
            val pkg = h.loadFixture("busy")
            val unsupported = assertThrows<WorkerError> { h.search(pkg, "unsupported") }
            assertEquals(ErrorCode.CAPABILITY_UNAVAILABLE, unsupported.code)
            assertEquals("host.api:Context.getCacheDir", unsupported.operation)
            val js = assertThrows<WorkerError> { h.search(pkg, "js") }
            assertEquals(ErrorCode.CAPABILITY_UNAVAILABLE, js.code)
            assertTrue(js.operation!!.startsWith("host.api:eu.kanade.tachiyomi.network.JavaScriptEngine"), js.operation)
            val mismatch = assertThrows<WorkerError> { h.load("fixture.other", File(TestSupport.fixtureJars, "fixture-busy.jar")) }
            assertEquals(ErrorCode.ARTIFACT_INCOMPATIBLE, mismatch.code)
        }
    }

    @Test
    fun `search-produced fields survive details, which also rehydrates from the durable ref alone`() {
        WorkerHarness(FakeSite().transport()).use { h ->
            val pkg = h.loadFixture("multi")
            val hit = h.hits(h.search(pkg, "q"))[0]
            assertEquals("A, B", hit.ref.contextObject()["genre"]!!.jsonPrimitive.content)
            for (useHandle in listOf(true, false)) {
                val meta = h.details(pkg, hit, useHandle).metadata
                assertEquals("One:q", meta.title)
                assertEquals(listOf("A", "B"), meta.tags, "genre kept from search")
                assertEquals("details of /m/One", meta.description)
            }
        }
    }

    @Test
    fun `a seeded password never reaches disk`() {
        val secret = "hunter2-" + System.nanoTime()
        val site = FakeSite()
        val root = TestSupport.tempDir("secret")
        WorkerHarness(site.transport(), stateRoot = root).use { h ->
            val pkg = h.loadFixture("a", settings = h.settings(values = mapOf("lang" to "en"), secrets = mapOf("password" to secret)))
            h.search(pkg, "x")
            h.client.call("package.unload", pkg.packageId)
            assertTrue(root.walkTopDown().filter { it.isFile }.none { it.readBytes().toString(Charsets.ISO_8859_1).contains(secret) })
        }
        val tmp = File(System.getProperty("java.io.tmpdir"))
        val recent = tmp.walkTopDown().maxDepth(3).filter { it.isFile && it.lastModified() > System.currentTimeMillis() - 120_000 && it.length() < 4_000_000 }
        assertTrue(recent.none { runCatching { it.readBytes().toString(Charsets.ISO_8859_1).contains(secret) }.getOrDefault(false) }, "secret found in a temp file")
    }

    @Test
    fun `settings snapshots seed per-store preferences with typed values`() {
        val settings = HostSettings(
            mapOf("lang" to "en", "count" to 3L, "nsfw" to false),
            mapOf("token" to "t"),
            "r",
            sources = mapOf("1" to HostSettings.SourceScope(mapOf("lang" to "fr"), mapOf("token" to "one"))),
        )
        val one = InMemorySharedPreferences(settings.seedFor("source_1"))
        val two = InMemorySharedPreferences(settings.seedFor("source_2"))
        val other = InMemorySharedPreferences(settings.seedFor("1"))
        assertEquals("fr", one.getString("lang", null))
        assertEquals("one", one.getString("token", null))
        assertEquals("en", two.getString("lang", null))
        assertEquals("en", other.getString("lang", null), "a scope seeds only its source_<id> store")
        assertEquals(3, one.getInt("count", 0))
        assertEquals(3L, one.getLong("count", 0))
        assertFalse(one.getBoolean("nsfw", true))
        assertEquals("t", two.getString("token", null))
        assertThrows<ClassCastException> { one.getBoolean("lang", false) }
    }

    @Test
    fun `settings payloads decode string sets and source scopes, and slash keys are plain keys`() {
        val raw = Wire.encode(
            SettingsPayload(
                values = mapOf(
                    "tags" to SettingValue(stringList = StringList(listOf("b", "a", "b"))),
                    "source_1/lang" to SettingValue(stringVal = "literal"),
                    "lang" to SettingValue(stringVal = "en"),
                ),
                secrets = emptyMap(),
                sources = mapOf(
                    "1" to SourceSettingsScope(
                        values = mapOf("tags" to SettingValue(stringList = StringList(listOf("z")))),
                        secrets = mapOf("password" to "p"),
                    ),
                    "2" to SourceSettingsScope(),
                ),
                revision = "r",
            ),
        )
        val decoded = Wire.decode<SettingsPayload>(raw).toHostSettings()
        val one = InMemorySharedPreferences(decoded.seedFor("source_1"))
        val two = InMemorySharedPreferences(decoded.seedFor("source_2"))
        assertEquals(setOf("z"), one.getStringSet("tags", null))
        assertEquals("p", one.getString("password", null))
        assertEquals(listOf("a", "b"), two.getStringSet("tags", null)!!.toList())
        assertEquals(null, two.getString("password", null))
        assertEquals("en", one.getString("lang", null), "the retired storeName/key convention no longer scopes")
        assertEquals("literal", two.getString("source_1/lang", null))
        assertThrows<ClassCastException> { two.getString("tags", null) }
        assertThrows<ProtocolViolation> {
            SettingsPayload(values = mapOf("k" to SettingValue()), revision = "r").toHostSettings()
        }
    }

    @Test
    fun `package load and settings update seed each source_id store from its effective settings, string sets included`() {
        WorkerHarness().use { h ->
            fun titles(pkg: WorkerHarness.Loaded) = listOf("101", "102").map { h.hits(h.search(pkg, "q", sourceId = it))[0].title }
            val pkg = h.loadFixture("prefs", settings = h.settings(
                values = mapOf("lang" to "en", "tags" to listOf("b", "a")),
                sources = mapOf("102" to (mapOf<String, Any>("lang" to "ja", "tags" to listOf("z")) to mapOf("password" to "pw"))),
            ))
            assertEquals(listOf("lang=en;tags=a,b;password=unset", "lang=ja;tags=z;password=set"), titles(pkg))
            h.client.call(
                "settings.update",
                pkg.packageId,
                Wire.encode(
                    SettingsUpdateRequest(
                        settings = h.settings(
                            values = mapOf("lang" to "fr"),
                            sources = mapOf("101" to (mapOf<String, Any>("tags" to listOf("c")) to emptyMap())),
                            revision = "rev-2",
                        ),
                    ),
                ),
            )
            assertEquals(listOf("lang=fr;tags=c;password=unset", "lang=fr;tags=;password=unset"), titles(pkg.copy(revision = "rev-2")))
        }
    }

    @Test
    fun `settings update replaces the snapshot, stales old refs, and dispose and unload release state`() {
        WorkerHarness(FakeSite().transport()).use { h ->
            val pkg = h.loadFixture("a")
            val hit = h.hits(h.search(pkg, "setpref:one"))[0]
            assertTrue(h.hits(h.search(pkg, "x"))[0].title.contains("[a/one]"))
            val sourceId = pkg.sources.first().sourceId
            h.client.call(
                "settings.update",
                pkg.packageId,
                Wire.encode(
                    SettingsUpdateRequest(
                        settings = h.settings(
                            sources = mapOf(sourceId to (mapOf<String, Any>("mark" to "seeded") to emptyMap())),
                            revision = "rev-2",
                        ),
                    ),
                ),
            )
            val updated = pkg.copy(revision = "rev-2")
            assertTrue(h.hits(h.search(updated, "x"))[0].title.contains("[a/seeded]"), "snapshot replaced extension writes")
            assertEquals(ErrorCode.STALE_REFERENCE, assertThrows<WorkerError> { h.details(updated, hit) }.code, "ref confirmed under rev-1")

            val fresh = h.hits(h.search(updated, "y"))[0]
            h.client.call(
                "dispose",
                pkg.packageId,
                Wire.encode(DisposeRequest(source = h.identity(updated), handles = listOf(fresh.handle!!), hasHandles = true)),
            )
            assertEquals(ErrorCode.STALE_REFERENCE, assertThrows<WorkerError> { h.details(updated, fresh) }.code, "disposed handle")
            assertEquals("Details /m/1", h.details(updated, fresh, useHandle = false).metadata.title, "durable ref survives dispose")

            h.client.call("package.unload", pkg.packageId)
            assertEquals(ErrorCode.RUNTIME_UNAVAILABLE, assertThrows<WorkerError> { h.search(updated, "z") }.code)
        }
    }

    @Test
    fun `a package that has run operations releases its class loader on unload`() {
        val site = FakeSite()
        val transport = site.transport()
        val ref = runAndClose(transport)
        val deadline = System.nanoTime() + java.util.concurrent.TimeUnit.SECONDS.toNanos(20)
        while (ref.get() != null && System.nanoTime() < deadline) {
            System.gc()
            Thread.sleep(100)
        }
        transport.close()
        assertEquals(null, ref.get(), "class loader still reachable after search and details")
    }

    private fun runAndClose(transport: unisource.tachi.host.HostTransport): java.lang.ref.WeakReference<ClassLoader> {
        val env = unisource.tachi.host.PackageEnvironment("fixture.a", TestSupport.tempDir("unload"), transport, "UA", HostSettings.EMPTY)
        unisource.tachi.host.HostInjekt.install()
        val pkg = unisource.tachi.host.PackageScope.bind(env) { File(TestSupport.fixtureJars, "fixture-a.jar").let { unisource.tachi.extensions.ExtensionLoader.load(it, env, unisource.tachi.extensions.Digests.sha256(it)) } }
        val source = pkg.sources.single() as eu.kanade.tachiyomi.source.CatalogueSource
        kotlinx.coroutines.runBlocking {
            unisource.tachi.host.PackageScope.bind(env) {
                val page = source.getSearchManga(1, "q", source.getFilterList())
                source.getMangaUpdate(page.mangas.first(), emptyList(), true, true)
            }
        }
        val ref = java.lang.ref.WeakReference<ClassLoader>(pkg.loader)
        pkg.close()
        return ref
    }

    @Test
    fun `an unsupported extension API version is unsupported-api`() {
        val src = File(TestSupport.fixtureJars, "fixture-busy.jar")
        val out = File(TestSupport.tempDir("lib13"), "lib13.jar")
        rewriteJar(src, out) { name, bytes ->
            if (name == "AndroidManifest.xml") String(bytes).replace("android:value=\"1.6\"", "android:value=\"1.3\"").toByteArray() else bytes
        }
        WorkerHarness().use { h ->
            assertEquals(ErrorCode.UNSUPPORTED_API, assertThrows<WorkerError> { h.load("fixture.busy", out) }.code)
        }
    }

    @Test
    fun `a missing host class is named, at load and during an operation`() {
        // A factory whose constructor touches android.graphics.Canvas, which the host does not supply.
        val cw = org.objectweb.asm.ClassWriter(org.objectweb.asm.ClassWriter.COMPUTE_FRAMES or org.objectweb.asm.ClassWriter.COMPUTE_MAXS)
        cw.visit(org.objectweb.asm.Opcodes.V17, org.objectweb.asm.Opcodes.ACC_PUBLIC, "fixture/missing/Factory", null, "java/lang/Object", arrayOf("eu/kanade/tachiyomi/source/SourceFactory"))
        cw.visitMethod(org.objectweb.asm.Opcodes.ACC_PUBLIC, "<init>", "()V", null, null).apply {
            visitCode()
            visitVarInsn(org.objectweb.asm.Opcodes.ALOAD, 0)
            visitMethodInsn(org.objectweb.asm.Opcodes.INVOKESPECIAL, "java/lang/Object", "<init>", "()V", false)
            visitTypeInsn(org.objectweb.asm.Opcodes.NEW, "android/graphics/Canvas")
            visitInsn(org.objectweb.asm.Opcodes.POP)
            visitInsn(org.objectweb.asm.Opcodes.RETURN)
            visitMaxs(0, 0)
            visitEnd()
        }
        cw.visitEnd()
        val src = File(TestSupport.fixtureJars, "fixture-busy.jar")
        val out = File(TestSupport.tempDir("missing"), "missing.jar")
        rewriteJar(src, out, extra = mapOf("fixture/missing/Factory.class" to cw.toByteArray())) { name, bytes ->
            if (name == "AndroidManifest.xml") String(bytes).replace("fixture.busy.Factory", "fixture.missing.Factory").toByteArray() else bytes
        }
        WorkerHarness().use { h ->
            val e = assertThrows<WorkerError> { h.load("fixture.busy", out) }
            assertEquals(ErrorCode.ARTIFACT_INCOMPATIBLE, e.code)
            assertTrue(e.message!!.contains("android.graphics.Canvas"), e.message)
        }
        val during = unisource.tachi.protocol.Worker.mapError(java.io.IOException("wrapped", NoClassDefFoundError("android/graphics/Canvas")), null)
        assertEquals(ErrorCode.CAPABILITY_UNAVAILABLE, during.code)
        assertEquals("host.class:android.graphics.Canvas", during.operation)
    }

    private fun rewriteJar(src: File, out: File, extra: Map<String, ByteArray> = emptyMap(), edit: (String, ByteArray) -> ByteArray) {
        java.util.zip.ZipFile(src).use { zip ->
            java.util.zip.ZipOutputStream(out.outputStream()).use { zos ->
                for (e in zip.entries()) {
                    zos.putNextEntry(java.util.zip.ZipEntry(e.name))
                    zos.write(edit(e.name, zip.getInputStream(e).use { it.readBytes() }))
                    zos.closeEntry()
                }
                for ((name, bytes) in extra) {
                    zos.putNextEntry(java.util.zip.ZipEntry(name))
                    zos.write(bytes)
                    zos.closeEntry()
                }
            }
        }
    }
}
