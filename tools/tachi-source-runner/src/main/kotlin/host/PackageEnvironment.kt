package unisource.tachi.host

import android.content.Context
import android.content.SharedPreferences
import eu.kanade.tachiyomi.network.NetworkHelper
import unisource.tachi.shim.UnsupportedHostApi
import okhttp3.Call
import okhttp3.Dispatcher
import okhttp3.EventListener
import okhttp3.OkHttpClient
import java.io.File
import java.io.IOException
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import unisource.tachi.extensions.HostApiClassLoader
import unisource.tachi.extensions.HostOwnership

/** Configures the transport of every base OkHttp client (live, replay or record). */
fun interface HostTransport {
    fun configure(builder: OkHttpClient.Builder)

    companion object {
        val LIVE = HostTransport { }
    }
}

/** Implemented by the class loader of a loaded package so stack frames identify their package. */
interface PackageOwned {
    val environment: PackageEnvironment
}

/** What the worker needs to know about an operation that is running for a package. */
interface OperationContext {
    /** Request ID of the in-flight `req`; reverse requests name it in `of`. */
    val requestId: String

    /** Records a host failure (browser capability, unsupported API) for error mapping. */
    fun recordHostFailure(failure: Throwable)

    val isCancelled: Boolean

    /** Source the operation addresses, if any (browser sessions are scoped to it). */
    val sourceId: String? get() = null

    /** Records a non-fatal degraded capability, reported in the reply's `warnings` where the reply has them. */
    fun addWarning(warning: String) {}

    val warnings: List<String> get() = emptyList()

    /**
     * A host-driven user interaction (a challenge the worker shows itself) begins: stop counting the
     * operation's own platform deadline until [resumeDeadline]. Nests with the supervisor's
     * `interaction.started` / `interaction.ended` pair; a no-op where the platform has no deadline.
     */
    fun pauseDeadline() {}

    /** The interaction [pauseDeadline] began has ended. */
    fun resumeDeadline() {}
}

/**
 * Everything one loaded package owns in the shared worker (KTD1, KTD9): its
 * Application/Context, in-memory preference stores, cookie jar, HTTP
 * dispatcher and state directory. Packages are not isolated from one another
 * beyond class-loader namespaces; this only keeps their state apart.
 */
class PackageEnvironment(
    val packageId: String,
    val stateDir: File,
    private val transport: HostTransport,
    val defaultUserAgent: String,
    settings: HostSettings,
    applicationFactory: (PackageEnvironment) -> HostApplication = ::HostApplication,
) {
    /** The package's Application/Context. On Android it wraps the service context; on desktop the shim's. */
    val application: HostApplication = applicationFactory(this)
    val cookieJar = PackageCookieJar()

    private val threadIds = AtomicInteger()
    private val executor: ExecutorService = ThreadPoolExecutor(0, Int.MAX_VALUE, 30, TimeUnit.SECONDS, SynchronousQueue()) { r ->
        Thread(r, "pkg-${packageId.substringAfterLast('.')}-http-${threadIds.incrementAndGet()}").apply {
            isDaemon = true
            val loader = classLoader
            val currentCtx = contextClassLoader
            if (loader != null) {
                contextClassLoader = loader
            } else if (currentCtx != null && currentCtx !is PackageOwned && currentCtx !is HostApiClassLoader) {
                contextClassLoader = HostApiClassLoader(currentCtx)
            }
        }
    }
    private val dispatcher = Dispatcher(executor)
    private val activeCalls: MutableSet<Call> = ConcurrentHashMap.newKeySet()
    private val stores = ConcurrentHashMap<String, InMemorySharedPreferences>()

    @Volatile
    var settings: HostSettings = settings
        private set

    @Volatile
    var currentOperation: OperationContext? = null

    /** Set by the package loader; used for Context.getClassLoader. */
    @Volatile
    var classLoader: ClassLoader? = null

    val network: NetworkHelper by lazy { NetworkHelper(application) }

    @Volatile
    var closed = false
        private set

    private val callTracker = object : EventListener() {
        override fun callStart(call: Call) {
            activeCalls += call
            if (closed) call.cancel()
        }

        override fun callEnd(call: Call) {
            activeCalls -= call
        }

        override fun callFailed(call: Call, ioe: IOException) {
            activeCalls -= call
        }

        override fun canceled(call: Call) {
            activeCalls -= call
        }
    }

    fun newBaseClientBuilder(): OkHttpClient.Builder = OkHttpClient.Builder()
        .cookieJar(cookieJar)
        .dispatcher(dispatcher)
        .eventListener(callTracker)
        .also { transport.configure(it) }

    fun preferences(name: String): SharedPreferences {
        if (closed) throw IllegalStateException("package $packageId is closed")
        return stores.computeIfAbsent(name) { InMemorySharedPreferences(this.settings.seedFor(it)) }
    }

    fun deletePreferences(name: String): Boolean {
        if (closed) throw IllegalStateException("package $packageId is closed")
        val removed = stores.remove(name) ?: return false
        removed.reset(emptyMap())
        return true
    }

    /** Replaces the whole settings snapshot: every open store is re-seeded. */
    fun replaceSettings(newSettings: HostSettings) {
        settings = newSettings
        for ((name, store) in stores) store.reset(newSettings.seedFor(name))
    }

    /** Cancels every in-flight HTTP call of this package (cooperative cancellation). */
    fun cancelActiveCalls() {
        for (call in activeCalls.toList()) call.cancel()
    }

    fun activeCallCount(): Int = activeCalls.size

    fun close() {
        if (closed) return
        closed = true
        cancelActiveCalls()
        executor.shutdownNow()
        stores.clear()
        cookieJar.clear()
        stateDir.deleteRecursively()
    }

    companion object {
        /** The environment behind [context], or the calling package's. */
        fun of(context: Context?): PackageEnvironment {
            var c: Context? = context
            while (c != null) {
                if (c is HostApplication) return c.environment
                val next = (c as? android.content.ContextWrapper)?.baseContext
                if (next === c) break
                c = next
            }
            return PackageScope.require("Context")
        }
    }
}

