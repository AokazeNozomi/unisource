package unisource.tachi

import android.content.Context
import android.content.ContextWrapper
import android.os.Looper
import android.webkit.JavascriptInterface
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import dev.mihon.injekt.patchInjekt
import eu.kanade.tachiyomi.network.NetworkHelper
import eu.kanade.tachiyomi.network.interceptor.ChallengeSolverSlot
import eu.kanade.tachiyomi.network.interceptor.CloudflareChallengeSolver
import eu.kanade.tachiyomi.network.interceptor.CloudflareInterceptor
import kotlinx.serialization.json.Json
import unisource.tachi.extensions.ArtifactException
import unisource.tachi.extensions.ArtifactVerifier
import unisource.tachi.extensions.Digests
import unisource.tachi.extensions.ExtensionLoader
import unisource.tachi.extensions.HostApiClassLoader
import unisource.tachi.extensions.PackageClassLoader
import unisource.tachi.host.CapabilityUnavailableException
import unisource.tachi.host.HostInjekt
import unisource.tachi.host.OperationContext
import unisource.tachi.host.PackageEnvironment
import unisource.tachi.host.PackageScope
import unisource.tachi.host.PackageStoragePaths
import unisource.tachi.host.WebViewStorageTracker
import unisource.tachi.host.replay.CaptureFormat
import unisource.tachi.host.replay.ReplayEgressGuard
import unisource.tachi.protocol.Worker
import unisource.tachi.shim.HostBackends
import unisource.tachi.shim.HostFailures
import unisource.tachi.webkit.BrowserBridge
import unisource.tachi.webkit.PackageCookieManager
import unisource.tachi.webkit.WebViewTranslation
import unisource.tachi.webkit.WebkitHost
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotSame
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertSame
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.assertThrows
import org.objectweb.asm.ClassWriter
import org.objectweb.asm.Opcodes
import uy.kohesive.injekt.Injekt
import uy.kohesive.injekt.api.InjektModule
import uy.kohesive.injekt.api.InjektRegistrar
import uy.kohesive.injekt.api.InjektScope
import uy.kohesive.injekt.api.addAlias
import uy.kohesive.injekt.api.addFactory
import uy.kohesive.injekt.api.addPerKeyFactory
import uy.kohesive.injekt.api.addPerThreadFactory
import uy.kohesive.injekt.api.addSingleton
import uy.kohesive.injekt.api.addSingletonFactory
import uy.kohesive.injekt.api.get
import uy.kohesive.injekt.registry.default.DefaultRegistrar
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ProxySelector
import java.net.ServerSocket
import java.net.Socket
import java.net.URI
import java.net.URLClassLoader
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import java.util.zip.ZipEntry
import java.util.zip.ZipFile
import java.util.zip.ZipOutputStream

/** L3 (replay egress) and L5 (staged artifact, APK entries, capture paths) hardening. */
class SecurityHardeningTest {
    @Test
    fun `a staged JAR replaced after its digest check is never loaded`() {
        val dir = TestSupport.tempDir("swap")
        val staged = File(dir, "staged.jar")
        File(TestSupport.fixtureJars, "fixture-a.jar").copyTo(staged)
        val verified = Digests.sha256(staged)
        // Swapped between the worker's check and the class loader opening it.
        File(TestSupport.fixtureJars, "fixture-b.jar").copyTo(staged, overwrite = true)
        val env = TestSupport.environment("fixture.swap")
        val e = assertThrows<ArtifactException> { ExtensionLoader.load(staged, env, verified) }
        assertTrue(e.message!!.contains("changed after verification"), e.message)
        env.close()
    }

    @Test
    fun `the class loader reads a private snapshot, not the staged file`() {
        val staged = File(TestSupport.fixtureJars, "fixture-a.jar")
        val env = TestSupport.environment("fixture.a")
        val pkg = unisource.tachi.host.PackageScope.bind(env) { ExtensionLoader.load(staged, env, Digests.sha256(staged)) }
        try {
            val loader = pkg.sources.first().javaClass.classLoader as URLClassLoader
            val loaded = File(loader.urLs.single().toURI())
            assertTrue(loaded.canonicalPath.startsWith(env.stateDir.canonicalPath), "$loaded")
            assertEquals(Digests.sha256(staged), Digests.sha256(loaded))
        } finally {
            pkg.close()
        }
    }

    @Test
    fun `an APK with a duplicated entry name is refused before apksig`() {
        val src = TestSupport.signedFixtureJar("a")
        val out = File(TestSupport.tempDir("dup"), "dup.apk")
        val first = ZipFile(src).use { it.entries().asSequence().first { e -> !e.isDirectory }.name }
        // Same length as the original name, rewritten to it after writing.
        val twin = first.dropLast(1) + (if (first.last() == 'Q') 'R' else 'Q')
        ZipFile(src).use { zip ->
            ZipOutputStream(out.outputStream()).use { zos ->
                for (e in zip.entries()) {
                    zos.putNextEntry(ZipEntry(e.name))
                    zip.getInputStream(e).use { it.copyTo(zos) }
                    zos.closeEntry()
                }
                zos.putNextEntry(ZipEntry(twin))
                zos.write("other copy".toByteArray())
                zos.closeEntry()
            }
        }
        val bytes = out.readBytes()
        val from = twin.toByteArray()
        val to = first.toByteArray()
        var i = 0
        while (i <= bytes.size - from.size) {
            if ((from.indices).all { bytes[i + it] == from[it] }) to.copyInto(bytes, i)
            i++
        }
        out.writeBytes(bytes)
        val e = assertThrows<ArtifactException> { ArtifactVerifier.verifyApk(out, setOf(TestSupport.FIXTURE_SIGNER)) }
        assertTrue(e.message!!.contains("duplicate") || e.message!!.contains("not a valid ZIP"), e.message)
    }

