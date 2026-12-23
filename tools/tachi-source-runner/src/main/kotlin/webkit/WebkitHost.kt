package unisource.tachi.webkit

import android.os.Handler
import android.os.Looper
import android.webkit.CookieManager
import android.webkit.ValueCallback
import android.webkit.WebView
import unisource.tachi.host.PackageScope
import unisource.tachi.shim.HostBackends
import unisource.tachi.shim.UnsupportedHostApi
import okhttp3.Cookie
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/** Installs the KTD20 android.webkit translation backends. */
object WebkitHost {
    private val activeBridge = AtomicReference<BrowserBridge?>(null)
    private val backendsInstalled = AtomicBoolean(false)

    fun install(bridge: BrowserBridge) {
        PackageScope.requireHostCaller("WebkitHost.install", WebkitHost::class.java)
        activeBridge.set(bridge)
        if (backendsInstalled.compareAndSet(false, true)) {
            HostBackends.install(
                { view: WebView ->
                    val current = activeBridge.get()
                        ?: throw UnsupportedHostApi("android.webkit.WebView (no browser backend installed)")
                    WebViewTranslation(view, current)
                },
                PackageCookieManager,
            )
        }
    }

    val mainHandler: Handler by lazy { Handler(Looper.getMainLooper()) }
}

/** android.webkit.CookieManager over the calling package's cookie jar (shared with its OkHttp clients). */
object PackageCookieManager : CookieManager() {
    private fun jar() = PackageScope.require("CookieManager").cookieJar

    override fun setAcceptCookie(accept: Boolean) = Unit

    override fun acceptCookie(): Boolean = true

    override fun setAcceptThirdPartyCookies(webview: WebView?, accept: Boolean) = Unit

    override fun acceptThirdPartyCookies(webview: WebView?): Boolean = true

    override fun setCookie(url: String, value: String) {
        val httpUrl = url.toHttpUrlOrNull() ?: return
        val cookie = Cookie.parse(httpUrl, value) ?: return
        jar().saveFromResponse(httpUrl, listOf(cookie))
    }

    override fun setCookie(url: String, value: String, callback: ValueCallback<Boolean>?) {
        val env = PackageScope.require("CookieManager")
        setCookie(url, value)
        callback?.let { cb -> WebkitHost.mainHandler.post { PackageScope.bind(env) { cb.onReceiveValue(true) } } }
    }

    override fun getCookie(url: String): String? {
        val httpUrl = url.toHttpUrlOrNull() ?: return null
        val cookies = jar().loadForRequest(httpUrl)
        return if (cookies.isEmpty()) null else cookies.joinToString("; ") { "${it.name}=${it.value}" }
    }

    override fun removeSessionCookies(callback: ValueCallback<Boolean>?) {
        val env = PackageScope.require("CookieManager")
        val jar = env.cookieJar
        jar.all().filter { !it.persistent }.forEach { c ->
            jar.saveFromResponse(
                okhttp3.HttpUrl.Builder().scheme("https").host(c.domain).build(),
                listOf(Cookie.Builder().name(c.name).value("").domain(c.domain).path(c.path).expiresAt(0).build()),
            )
        }
        callback?.let { cb -> WebkitHost.mainHandler.post { PackageScope.bind(env) { cb.onReceiveValue(true) } } }
    }

    override fun removeAllCookies(callback: ValueCallback<Boolean>?) {
        val env = PackageScope.require("CookieManager")
        env.cookieJar.clear()
        callback?.let { cb -> WebkitHost.mainHandler.post { PackageScope.bind(env) { cb.onReceiveValue(true) } } }
    }

    override fun hasCookies(): Boolean = jar().all().isNotEmpty()

    override fun flush() = Unit
}