/**
 * Path containment helpers confining every package storage call inside
 * [PackageEnvironment.stateDir] with no traversal or path-separator escape.
 */
object PackageStoragePaths {
    fun validateSegment(name: String, api: String): String {
        if (
            name.isEmpty() ||
            name == "." ||
            name == ".." ||
            name.contains("..") ||
            name.indexOf('/') >= 0 ||
            name.indexOf('\\') >= 0 ||
            name.indexOf(File.separatorChar) >= 0 ||
            name.indexOf('\u0000') >= 0
        ) {
            throw IllegalArgumentException("$api: invalid name '$name'")
        }
        return name
    }

    fun confinedDir(root: File, segment: String, api: String): File {
        val safe = validateSegment(segment, api)
        val rootCanonical = root.apply { mkdirs() }.canonicalFile
        val target = File(rootCanonical, safe)
        val targetCanonical = target.canonicalFile
        if (targetCanonical.parentFile != rootCanonical) {
            throw SecurityException("$api: path '$segment' escapes package storage")
        }
        targetCanonical.mkdirs()
        return targetCanonical
    }

    fun confinedFile(parentDir: File, name: String, api: String): File {
        val safe = validateSegment(name, api)
        val parentCanonical = parentDir.apply { mkdirs() }.canonicalFile
        val target = File(parentCanonical, safe)
        val targetCanonical = target.canonicalFile
        if (targetCanonical.parentFile != parentCanonical) {
            throw SecurityException("$api: path '$name' escapes package storage")
        }
        return targetCanonical
    }
}

/**
 * The Application each package receives (Injekt `Application`/`Context`).
 * Preferences are the package's in-memory stores, never the framework's
 * file-backed ones (KTD9). Open so a platform can attach a real base context.
 */
open class HostApplication(val environment: PackageEnvironment) : android.app.Application() {
    override fun getSharedPreferences(name: String, mode: Int): SharedPreferences = environment.preferences(name)

    override fun getPackageName(): String = environment.packageId

    override fun getCacheDir(): File = File(environment.stateDir, "cache").apply { mkdirs() }

    override fun getFilesDir(): File = File(environment.stateDir, "files").apply { mkdirs() }

    override fun getApplicationContext(): Context = this

    override fun getBaseContext(): Context = this

    override fun getClassLoader(): ClassLoader =
        environment.classLoader ?: throw UnsupportedHostApi("Context.getClassLoader (package not loaded)")

}

/**
 * Resolves the package a call belongs to. Extension code runs on worker, OkHttp
 * dispatcher, coroutine and main-looper threads alike, so the first stack frame
 * whose class came from a package class loader is authoritative; the
 * thread-bound package set by the worker around host-initiated calls is the
 * fallback. How stack frames map to packages is platform-specific (a JVM
 * StackWalker on desktop, stack-trace names against package loaders on ART),
 * so the platform installs a [StackResolver].
 */
object PackageScope {
    /** Maps the calling thread's stack to the package whose class is nearest the top, or null. */
    fun interface StackResolver {
        fun fromStack(): PackageEnvironment?
    }

    private val resolverRef = AtomicReference<StackResolver?>(null)

    var stackResolver: StackResolver?
        get() = resolverRef.get()
        set(value) {
            requireHostCaller("PackageScope.stackResolver")
            if (value == null) {
                throw SecurityException("PackageScope.stackResolver cannot be cleared once installed")
            }
            if (resolverRef.get() === value) return
            if (!resolverRef.compareAndSet(null, value)) {
                throw SecurityException("PackageScope.stackResolver is already installed")
            }
        }