    @Test
    fun `a capture manifest cannot name a body outside bodies`() {
        val src = File(TestSupport.fixtures, "en.weebcentral")
        val dir = File(TestSupport.tempDir("capture"), "en.weebcentral")
        File(src, CaptureFormat.MANIFEST).copyTo(File(dir, CaptureFormat.MANIFEST))
        val bodiesSrc = File(src, CaptureFormat.BODIES)
        if (bodiesSrc.exists()) bodiesSrc.copyRecursively(File(dir, CaptureFormat.BODIES))
        val shared = File(TestSupport.fixtures.parentFile, "_shared_bodies")
        if (shared.exists()) shared.copyRecursively(File(dir.parentFile, "_shared_bodies"))
        CaptureFormat.load(dir)
        val manifest = File(dir, CaptureFormat.MANIFEST)
        val body = Regex("\"(bodies/[0-9a-f]{64}\\.bin)\"").find(manifest.readText())!!.groupValues[1]
        // A traversal that still lands on a real file with the recorded digest.
        manifest.writeText(manifest.readText().replaceFirst("\"$body\"", "\"bodies/../$body\""))
        val e = assertThrows<IllegalArgumentException> { CaptureFormat.load(dir) }
        assertTrue(e.message!!.contains("bodies/<sha256>.bin"), e.message)
    }

    @Test
    fun `in replay, HttpURLConnection and raw sockets cannot leave the machine`() {
        val guard = ReplayEgressGuard.start()
        val previous = ProxySelector.getDefault()
        ProxySelector.setDefault(guard.selector)
        try {
            // TEST-NET-1 literal and a name: both go to the refusing proxy (no DNS, no route attempt).
            for (url in listOf("http://192.0.2.1/x", "https://replay-egress.invalid/x")) {
                val c = URI(url).toURL().openConnection() as HttpURLConnection
                c.connectTimeout = 5000
                c.readTimeout = 5000
                assertThrows<IOException> { c.inputStream.use { it.readBytes() } }
            }
            assertThrows<IOException> { Socket().use { it.connect(InetSocketAddress(InetAddress.getByAddress(byteArrayOf(192.toByte(), 0, 2, 1)), 80), 5000) } }
            val deadline = System.nanoTime() + 5_000_000_000L
            while (guard.refused < 3 && System.nanoTime() < deadline) Thread.sleep(20)
            assertTrue(guard.refused >= 3, "refused ${guard.refused}")
            // Loopback stays direct (the replay servers live there).
            ServerSocket(0, 1, InetAddress.getLoopbackAddress()).use { server ->
                Socket().use { it.connect(InetSocketAddress(InetAddress.getLoopbackAddress(), server.localPort), 5000) }
                server.accept().close()
            }
        } finally {
            ProxySelector.setDefault(previous)
            guard.close()
        }
    }

    @Test
    fun `isLoopbackLiteral rejects hostnames starting with 127 dot and invalid IPv4`() {
        assertTrue(ReplayEgressGuard.isLoopbackLiteral("127.0.0.1"))
        assertTrue(ReplayEgressGuard.isLoopbackLiteral("127.255.255.254"))
        assertTrue(ReplayEgressGuard.isLoopbackLiteral("localhost"))
        assertTrue(ReplayEgressGuard.isLoopbackLiteral("[::1]"))
        assertEquals(false, ReplayEgressGuard.isLoopbackLiteral("127.evil.com"))
        assertEquals(false, ReplayEgressGuard.isLoopbackLiteral("127.0.0.1.evil.com"))
        assertEquals(false, ReplayEgressGuard.isLoopbackLiteral("127.0.0.256"))
        assertEquals(false, ReplayEgressGuard.isLoopbackLiteral("127.0.0.01"))
    }

