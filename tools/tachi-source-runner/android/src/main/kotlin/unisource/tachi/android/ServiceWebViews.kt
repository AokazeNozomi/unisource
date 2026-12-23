package unisource.tachi.android

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.webkit.CookieManager
import android.webkit.WebStorage
import android.webkit.WebView
import androidx.webkit.WebViewFeature
import unisource.tachi.host.PackageEnvironment
import unisource.tachi.host.WebViewStorageTracker
import unisource.tachi.protocol.WorkerBrowser
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Lifecycle of the WebViews Tachi extensions create themselves inside the
 * `:source_runtime` process (KTD19). The service never routes them through a
 * BrowserPort, so it applies KTD20's storage rule itself.
 *
 * Isolation: androidx.webkit profiles can isolate cookies and storage. U12
 * probed when `WebViewCompat.setProfile` still succeeds, in this process and
 * the app process (WebView 134, emulator receipt `isolation-probe`): after
 * construction, a settings change and `addJavascriptInterface` it does; after
 * the first load or `evaluateJavascript` it throws. So a profile could be
 * assigned to an extension-created WebView only by code that holds the
 * reference between construction and first load, and no host code does: the
 * extension constructs, configures and loads its own `android.webkit.WebView`
 * (keiyoushi `runWebViewBlocking` in one main-looper task). Without rewriting
 * extension bytecode, per-source browser isolation is reported unavailable
 * (with the reason) even where the installed WebView supports multi-profile. Every source in the process shares the default
 * profile; the service wipes it when a browser-using source's session closes
 * and before any WebView exists after a (re)start, and fails the browser
 * capability if the wipe cannot be confirmed.
 */
class ServiceWebViews(private val context: Context) : WorkerBrowser {
    private val main = Handler(Looper.getMainLooper())
    private val used = AtomicBoolean(false)
    private val tracker = WebViewStorageTracker(
        wipeStorage = ::wipe,
        hasResidualStorage = ::hasWebViewDataOnDisk,
    )

    fun packageLoaded(environment: PackageEnvironment, referencesWebView: Boolean) {
        tracker.packageLoaded(environment, referencesWebView)
        if (!referencesWebView) return
        // Cookies the package's WebViews acquire reach its HTTP calls (U12, carried from U11).
        environment.cookieJar.browserCookies = ::webViewCookies
    }

    /** Records that the shared WebView/cookie store was touched (challenge Activity, reflective WebView, etc.). */
    fun markWebViewTouched(environment: PackageEnvironment? = null) {
        tracker.markWebViewTouched(environment)
    }

    /**
     * The service WebView store's cookies for [url] (name and value only, as
     * CookieManager reports them), read on the main looper with a bound.
     * Only packages whose code uses WebView read it, so only they may
     * initialize WebView (on the main looper) through this.
     */
    fun webViewCookies(url: okhttp3.HttpUrl): List<okhttp3.Cookie> {
        tracker.markWebViewTouched(null)
        val cookieHeader = if (Looper.myLooper() == Looper.getMainLooper()) {
            runCatching { CookieManager.getInstance().getCookie(url.toString()) }.getOrNull()
        } else {
            val header = java.util.concurrent.atomic.AtomicReference<String?>()
            val done = CountDownLatch(1)
            main.post {
                header.set(runCatching { CookieManager.getInstance().getCookie(url.toString()) }.getOrNull())
                done.countDown()
            }
            if (!done.await(COOKIE_READ_TIMEOUT_MS, TimeUnit.MILLISECONDS)) return emptyList()
            header.get()
        }
        return cookieHeader?.split(';')?.mapNotNull { pair ->
            val eq = pair.indexOf('=')
            if (eq <= 0) return@mapNotNull null
            val name = pair.substring(0, eq).trim()
            if (name.isEmpty()) return@mapNotNull null
            val value = pair.substring(eq + 1).trim()
            runCatching {
                okhttp3.Cookie.Builder()
                    .name(name)
                    .value(value)
                    .hostOnlyDomain(url.host)
                    .path("/")
                    .build()
            }.getOrNull()
        }.orEmpty()
    }

