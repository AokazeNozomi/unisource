package com.aokazenozomi.unisource.webview

import android.annotation.SuppressLint
import android.app.Activity
import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.os.Process
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import org.json.JSONObject
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * Visible source challenges (KTD19): an Activity declared in the
 * `:source_runtime` process, so it shares the service process's WebView
 * profile (cookies a solved challenge sets are the ones the source's WebViews
 * and later page loads see). It loads only http(s) URLs and refuses
 * navigation to any other scheme (KTD20).
 */
class ChallengeActivity : Activity() {
    private var webView: WebView? = null
    private var session: ChallengeLauncher.Session? = null

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val url = intent.getStringExtra(EXTRA_URL)
        if (url == null || !ChallengeLauncher.isWebUrl(url)) {
            finish()
            return
        }
        session = ChallengeLauncher.activeSession
        val view = WebView(this)
        view.settings.javaScriptEnabled = true
        view.settings.domStorageEnabled = true
        view.settings.allowFileAccess = false
        view.settings.allowContentAccess = false
        // A clearance cookie is bound to the user agent that earned it.
        intent.getStringExtra(EXTRA_USER_AGENT)?.let { view.settings.userAgentString = it }
        view.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean =
                !ChallengeLauncher.isWebUrl(request.url.toString())
        }
        setContentView(view)
        webView = view
        view.loadUrl(url)
        current = this
        session?.shown?.countDown()
    }

    override fun onDestroy() {
        runCatching { CookieManager.getInstance().flush() }
        webView?.let { view ->
            view.stopLoading()
            (view.parent as? ViewGroup)?.removeView(view)
            view.destroy()
        }
        webView = null
        if (current === this) current = null
        ChallengeLauncher.onClosed(session)
        session = null
        super.onDestroy()
    }

    companion object {
        const val EXTRA_URL = "url"
        const val EXTRA_USER_AGENT = "userAgent"

        @Volatile
        var current: ChallengeActivity? = null
            private set
    }
}

/** Opens [ChallengeActivity] from the service process when, and only when, the app is visible. */
internal object ChallengeLauncher {
    internal class Session {
        val shown = CountDownLatch(1)
        val closed = CountDownLatch(1)
    }

    private val lock = Any()

    @Volatile
    var activeSession: Session? = null
        private set

    fun onClosed(session: Session?) {
        synchronized(lock) {
            session?.closed?.countDown()
            if (session != null && activeSession === session) {
                activeSession = null
            }
        }
    }

    fun isWebUrl(url: String): Boolean {
        val scheme = runCatching { Uri.parse(url).scheme?.lowercase() }.getOrNull()
        return scheme == "http" || scheme == "https"
    }

    /** True when the app's main process hosts a visible Activity. */
    fun appVisible(context: Context): Boolean {
        val am = context.getSystemService(ActivityManager::class.java) ?: return false
        val main = context.packageName
        return am.runningAppProcesses.orEmpty().any {
            it.processName == main && it.importance <= ActivityManager.RunningAppProcessInfo.IMPORTANCE_VISIBLE
        }
    }

    /**
     * Shows [url] in the challenge Activity and waits (bounded) until it is on
     * screen. Returns `interaction-required` while the app is not visible, or
     * `busy` if another challenge is already active.
     */
    fun show(context: Context, url: String, timeoutMs: Long, userAgent: String? = null): JSONObject {
        if (!isWebUrl(url)) return JSONObject().put("result", "capability-unavailable").put("reason", "only http(s) URLs")
        if (!appVisible(context)) return JSONObject().put("result", "interaction-required")
        val session = synchronized(lock) {
            if (activeSession != null) return JSONObject().put("result", "busy")
            Session().also { activeSession = it }
        }
        try {
            context.startActivity(
                Intent(context, ChallengeActivity::class.java)
                    .putExtra(ChallengeActivity.EXTRA_URL, url)
                    .putExtra(ChallengeActivity.EXTRA_USER_AGENT, userAgent)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        } catch (t: Throwable) {
            onClosed(session)
            throw t
        }
        val ok = session.shown.await(timeoutMs, TimeUnit.MILLISECONDS)
        if (!ok) {
            if (ChallengeActivity.current == null) {
                onClosed(session)
            } else {
                close(5_000)
            }
        }
        return JSONObject().put("result", if (ok) "shown" else "timeout").put("activityPid", Process.myPid())
    }

    /**
     * A Cloudflare challenge in interactive use (U12, carried from U11): shows
     * [url] with the request's [userAgent] and waits until the user closes
     * the Activity, at most [timeoutMs]. Returns false when the app is not
     * visible (interaction-required), another challenge is active, or the bound
     * elapsed (the Activity is closed). Its cookies stay in this process's
     * WebView store, from which the package's HTTP jar copies them on the
     * retried request.
     */
    fun solve(context: Context, url: String, userAgent: String?, timeoutMs: Long): Boolean {
        val started = System.currentTimeMillis()
        val shown = show(context, url, timeoutMs, userAgent)
        if (shown.optString("result") != "shown") return false
        val session = activeSession ?: return true
        val remaining = (timeoutMs - (System.currentTimeMillis() - started)).coerceAtLeast(0)
        val userClosed = session.closed.await(remaining, TimeUnit.MILLISECONDS)
        if (!userClosed) close(5_000)
        return userClosed
    }

    fun close(timeoutMs: Long): JSONObject {
        val session = activeSession
        val activity = ChallengeActivity.current
        if (activity == null) {
            onClosed(session)
            return JSONObject().put("result", "none")
        }
        activity.runOnUiThread { activity.finish() }
        val ok = session?.closed?.await(timeoutMs, TimeUnit.MILLISECONDS) ?: true
        return JSONObject().put("result", if (ok) "closed" else "timeout")
    }
}