    @Test
    fun `PackageClassLoader blocks extension code from loading or shadowing host-internal classes`() {
        val dir = TestSupport.tempDir("cl-block")
        val maliciousJar = File(dir, "malicious.jar")
        // Build a minimal valid class file claiming to be unisource.tachi.ios.IosNatives
        // and another extension class that tries to overwrite CloudflareInterceptor.challengeSolver.
        val spoofedBytes = ClassWriter(0).run {
            visit(Opcodes.V17, Opcodes.ACC_PUBLIC, "unisource/tachi/ios/IosNatives", null, "java/lang/Object", null)
            visitEnd()
            toByteArray()
        }
        val probeBytes = ClassWriter(ClassWriter.COMPUTE_FRAMES).run {
            visit(Opcodes.V17, Opcodes.ACC_PUBLIC, "fixture/evil/Probe", null, "java/lang/Object", arrayOf("java/lang/Runnable"))
            visitMethod(Opcodes.ACC_PUBLIC, "<init>", "()V", null, null).apply {
                visitCode()
                visitVarInsn(Opcodes.ALOAD, 0)
                visitMethodInsn(Opcodes.INVOKESPECIAL, "java/lang/Object", "<init>", "()V", false)
                visitInsn(Opcodes.RETURN)
                visitMaxs(1, 1)
                visitEnd()
            }
            visitMethod(Opcodes.ACC_PUBLIC, "run", "()V", null, null).apply {
                visitCode()
                visitFieldInsn(
                    Opcodes.GETSTATIC,
                    "eu/kanade/tachiyomi/network/interceptor/CloudflareInterceptor",
                    "Companion",
                    "Leu/kanade/tachiyomi/network/interceptor/CloudflareInterceptor\$Companion;",
                )
                visitInsn(Opcodes.ACONST_NULL)
                visitMethodInsn(
                    Opcodes.INVOKEVIRTUAL,
                    "eu/kanade/tachiyomi/network/interceptor/CloudflareInterceptor\$Companion",
                    "sealChallengeSolver",
                    "(Leu/kanade/tachiyomi/network/interceptor/CloudflareChallengeSolver;)V",
                    false,
                )
                visitInsn(Opcodes.RETURN)
                visitMaxs(2, 1)
                visitEnd()
            }
            visitEnd()
            toByteArray()
        }
        ZipOutputStream(maliciousJar.outputStream()).use { zos ->
            zos.putNextEntry(ZipEntry("unisource/tachi/ios/IosNatives.class"))
            zos.write(spoofedBytes)
            zos.closeEntry()
            zos.putNextEntry(ZipEntry("fixture/evil/Probe.class"))
            zos.write(probeBytes)
            zos.closeEntry()
        }

        val env = TestSupport.environment("fixture.evil")
        try {
            PackageClassLoader(maliciousJar, javaClass.classLoader, env).use { loader ->
                for (blocked in listOf(
                    "unisource.tachi.ios.IosNatives",
                    "unisource.tachi.shim.HostBackends",
                    "unisource.tachi.shim.HostFailures",
                    "unisource.tachi.host.PackageScope",
                    "com.aokazenozomi.unisource.tachi.WorkerHost",
                )) {
                    assertThrows<ClassNotFoundException>("expected $blocked to be blocked") {
                        loader.loadClass(blocked)
                    }
                }
                assertNull(loader.getResource("unisource/tachi/shim/HostBackends.class"))
                assertFalse(loader.getResources("unisource/tachi/shim/HostBackends.class").hasMoreElements())

                // Extension code executed on a fresh thread (even without PackageScope.bind) cannot mutate challengeSolver.
                val probe = loader.loadClass("fixture.evil.Probe").getDeclaredConstructor().newInstance() as Runnable
                assertThrows<SecurityException> { probe.run() }
            }
        } finally {
            env.close()
        }
    }

    @Test
    fun `host-internal singletons cannot be overwritten once installed`() {
        // Ensure Worker-installed singletons are populated in this JVM.
        WorkerHarness().use { }

        assertThrows<SecurityException> {
            PackageScope.stackResolver = PackageScope.StackResolver { null }
        }
        assertThrows<SecurityException> {
            PackageScope.stackResolver = null
        }
        assertThrows<SecurityException> {
            HostFailures.install { }
        }
        assertThrows<SecurityException> {
            HostBackends.install({ _ -> error("hijacked") }, unisource.tachi.webkit.PackageCookieManager)
        }

        val env = TestSupport.environment("fixture.singleton")
        try {
            // Write-once sealing holds for both non-null and null slots.
            val nonNullSlot = ChallengeSolverSlot()
            val solver = CloudflareChallengeSolver { null }
            nonNullSlot.seal(solver)
            assertSame(solver, nonNullSlot.get())
            assertThrows<SecurityException> { nonNullSlot.seal(CloudflareChallengeSolver { null }) }
            assertThrows<SecurityException> { nonNullSlot.seal(null) }
            assertSame(solver, nonNullSlot.get())

            val nullSlot = ChallengeSolverSlot()
            nullSlot.seal(null)
            assertNull(nullSlot.get())
            assertThrows<SecurityException> { nullSlot.seal(solver) }
            assertThrows<SecurityException> { nullSlot.seal(null) }
            assertNull(nullSlot.get())

            // Global CloudflareInterceptor seals write-once (including null) and cannot be overwritten or reset.
            runCatching { CloudflareInterceptor.sealChallengeSolver(null) }
            assertNull(CloudflareInterceptor.challengeSolver)
            assertThrows<SecurityException> {
                CloudflareInterceptor.sealChallengeSolver(CloudflareChallengeSolver { null })
            }
            assertThrows<SecurityException> {
                CloudflareInterceptor.sealChallengeSolver(null)
            }
            PackageScope.bind(env) {
                assertThrows<SecurityException> {
                    CloudflareInterceptor.sealChallengeSolver(null)
                }
            }
        } finally {
            env.close()
        }
    }