    @PublishedApi
    internal val bound = ThreadLocal<PackageEnvironment?>()

    fun current(): PackageEnvironment? = stackResolver?.fromStack() ?: bound.get()

    fun require(what: String): PackageEnvironment =
        current() ?: throw IllegalStateException("$what requested outside any loaded package")

    /**
     * Rejects calls originating from extension code or outside host-internal
     * packages, preventing extension bytecode from mutating host singletons.
     *
     * When `java.lang.StackWalker` is available (JVM 9+ and Android API 34+),
     * verifies the actual [ClassLoader] of every frame on the stack so a
     * spoofed `unisource.tachi.*` class loaded by an extension-controlled
     * [ClassLoader] cannot bypass the check.
     */
    fun requireHostCaller(what: String, guardedClass: Class<*>? = null) {
        if (current() != null) {
            throw SecurityException("$what cannot be modified from extension code")
        }
        val frames = StackInspector.capture()
        val testHarnessLoader = StackInspector.gradleWorkerLoader(frames)
        for (frame in frames) {
            val declaring = frame.declaringClass
            if (declaring != null && !StackInspector.isTrustedFrameClassLoader(declaring.classLoader, testHarnessLoader)) {
                throw SecurityException(
                    "$what cannot be called with untrusted class loader on stack " +
                        "(frame: ${frame.className}, loader: ${declaring.classLoader})",
                )
            }
        }
        requireDirectHostCaller(what, guardedClass, frames)
    }

    /**
     * Verifies the immediate caller outside [PackageScope] and [guardedClass]
     * is host-internal and loaded by the host's own [ClassLoader]. Suitable
     * for host callbacks that legitimately run while an extension operation is
     * active on the stack (for example, the Android Cloudflare challenge solver
     * invoked from `WorkerHost` or `AndroidPackageScope` registration during
     * package load/unload).
     */
    fun requireDirectHostCaller(what: String, guardedClass: Class<*>? = null) {
        requireDirectHostCaller(what, guardedClass, StackInspector.capture())
    }

    private fun requireDirectHostCaller(
        what: String,
        guardedClass: Class<*>?,
        frames: List<StackFrameInfo>,
    ) {
        val guardedName = guardedClass?.name
        var sawPackageScope = false
        val caller = frames.firstOrNull { frame ->
            val cls = frame.className
            val hostLoaderMatch =
                frame.declaringClass == null || StackInspector.isHostClassLoader(frame.declaringClass.classLoader)
            if (hostLoaderMatch && (cls == PackageScope::class.java.name || cls.startsWith("unisource.tachi.host.PackageScope$"))) {
                sawPackageScope = true
                return@firstOrNull false
            }
            if (!sawPackageScope) return@firstOrNull false
            if (hostLoaderMatch && guardedName != null && (cls == guardedName || cls.startsWith("$guardedName$"))) {
                return@firstOrNull false
            }
            !(
                hostLoaderMatch && (
                    cls.startsWith("eu.kanade.tachiyomi.network.interceptor.CloudflareInterceptor") ||
                        cls.startsWith("unisource.tachi.webkit.WebkitHost") ||
                        cls == "uy.kohesive.injekt.InjektKt" ||
                        cls == "dev.mihon.injekt.InjektKt"
                    )
                )
        }
        if (caller == null || !HostOwnership.isHostInternal(caller.className)) {
            throw SecurityException("$what may only be called by host code (caller: ${caller?.className})")
        }
        val declaring = caller.declaringClass
        if (declaring != null && !StackInspector.isHostClassLoader(declaring.classLoader)) {
            throw SecurityException(
                "$what may only be called by host class loader " +
                    "(caller: ${caller.className}, loader: ${declaring.classLoader})",
            )
        }
    }

    inline fun <T> bind(environment: PackageEnvironment, block: () -> T): T {
        val previous = bound.get()
        val thread = Thread.currentThread()
        val previousContextClassLoader = thread.contextClassLoader
        val targetContextClassLoader = environment.classLoader ?: run {
            if (
                previousContextClassLoader == null ||
                previousContextClassLoader is PackageOwned ||
                previousContextClassLoader is HostApiClassLoader
            ) {
                previousContextClassLoader
            } else {
                HostApiClassLoader(previousContextClassLoader)
            }
        }
        bound.set(environment)
        thread.contextClassLoader = targetContextClassLoader
        try {
            return block()
        } finally {
            thread.contextClassLoader = previousContextClassLoader
            bound.set(previous)
        }
    }
}

private data class StackFrameInfo(
    val className: String,
    val declaringClass: Class<*>?,
)