    fun packageClosed(environment: PackageEnvironment) {
        tracker.packageClosed(environment)
    }

    override fun sourceSessionClosed(environment: PackageEnvironment, sourceId: String) {
        tracker.sourceSessionClosed(environment, sourceId)
    }

    private fun hasWebViewDataOnDisk(): Boolean =
        File(context.dataDir, "app_webview_$DATA_DIRECTORY_SUFFIX").exists()

    @Volatile private var multiProfile: String? = null

    /**
     * Reported in the handshake and receipts. The feature probe initializes
     * WebView, so it runs on the main looper (bounded) and is cached.
     */
    fun isolationReport(): Map<String, String> {
        val probed = multiProfile ?: run {
            if (Looper.myLooper() == Looper.getMainLooper()) {
                runCatching { WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE).toString() }
                    .getOrElse { "unknown ($it)" }
                    .also { multiProfile = it }
            } else {
                val result = java.util.concurrent.atomic.AtomicReference("unknown (probe timed out)")
                val done = CountDownLatch(1)
                main.post {
                    result.set(runCatching { WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE).toString() }.getOrElse { "unknown ($it)" })
                    done.countDown()
                }
                done.await(WIPE_TIMEOUT_SECONDS, TimeUnit.SECONDS)
                result.get().also { if (done.count == 0L) multiProfile = it }
            }
        }
        val pkg = runCatching { WebView.getCurrentWebViewPackage() }.getOrNull()
        return mapOf(
            "webViewPackage" to (pkg?.let { "${it.packageName} ${it.versionName}" } ?: "unavailable"),
            "webViewMultiProfile" to probed,
            "sourceBrowserIsolation" to "unavailable",
            "sourceBrowserIsolationReason" to
                "setProfile succeeds only before a WebView's first load or evaluateJavascript (U12 probe), and extension code " +
                "constructs and loads its own android.webkit.WebView with no host hook in between unless extension bytecode is " +
                "rewritten; the service wipes the shared profile at session close and on start (KTD19)",
        )
    }

    /** Deletes cookies and web storage of this process's WebView profile; true when confirmed empty. */
    fun wipe(): Boolean {
        check(Looper.myLooper() != Looper.getMainLooper()) { "wipe must not block the main thread" }
        val done = CountDownLatch(1)
        val confirmed = AtomicBoolean(false)
        main.post {
            try {
                val cookies = CookieManager.getInstance()
                WebStorage.getInstance().deleteAllData()
                cookies.removeAllCookies {
                    cookies.flush()
                    confirmed.set(!cookies.hasCookies())
                    done.countDown()
                }
            } catch (e: Throwable) {
                done.countDown()
            }
        }
        if (!done.await(WIPE_TIMEOUT_SECONDS, TimeUnit.SECONDS)) return false
        used.set(true)
        return confirmed.get()
    }

    companion object {
        /** Data directory suffix of the service process's WebView (KTD19). */
        const val DATA_DIRECTORY_SUFFIX = "source_runtime"
        const val WIPE_TIMEOUT_SECONDS = 15L
        const val COOKIE_READ_TIMEOUT_MS = 2_000L

        /**
         * Removes every byte of WebView data the service process left behind
         * (a killed service cannot wipe at close). Must run before anything in
         * the process touches WebView or CookieManager. Returns the paths it removed.
         */
        fun wipeDataDirectories(context: Context): List<String> {
            val removed = mutableListOf<String>()
            val candidates = listOf(
                File(context.dataDir, "app_webview_$DATA_DIRECTORY_SUFFIX"),
                File(context.cacheDir, "WebView/$DATA_DIRECTORY_SUFFIX"),
                File(context.dataDir, "cache/WebView/$DATA_DIRECTORY_SUFFIX"),
            )
            for (dir in candidates) {
                if (dir.exists() && dir.deleteRecursively()) removed += dir.name
            }
            return removed
        }
    }
}