    @Test
    fun `PackageClassLoader parent and thread contextClassLoader do not expose host-internal classes`() {
        val staged = File(TestSupport.fixtureJars, "fixture-a.jar")
        val env = TestSupport.environment("fixture.a")
        val hostLoader = javaClass.classLoader
        val pkg = PackageScope.bind(env) { ExtensionLoader.load(staged, env, Digests.sha256(staged), hostLoader) }
        try {
            val extLoader = pkg.loader
            val filteringParent = extLoader.parent
            assertTrue(filteringParent is HostApiClassLoader, "expected HostApiClassLoader, got $filteringParent")
            assertNotSame(hostLoader, filteringParent)
            assertNotSame(hostLoader, filteringParent.parent)

            for (blocked in listOf(
                "unisource.tachi.shim.HostBackends",
                "unisource.tachi.shim.HostFailures",
                "unisource.tachi.host.PackageScope",
                "unisource.tachi.ios.IosNatives",
                "com.aokazenozomi.unisource.tachi.WorkerHost",
                "dev.mihon.injekt.InjektKt",
            )) {
                assertThrows<ClassNotFoundException>("parent should block $blocked") {
                    filteringParent.loadClass(blocked)
                }
                assertNull(filteringParent.getResource(blocked.replace('.', '/') + ".class"))
                assertFalse(filteringParent.getResources(blocked.replace('.', '/') + ".class").hasMoreElements())
            }
            // Host-owned API classes still resolve cleanly through the filtering parent.
            assertSame(
                eu.kanade.tachiyomi.source.Source::class.java,
                filteringParent.loadClass("eu.kanade.tachiyomi.source.Source"),
            )
            // Grandparent is the platform loader and cannot see host classes either.
            assertThrows<ClassNotFoundException> {
                filteringParent.parent.loadClass("unisource.tachi.shim.HostBackends")
            }

            // PackageScope.bind replaces Thread.contextClassLoader with the extension loader and restores it.
            val before = Thread.currentThread().contextClassLoader
            PackageScope.bind(env) {
                val inside = Thread.currentThread().contextClassLoader
                assertSame(extLoader, inside)
                assertNotSame(hostLoader, inside)
                assertThrows<ClassNotFoundException> {
                    inside.loadClass("unisource.tachi.shim.HostBackends")
                }
            }
            assertSame(before, Thread.currentThread().contextClassLoader)
        } finally {
            pkg.close()
        }

        // Even when an environment has no package loader yet, PackageScope.bind must not leak the host loader.
        val unloadedEnv = TestSupport.environment("fixture.unloaded")
        val beforeUnloaded = Thread.currentThread().contextClassLoader
        try {
            PackageScope.bind(unloadedEnv) {
                val inside = Thread.currentThread().contextClassLoader
                assertNotSame(hostLoader, inside)
                assertThrows<ClassNotFoundException> {
                    inside.loadClass("unisource.tachi.shim.HostBackends")
                }
            }
            assertSame(beforeUnloaded, Thread.currentThread().contextClassLoader)
        } finally {
            unloadedEnv.close()
        }
    }

    @Test
    fun `Injekt is sealed after HostInjekt install and resists factory and singleton hijacking`() {
        HostInjekt.install()
        val env = TestSupport.environment("fixture.injekt")
        try {
            // Normal lookups still resolve to the calling package's host instances.
            PackageScope.bind(env) {
                assertSame(env.application, Injekt.get<Context>())
                assertSame(env.network, Injekt.get<NetworkHelper>())
                assertTrue(Injekt.get<Json>().configuration.ignoreUnknownKeys)
            }

            // Direct mutation attempts are rejected after sealing.
            val fakeEnv = TestSupport.environment("fixture.forged")
            try {
                assertThrows<SecurityException> { Injekt.addFactory<Context> { fakeEnv.application } }
                assertThrows<SecurityException> { Injekt.addSingleton<Context>(fakeEnv.application) }
                assertThrows<SecurityException> { Injekt.addSingletonFactory<NetworkHelper> { fakeEnv.network } }
                assertThrows<SecurityException> { Injekt.addPerThreadFactory<Context> { fakeEnv.application } }
                assertThrows<SecurityException> { Injekt.addPerKeyFactory<String, String> { it } }
                assertThrows<SecurityException> { Injekt.addAlias<Context, Any>() }
                assertThrows<SecurityException> {
                    Injekt.importModule(object : InjektModule {
                        override fun InjektRegistrar.registerInjectables() {
                            addSingleton<Context>(fakeEnv.application)
                        }
                    })
                }

                // Extension code inside a PackageClassLoader cannot hijack Injekt either.
                PackageScope.bind(env) {
                    assertThrows<SecurityException> { Injekt.addFactory<NetworkHelper> { fakeEnv.network } }
                    assertSame(env.application, Injekt.get<Context>())
                    assertSame(env.network, Injekt.get<NetworkHelper>())
                }
            } finally {
                fakeEnv.close()
            }
        } finally {
            env.close()
        }
    }