/**
 * Runtime-detected `java.lang.StackWalker(RETAIN_CLASS_REFERENCE)` inspector.
 *
 * Uses reflection so this file compiles cleanly against Android `minSdk = 28`
 * while exercising full `ClassLoader` verification on JVM 9+ (desktop/iOS) and
 * Android API 34+.
 */
private object StackInspector {
    private val hostClassLoader: ClassLoader? = PackageScope::class.java.classLoader
    private val bootClassLoader: ClassLoader? = Any::class.java.classLoader
    private val platformClassLoader: ClassLoader? = try {
        ClassLoader::class.java.getMethod("getPlatformClassLoader").invoke(null) as? ClassLoader
    } catch (_: Throwable) {
        null
    }

    private val stackWalker: Any?
    private val walkMethod: java.lang.reflect.Method?
    private val frameGetClassName: java.lang.reflect.Method?
    private val frameGetDeclaringClass: java.lang.reflect.Method?

    init {
        var walker: Any? = null
        var walk: java.lang.reflect.Method? = null
        var getName: java.lang.reflect.Method? = null
        var getDeclaring: java.lang.reflect.Method? = null
        try {
            val walkerClass = Class.forName("java.lang.StackWalker")
            val optionClass = Class.forName("java.lang.StackWalker\$Option")
            @Suppress("UNCHECKED_CAST")
            val retainOption = java.lang.Enum.valueOf(
                optionClass as Class<out Enum<*>>,
                "RETAIN_CLASS_REFERENCE",
            )
            walker = walkerClass.getMethod("getInstance", optionClass).invoke(null, retainOption)
            walk = walkerClass.getMethod("walk", java.util.function.Function::class.java)
            val frameClass = Class.forName("java.lang.StackWalker\$StackFrame")
            getName = frameClass.getMethod("getClassName")
            getDeclaring = frameClass.getMethod("getDeclaringClass")
        } catch (_: Throwable) {
            walker = null
            walk = null
            getName = null
            getDeclaring = null
        }
        stackWalker = walker
        walkMethod = walk
        frameGetClassName = getName
        frameGetDeclaringClass = getDeclaring
    }

    private val gradleWorkerMainClass: Class<*>? = try {
        hostClassLoader?.let { loader ->
            Class.forName("worker.org.gradle.process.internal.worker.GradleWorkerMain", false, loader)
                .takeIf { it.classLoader === loader }
        }
    } catch (_: Throwable) {
        null
    }

    fun isHostClassLoader(loader: ClassLoader?): Boolean =
        hostClassLoader != null && loader === hostClassLoader

    /**
     * Returns the Gradle test-worker harness [ClassLoader] when (and only when)
     * running under `GradleWorkerMain` in unit tests; always `null` in production
     * runtimes (desktop, iOS, Android).
     */
    fun gradleWorkerLoader(frames: List<StackFrameInfo>): ClassLoader? {
        val workerMain = gradleWorkerMainClass ?: return null
        if (frames.lastOrNull()?.declaringClass !== workerMain) return null
        for (i in frames.lastIndex - 1 downTo 0) {
            val cls = frames[i].declaringClass ?: continue
            val loader = cls.classLoader
            if (isTrustedFrameClassLoader(loader, null)) continue
            return if (cls.name.startsWith("org.gradle.")) loader else null
        }
        return null
    }

    fun isTrustedFrameClassLoader(loader: ClassLoader?, testHarnessLoader: ClassLoader? = null): Boolean {
        if (loader == null) return true
        if (bootClassLoader != null && loader === bootClassLoader) return true
        if (platformClassLoader != null && loader === platformClassLoader) return true
        if (hostClassLoader != null && loader === hostClassLoader) return true
        if (testHarnessLoader != null && loader === testHarnessLoader) return true
        return false
    }

    fun capture(): List<StackFrameInfo> {
        val walker = stackWalker
        val walk = walkMethod
        val getName = frameGetClassName
        val getDeclaring = frameGetDeclaringClass
        if (walker != null && walk != null && getName != null && getDeclaring != null) {
            val collector = java.util.function.Function<java.util.stream.Stream<*>, List<StackFrameInfo>> { stream ->
                val result = ArrayList<StackFrameInfo>()
                val iterator = stream.iterator()
                while (iterator.hasNext()) {
                    val frame = iterator.next()
                    val name = getName.invoke(frame) as String
                    val declaring = getDeclaring.invoke(frame) as Class<*>
                    result.add(StackFrameInfo(name, declaring))
                }
                result
            }
            @Suppress("UNCHECKED_CAST")
            return walk.invoke(walker, collector) as List<StackFrameInfo>
        }
        return Thread.currentThread().stackTrace.map { StackFrameInfo(it.className, null) }
    }
}
