package unisource.tachi.host

/**
 * Tracks packages and runtime events that may have written to a process-shared
 * WebView cookie/storage store (Android `:source_runtime`, KTD19/KTD20).
 *
 * A package can dirty the shared store even when it did not statically
 * reference `android.webkit.WebView` — for example via a Cloudflare challenge
 * Activity or reflective `WebView` / `CookieManager` access. Every such event
 * marks the store dirty so the next session or package close wipes cookies and
 * WebStorage (and keeps the dirty mark set if a wipe cannot be confirmed or if
 * another touch races with an in-flight wipe).
 */
class WebViewStorageTracker(
    private val wipeStorage: () -> Boolean,
    private val hasResidualStorage: () -> Boolean = { false },
) {
    private val lock = Any()
    private val browserPackages = HashSet<PackageEnvironment>()
    private val dirtyWebViewEnvironments = HashSet<PackageEnvironment>()
    private var webViewTouched = false
    private var touchGeneration = 0L

    fun packageLoaded(environment: PackageEnvironment, referencesWebView: Boolean) {
        if (!referencesWebView) return
        synchronized(lock) {
            browserPackages += environment
        }
    }

    /** Records that the shared WebView/cookie store was touched (challenge Activity, reflective WebView, etc.). */
    fun markWebViewTouched(environment: PackageEnvironment? = null) {
        synchronized(lock) {
            webViewTouched = true
            touchGeneration++
            if (environment != null) dirtyWebViewEnvironments += environment
        }
    }

    fun sourceSessionClosed(environment: PackageEnvironment, sourceId: String) {
        val (needsWipe, genBeforeWipe) = synchronized(lock) {
            val dirty = environment in browserPackages ||
                environment in dirtyWebViewEnvironments ||
                webViewTouched ||
                hasResidualStorage()
            dirty to touchGeneration
        }
        if (!needsWipe) return
        wipeAndClear(
            environment = environment,
            genBeforeWipe = genBeforeWipe,
            reason = "source $sourceId session closed",
        )
    }

    fun packageClosed(environment: PackageEnvironment) {
        val (needsWipe, genBeforeWipe) = synchronized(lock) {
            val wasBrowser = browserPackages.remove(environment)
            val wasDirty = dirtyWebViewEnvironments.remove(environment)
            val dirty = wasBrowser || wasDirty || webViewTouched || hasResidualStorage()
            if (dirty) webViewTouched = true
            dirty to touchGeneration
        }
        if (!needsWipe) return
        wipeAndClear(
            environment = null,
            genBeforeWipe = genBeforeWipe,
            reason = "package ${environment.packageId} closed",
        )
    }

    private fun wipeAndClear(environment: PackageEnvironment?, genBeforeWipe: Long, reason: String) {
        if (!wipeStorage()) {
            throw CapabilityUnavailableException("could not confirm the WebView storage wipe after $reason", "host.browser.wipe")
        }
        synchronized(lock) {
            if (touchGeneration == genBeforeWipe) {
                if (environment != null) dirtyWebViewEnvironments.remove(environment)
                if (dirtyWebViewEnvironments.isEmpty()) webViewTouched = false
            }
        }
    }
}