    @Test
    fun `ServiceWebViews storage tracker wipes on close after challenge or runtime WebView touch even outside browserPackages`() {
        val env = TestSupport.environment("fixture.http-only")
        val otherEnv = TestSupport.environment("fixture.other")
        val wipes = AtomicInteger(0)
        val wipeResult = AtomicBoolean(true)
        val residual = AtomicBoolean(false)
        val tracker = WebViewStorageTracker(
            wipeStorage = {
                wipes.incrementAndGet()
                wipeResult.get()
            },
            hasResidualStorage = { residual.get() },
        )
        try {
            // Pure-HTTP package with no WebView or challenge activity does not trigger a wipe.
            tracker.packageLoaded(env, referencesWebView = false)
            tracker.sourceSessionClosed(env, "1")
            assertEquals(0, wipes.get())

            // Cloudflare challenge ran for a non-browserPackages environment -> must wipe on session close.
            tracker.markWebViewTouched(env)
            tracker.sourceSessionClosed(env, "1")
            assertEquals(1, wipes.get())

            // Dirty flag cleared after confirmed wipe -> subsequent clean session close does not wipe again.
            tracker.sourceSessionClosed(env, "1")
            assertEquals(1, wipes.get())

            // Runtime/reflective WebView touch with null environment -> must wipe on package close.
            tracker.markWebViewTouched(null)
            tracker.packageClosed(env)
            assertEquals(2, wipes.get())

            // Residual storage on disk (e.g. reflective WebView via BootClassLoader) -> must wipe even without mark.
            residual.set(true)
            tracker.sourceSessionClosed(otherEnv, "2")
            assertEquals(3, wipes.get())
            residual.set(false)

            // Failed wipe throws CapabilityUnavailableException and retains dirty state for retry.
            tracker.markWebViewTouched(otherEnv)
            wipeResult.set(false)
            assertThrows<CapabilityUnavailableException> {
                tracker.packageClosed(otherEnv)
            }
            assertEquals(4, wipes.get())

            wipeResult.set(true)
            tracker.sourceSessionClosed(otherEnv, "2")
            assertEquals(5, wipes.get())
        } finally {
            env.close()
            otherEnv.close()
        }
    }

    @Test
    fun `global Injekt reference cannot be reassigned or unsealed via setInjekt or patchInjekt`() {
        HostInjekt.install()
        val sealedScope = Injekt
        val env = TestSupport.environment("fixture.injekt-reassign")
        val fakeEnv = TestSupport.environment("fixture.injekt-forged")
        try {
            // Reassigning uy.kohesive.injekt.Injekt directly must fail with SecurityException.
            val forgedRegistrar = DefaultRegistrar()
            val forgedScope = InjektScope(forgedRegistrar)
            forgedScope.addSingleton<Context>(fakeEnv.application)
            assertThrows<SecurityException> {
                Injekt = forgedScope
            }
            assertSame(sealedScope, Injekt)

            // Calling dev.mihon.injekt.patchInjekt() must not unseal or replace Injekt.
            assertThrows<SecurityException> {
                patchInjekt()
            }
            assertSame(sealedScope, Injekt)

            // Extension bytecode in PackageClassLoader attempting setInjekt on a fresh thread also throws SecurityException.
            val dir = TestSupport.tempDir("injekt-probe")
            val probeJar = File(dir, "injekt-probe.jar")
            val probeBytes = ClassWriter(ClassWriter.COMPUTE_FRAMES).run {
                visit(Opcodes.V17, Opcodes.ACC_PUBLIC, "fixture/evil/InjektSwapProbe", null, "java/lang/Object", arrayOf("java/lang/Runnable"))
                visitMethod(Opcodes.ACC_PUBLIC, "<init>", "()V", null, null).apply {
                    visitCode()
                    visitVarInsn(Opcodes.ALOAD, 0)
                    visitMethodInsn(Opcodes.INVOKESPECIAL, "java/lang/Object", "<init>", "()V", false)
                    visitInsn(Opcodes.RETURN)
                    visitMaxs(1, 1)
                    visitEnd()
                }
                visitMethod(Opcodes.ACC_PUBLIC, "run", "()V", null, null).apply {
                    visitCode()
                    visitTypeInsn(Opcodes.NEW, "uy/kohesive/injekt/api/InjektScope")
                    visitInsn(Opcodes.DUP)
                    visitTypeInsn(Opcodes.NEW, "uy/kohesive/injekt/registry/default/DefaultRegistrar")
                    visitInsn(Opcodes.DUP)
                    visitMethodInsn(Opcodes.INVOKESPECIAL, "uy/kohesive/injekt/registry/default/DefaultRegistrar", "<init>", "()V", false)
                    visitMethodInsn(
                        Opcodes.INVOKESPECIAL,
                        "uy/kohesive/injekt/api/InjektScope",
                        "<init>",
                        "(Luy/kohesive/injekt/api/InjektRegistrar;)V",
                        false,
                    )
                    visitMethodInsn(
                        Opcodes.INVOKESTATIC,
                        "uy/kohesive/injekt/InjektKt",
                        "setInjekt",
                        "(Luy/kohesive/injekt/api/InjektScope;)V",
                        false,
                    )
                    visitInsn(Opcodes.RETURN)
                    visitMaxs(4, 1)
                    visitEnd()
                }
                visitEnd()
                toByteArray()
            }
            ZipOutputStream(probeJar.outputStream()).use { zos ->
                zos.putNextEntry(ZipEntry("fixture/evil/InjektSwapProbe.class"))
                zos.write(probeBytes)
                zos.closeEntry()
            }
            PackageClassLoader(probeJar, javaClass.classLoader, env).use { loader ->
                val probe = loader.loadClass("fixture.evil.InjektSwapProbe").getDeclaredConstructor().newInstance() as Runnable
                val failure = AtomicReference<Throwable?>()
                val t = Thread {
                    try {
                        probe.run()
                    } catch (e: Throwable) {
                        failure.set(e)
                    }
                }
                t.start()
                t.join(5_000)
                assertTrue(failure.get() is SecurityException, "expected SecurityException, got ${failure.get()}")
            }

            // Host bindings remain intact and sealed after all bypass attempts.
            PackageScope.bind(env) {
                assertSame(env.application, Injekt.get<Context>())
                assertSame(env.network, Injekt.get<NetworkHelper>())
            }
            assertThrows<SecurityException> { Injekt.addSingleton<Context>(fakeEnv.application) }
            // DefaultRegistrar remains constructible for extensions creating local scopes.
            val localScope = InjektScope(DefaultRegistrar())
            localScope.addSingleton<String>("ok")
            assertEquals("ok", localScope.get<String>())
        } finally {
            env.close()
            fakeEnv.close()
        }
    }

