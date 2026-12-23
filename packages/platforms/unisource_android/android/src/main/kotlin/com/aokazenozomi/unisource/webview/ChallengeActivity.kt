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
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

private class ChallengeSession(val launchToken: String) {
    val shown = CountDownLatch(1)
    val closed = CountDownLatch(1)
}

private val challengeLock = Any()

@Volatile
private var currentChallengeActivity: ChallengeActivity? = null

@Volatile
private var activeChallengeSession: ChallengeSession? = null

private fun verifyAndClaimChallengeSession(intentToken: String?): ChallengeSession? {
    if (intentToken.isNullOrEmpty()) return null
    val active = activeChallengeSession ?: return null
    val ok = MessageDigest.isEqual(
        active.launchToken.toByteArray(Charsets.UTF_8),
        intentToken.toByteArray(Charsets.UTF_8),
    )
    return if (ok) active else null
}

private fun finishChallengeSession(session: ChallengeSession?) {
    synchronized(challengeLock) {
        session?.closed?.countDown()
        if (session != null && activeChallengeSession === session) {
            activeChallengeSession = null
        }
    }
}

private fun isChallengeWebUrl(url: String): Boolean {
    val scheme = runCatching { Uri.parse(url).scheme?.lowercase() }.getOrNull()
    return scheme == "http" || scheme == "https"
}

/**
 * Visible source challenges (KTD19): an Activity declared in the
 * `:source_runtime` process, so it shares the service process's WebView
 * profile (cookies a solved challenge sets are the ones the source's WebViews
 * and later page loads see). It loads only http(s) URLs and refuses
 * navigation to any other scheme (KTD20).
 */
class ChallengeActivity : Activity() {
    private var webView: WebView? = null
    private var session: ChallengeSession? = null

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val url = intent.getStringExtra(EXTRA_URL)
        val intentToken = intent.getStringExtra(EXTRA_LAUNCH_TOKEN)
        val active = verifyAndClaimChallengeSession(intentToken)
        if (url == null || !isChallengeWebUrl(url) || active == null) {
            finish()
            return
        }
        session = active
        val view = WebView(this)
        view.settings.javaScriptEnabled = true
        view.settings.domStorageEnabled = true
        view.settings.allowFileAccess = false
        view.settings.allowContentAccess = false
        // A clearance cookie is bound to the user agent that earned it.
        intent.getStringExtra(EXTRA_USER_AGENT)?.let { view.settings.userAgentString = it }
        view.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean =
                !isChallengeWebUrl(request.url.toString())
        }
        setContentView(view)
        webView = view
        view.loadUrl(url)
        currentChallengeActivity = this
        active.shown.countDown()
    }

    override fun onDestroy() {
        if (webView != null) {
            runCatching { CookieManager.getInstance().flush() }
        }
        webView?.let { view ->
            view.stopLoading()
            (view.parent as? ViewGroup)?.removeView(view)
            view.destroy()
        }
        webView = null
        if (currentChallengeActivity === this) currentChallengeActivity = null
        session?.let { finishChallengeSession(it) }
        session = null
        super.onDestroy()
    }

    companion object {
        const val EXTRA_URL = "url"
        const val EXTRA_USER_AGENT = "userAgent"
        internal const val EXTRA_LAUNCH_TOKEN = "launchToken"
    }
}

/**
 * Capability-owned launcher for [ChallengeActivity] inside `:source_runtime`.
 *
 * Acquired once at service startup before any extension loads so untrusted
 * extension code cannot forge challenge sessions or access the live Activity
 * on any Android API level (including API 28-33 where `StackWalker` is absent).
 */
internal class ChallengeLauncher private constructor(private val context: Context) {
    private val secureRandom = SecureRandom()

    private fun newLaunchToken(): String {
        val bytes = ByteArray(16)
        secureRandom.nextBytes(bytes)
        val hex = "0123456789abcdef"
        val chars = CharArray(bytes.size * 2)
        for (i in bytes.indices) {
            val v = bytes[i].toInt() and 0xFF
            chars[i * 2] = hex[v ushr 4]
            chars[i * 2 + 1] = hex[v and 0x0F]
        }
        return String(chars)
    }

    /** True when the app's main process hosts a visible Activity. */
    private fun appVisible(): Boolean {
        val am = context.getSystemService(ActivityManager::class.java) ?: return false
        val main = context.packageName
        return am.runningAppProcesses.orEmpty().any {
            it.processName == main && it.importance <= ActivityManager.RunningAppProcessInfo.IMPORTANCE_VISIBLE
        }
    }

    private fun show(url: String, timeoutMs: Long, userAgent: String? = null): JSONObject {
        if (!isChallengeWebUrl(url)) {
            return JSONObject().put("result", "capability-unavailable").put("reason", "only http(s) URLs")
        }
        if (!appVisible()) return JSONObject().put("result", "interaction-required")
        val session = synchronized(challengeLock) {
            if (activeChallengeSession != null) return JSONObject().put("result", "busy")
            ChallengeSession(newLaunchToken()).also { activeChallengeSession = it }
        }
        try {
            context.startActivity(
                Intent(context, ChallengeActivity::class.java)
                    .putExtra(ChallengeActivity.EXTRA_URL, url)
                    .putExtra(ChallengeActivity.EXTRA_USER_AGENT, userAgent)
                    .putExtra(ChallengeActivity.EXTRA_LAUNCH_TOKEN, session.launchToken)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        } catch (t: Throwable) {
            finishChallengeSession(session)
            throw t
        }
        val ok = session.shown.await(timeoutMs, TimeUnit.MILLISECONDS)
        if (!ok) {
            if (currentChallengeActivity == null) {
                finishChallengeSession(session)
            } else {
                close(5_000)
            }
        }
        return JSONObject().put("result", if (ok) "shown" else "timeout").put("activityPid", Process.myPid())
    }

    /**
     * A Cloudflare challenge in interactive use (U12, carried from U11): shows
     * [url] with the request's [userAgent] and waits until the user closes
     * the Activity, at most [timeoutMs].
     */
    fun solve(url: String, userAgent: String?, timeoutMs: Long): Boolean {
        val started = System.currentTimeMillis()
        val shown = show(url, timeoutMs, userAgent)
        if (shown.optString("result") != "shown") return false
        val session = activeChallengeSession ?: return true
        val remaining = (timeoutMs - (System.currentTimeMillis() - started)).coerceAtLeast(0)
        val userClosed = session.closed.await(remaining, TimeUnit.MILLISECONDS)
        if (!userClosed) close(5_000)
        return userClosed
    }

    private fun close(timeoutMs: Long): JSONObject {
        val session = activeChallengeSession
        val activity = currentChallengeActivity
        if (activity == null) {
            finishChallengeSession(session)
            return JSONObject().put("result", "none")
        }
        activity.runOnUiThread { activity.finish() }
        val ok = session?.closed?.await(timeoutMs, TimeUnit.MILLISECONDS) ?: true
        return JSONObject().put("result", if (ok) "closed" else "timeout")
    }

    companion object {
        private val acquired = AtomicBoolean(false)

        fun acquire(context: Context): ChallengeLauncher {
            if (!acquired.compareAndSet(false, true)) {
                throw SecurityException("ChallengeLauncher may only be acquired once per process")
            }
            return ChallengeLauncher(context.applicationContext)
        }
    }
}