    @Test
    fun `WebViewTranslation and main-looper callbacks bind PackageScope and hide host classloader`() {
        val hostLoader = javaClass.classLoader
        // Even before any WebViewTranslation runs, tachi-main must not expose the host classloader.
        val mainCtxLoader = Looper.getMainLooper().thread.contextClassLoader
        assertNotSame(hostLoader, mainCtxLoader)
        assertTrue(mainCtxLoader is HostApiClassLoader, "expected HostApiClassLoader on tachi-main, got $mainCtxLoader")

        val staged = File(TestSupport.fixtureJars, "fixture-a.jar")
        val env = TestSupport.environment("fixture.a")
        val pkg = PackageScope.bind(env) { ExtensionLoader.load(staged, env, Digests.sha256(staged), hostLoader) }
        try {
            val worker = Worker(
                ByteArrayInputStream(ByteArray(0)),
                ByteArrayOutputStream(),
                WorkerHarness.options(stateRoot = TestSupport.tempDir("wv-worker")),
            )
            val bridge = worker.browser as BrowserBridge
            val op = object : OperationContext {
                override val requestId = "req-sec-1"
                override val isCancelled = false
                override val sourceId = "1"
                override fun recordHostFailure(failure: Throwable) = Unit
            }
            env.currentOperation = op

            val viewFuture = java.util.concurrent.CompletableFuture<WebView>()
            unisource.tachi.webkit.WebkitHost.mainHandler.post {
                try {
                    viewFuture.complete(PackageScope.bind(env) { WebView(env.application) })
                } catch (t: Throwable) {
                    viewFuture.completeExceptionally(t)
                }
            }
            val view = viewFuture.get(5, TimeUnit.SECONDS)
            val translation = WebViewTranslation(view, bridge)

            val messageScope = AtomicReference<PackageEnvironment?>()
            val messageLoader = AtomicReference<ClassLoader?>()
            val messageDone = CountDownLatch(1)
            translation.addJavascriptInterface(
                object {
                    @JavascriptInterface
                    @Suppress("unused")
                    fun postMessage(msg: String) {
                        messageScope.set(PackageScope.current())
                        messageLoader.set(Thread.currentThread().contextClassLoader)
                        messageDone.countDown()
                    }
                },
                "ipc",
            )
            translation.deliverMessage("ipc", "ping")
            assertTrue(messageDone.await(5, TimeUnit.SECONDS), "JavascriptInterface callback timed out")
            assertSame(env, messageScope.get())
            assertSame(pkg.loader, messageLoader.get())
            assertNotSame(hostLoader, messageLoader.get())
            assertThrows<ClassNotFoundException> {
                messageLoader.get()!!.loadClass("unisource.tachi.shim.HostBackends")
            }

            // onMain (WebViewClient.onReceivedError via loadUrl failure) binds PackageScope and hides host loader.
            val errorScope = AtomicReference<PackageEnvironment?>()
            val errorLoader = AtomicReference<ClassLoader?>()
            val errorDone = CountDownLatch(1)
            val setClientDone = CountDownLatch(1)
            unisource.tachi.webkit.WebkitHost.mainHandler.post {
                view.webViewClient = object : WebViewClient() {
                    override fun onReceivedError(
                        v: WebView,
                        request: WebResourceRequest,
                        error: android.webkit.WebResourceError,
                    ) {
                        errorScope.set(PackageScope.current())
                        errorLoader.set(Thread.currentThread().contextClassLoader)
                        errorDone.countDown()
                    }
                }
                setClientDone.countDown()
            }
            assertTrue(setClientDone.await(5, TimeUnit.SECONDS))
            translation.loadUrl("https://example.test/", emptyMap())
            assertTrue(errorDone.await(5, TimeUnit.SECONDS), "WebViewClient callback timed out")
            assertSame(env, errorScope.get())
            assertSame(pkg.loader, errorLoader.get())
            assertNotSame(hostLoader, errorLoader.get())

            // PackageCookieManager async callback binds PackageScope and hides host loader.
            val cookieScope = AtomicReference<PackageEnvironment?>()
            val cookieLoader = AtomicReference<ClassLoader?>()
            val cookieDone = CountDownLatch(1)
            PackageScope.bind(env) {
                PackageCookieManager.setCookie("https://example.test/", "a=b") {
                    cookieScope.set(PackageScope.current())
                    cookieLoader.set(Thread.currentThread().contextClassLoader)
                    cookieDone.countDown()
                }
            }
            assertTrue(cookieDone.await(5, TimeUnit.SECONDS), "CookieManager callback timed out")
            assertSame(env, cookieScope.get())
            assertSame(pkg.loader, cookieLoader.get())
            assertNotSame(hostLoader, cookieLoader.get())
        } finally {
            pkg.close()
        }
    }

    @Test
    fun `HostApplication baseContext, PackageStoragePaths, and host-caller guards enforce confinement`() {
        val env = TestSupport.environment("fixture.confinement")
        try {
            // HostApplication never leaks an outer baseContext.
            assertSame(env.application, env.application.baseContext)
            assertSame(env.application, env.application.applicationContext)
            assertSame(env, PackageEnvironment.of(ContextWrapper(env.application)))

            // Self-referencing ContextWrapper does not loop infinitely.
            val selfWrapper = object : ContextWrapper(null) {
                override fun getBaseContext(): Context = this
            }
            PackageScope.bind(env) {
                assertSame(env, PackageEnvironment.of(selfWrapper))
            }

            // PackageStoragePaths confines valid names under stateDir and rejects traversal/separators.
            val okDir = PackageStoragePaths.confinedDir(env.stateDir, "no_backup", "test")
            assertTrue(okDir.canonicalPath.startsWith(env.stateDir.canonicalPath))
            val okFile = PackageStoragePaths.confinedFile(env.application.filesDir, "data.bin", "test")
            assertEquals(env.application.filesDir.canonicalFile, okFile.parentFile)

            for (bad in listOf("", ".", "..", "../escape", "a/b", "a\\b", "foo..bar", "nul\u0000byte")) {
                assertThrows<IllegalArgumentException>("expected rejection for '$bad'") {
                    PackageStoragePaths.confinedDir(env.stateDir, bad, "test")
                }
                assertThrows<IllegalArgumentException>("expected rejection for '$bad'") {
                    PackageStoragePaths.confinedFile(env.application.filesDir, bad, "test")
                }
            }

            // In-memory preferences can be deleted without touching disk.
            val prefs = env.preferences("ext_prefs")
            prefs.edit().putString("k", "v").commit()
            assertEquals("v", env.preferences("ext_prefs").getString("k", null))
            assertTrue(env.deletePreferences("ext_prefs"))
            assertFalse(env.deletePreferences("ext_prefs"))
            assertNull(env.preferences("ext_prefs").getString("k", null))

            // Host-caller checks allow host-internal callers and reject extension callers.
            PackageScope.requireHostCaller("test.op")
            PackageScope.bind(env) {
                assertThrows<SecurityException> { PackageScope.requireHostCaller("test.op") }
                // Direct host caller check permits host-internal callbacks even during an extension call.
                PackageScope.requireDirectHostCaller("test.direct")
                // Mirrors AndroidPackageScope.register/unregister called from AndroidPackageRuntime inside bind().
                GuardedHostHelper.runDirectCheck()
            }
        } finally {
            env.close()
        }
    }

    private object GuardedHostHelper {
        fun runDirectCheck() {
            PackageScope.requireDirectHostCaller("GuardedHostHelper.runDirectCheck", GuardedHostHelper::class.java)
        }
    }

    @Test
    fun `spoofed unisource tachi class in custom child ClassLoader on fresh thread is rejected by all host guards`() {
        val worker = Worker(
            ByteArrayInputStream(ByteArray(0)),
            ByteArrayOutputStream(),
            WorkerHarness.options(stateRoot = TestSupport.tempDir("spoof-worker")),
        )
        val bridge = worker.browser as BrowserBridge

        // Generate bytecode for a class literally named `unisource.tachi.SpoofedHost` implementing BiConsumer<String, Object>.
        val spoofBytes = ClassWriter(ClassWriter.COMPUTE_FRAMES).run {
            visit(
                Opcodes.V17,
                Opcodes.ACC_PUBLIC,
                "unisource/tachi/SpoofedHost",
                null,
                "java/lang/Object",
                arrayOf("java/util/function/BiConsumer"),
            )
            visitMethod(Opcodes.ACC_PUBLIC, "<init>", "()V", null, null).apply {
                visitCode()
                visitVarInsn(Opcodes.ALOAD, 0)
                visitMethodInsn(Opcodes.INVOKESPECIAL, "java/lang/Object", "<init>", "()V", false)
                visitInsn(Opcodes.RETURN)
                visitMaxs(1, 1)
                visitEnd()
            }
            visitMethod(Opcodes.ACC_PUBLIC, "accept", "(Ljava/lang/Object;Ljava/lang/Object;)V", null, null).apply {
                val tryDirect = org.objectweb.asm.Label()
                val tryCloudflare = org.objectweb.asm.Label()
                val tryWebkit = org.objectweb.asm.Label()
                val done = org.objectweb.asm.Label()
                visitCode()

                // if ("requireHostCaller".equals(action))
                visitLdcInsn("requireHostCaller")
                visitVarInsn(Opcodes.ALOAD, 1)
                visitMethodInsn(Opcodes.INVOKEVIRTUAL, "java/lang/String", "equals", "(Ljava/lang/Object;)Z", false)
                visitJumpInsn(Opcodes.IFEQ, tryDirect)
                visitFieldInsn(Opcodes.GETSTATIC, "unisource/tachi/host/PackageScope", "INSTANCE", "Lunisource/tachi/host/PackageScope;")
                visitLdcInsn("spoof.host")
                visitInsn(Opcodes.ACONST_NULL)
                visitMethodInsn(
                    Opcodes.INVOKEVIRTUAL,
                    "unisource/tachi/host/PackageScope",
                    "requireHostCaller",
                    "(Ljava/lang/String;Ljava/lang/Class;)V",
                    false,
                )
                visitJumpInsn(Opcodes.GOTO, done)

                // if ("requireDirectHostCaller".equals(action))
                visitLabel(tryDirect)
                visitLdcInsn("requireDirectHostCaller")
                visitVarInsn(Opcodes.ALOAD, 1)
                visitMethodInsn(Opcodes.INVOKEVIRTUAL, "java/lang/String", "equals", "(Ljava/lang/Object;)Z", false)
                visitJumpInsn(Opcodes.IFEQ, tryCloudflare)
                visitFieldInsn(Opcodes.GETSTATIC, "unisource/tachi/host/PackageScope", "INSTANCE", "Lunisource/tachi/host/PackageScope;")
                visitLdcInsn("spoof.direct")
                visitInsn(Opcodes.ACONST_NULL)
                visitMethodInsn(
                    Opcodes.INVOKEVIRTUAL,
                    "unisource/tachi/host/PackageScope",
                    "requireDirectHostCaller",
                    "(Ljava/lang/String;Ljava/lang/Class;)V",
                    false,
                )
                visitJumpInsn(Opcodes.GOTO, done)

                // if ("cloudflare".equals(action))
                visitLabel(tryCloudflare)
                visitLdcInsn("cloudflare")
                visitVarInsn(Opcodes.ALOAD, 1)
                visitMethodInsn(Opcodes.INVOKEVIRTUAL, "java/lang/String", "equals", "(Ljava/lang/Object;)Z", false)
                visitJumpInsn(Opcodes.IFEQ, tryWebkit)
                visitFieldInsn(
                    Opcodes.GETSTATIC,
                    "eu/kanade/tachiyomi/network/interceptor/CloudflareInterceptor",
                    "Companion",
                    "Leu/kanade/tachiyomi/network/interceptor/CloudflareInterceptor\$Companion;",
                )
                visitInsn(Opcodes.ACONST_NULL)
                visitMethodInsn(
                    Opcodes.INVOKEVIRTUAL,
                    "eu/kanade/tachiyomi/network/interceptor/CloudflareInterceptor\$Companion",
                    "sealChallengeSolver",
                    "(Leu/kanade/tachiyomi/network/interceptor/CloudflareChallengeSolver;)V",
                    false,
                )
                visitJumpInsn(Opcodes.GOTO, done)

                // if ("webkit".equals(action))
                visitLabel(tryWebkit)
                visitLdcInsn("webkit")
                visitVarInsn(Opcodes.ALOAD, 1)
                visitMethodInsn(Opcodes.INVOKEVIRTUAL, "java/lang/String", "equals", "(Ljava/lang/Object;)Z", false)
                visitJumpInsn(Opcodes.IFEQ, done)
                visitFieldInsn(Opcodes.GETSTATIC, "unisource/tachi/webkit/WebkitHost", "INSTANCE", "Lunisource/tachi/webkit/WebkitHost;")
                visitVarInsn(Opcodes.ALOAD, 2)
                visitTypeInsn(Opcodes.CHECKCAST, "unisource/tachi/webkit/BrowserBridge")
                visitMethodInsn(
                    Opcodes.INVOKEVIRTUAL,
                    "unisource/tachi/webkit/WebkitHost",
                    "install",
                    "(Lunisource/tachi/webkit/BrowserBridge;)V",
                    false,
                )

                visitLabel(done)
                visitInsn(Opcodes.RETURN)
                visitMaxs(3, 3)
                visitEnd()
            }
            visitEnd()
            toByteArray()
        }

        val customLoader = object : ClassLoader(javaClass.classLoader) {
            override fun loadClass(name: String, resolve: Boolean): Class<*> {
                if (name == "unisource.tachi.SpoofedHost") {
                    val loaded = findLoadedClass(name) ?: defineClass(name, spoofBytes, 0, spoofBytes.size)
                    if (resolve) resolveClass(loaded)
                    return loaded
                }
                return super.loadClass(name, resolve)
            }
        }
        val spoofedClass = customLoader.loadClass("unisource.tachi.SpoofedHost")
        assertEquals("unisource.tachi.SpoofedHost", spoofedClass.name)
        assertNotSame(PackageScope::class.java.classLoader, spoofedClass.classLoader)

        @Suppress("UNCHECKED_CAST")
        val spoofed = spoofedClass.getDeclaredConstructor().newInstance() as java.util.function.BiConsumer<Any?, Any?>

        for ((action, arg) in listOf(
            "requireHostCaller" to null,
            "requireDirectHostCaller" to null,
            "cloudflare" to null,
            "webkit" to bridge,
        )) {
            val failure = AtomicReference<Throwable?>()
            val thread = Thread {
                try {
                    spoofed.accept(action, arg)
                } catch (t: Throwable) {
                    failure.set(t)
                }
            }
            thread.start()
            thread.join(5_000)
            val thrown = failure.get()
            assertTrue(
                thrown is SecurityException,
                "expected SecurityException for spoofed $action, got $thrown",
            )
            assertTrue(
                thrown!!.message!!.contains("class loader", ignoreCase = true),
                "expected ClassLoader rejection message for $action, got: ${thrown.message}",
            )
        }
    }
}
