package com.aokazenozomi.unisource

import android.app.Service
import android.content.Intent
import android.os.Binder
import android.os.Build
import android.os.IBinder
import android.os.Process
import android.util.Log
import android.webkit.WebView
import com.aokazenozomi.unisource.tachi.FramePayload
import com.aokazenozomi.unisource.tachi.ISourceRuntime
import com.aokazenozomi.unisource.tachi.ISourceRuntimeReply
import com.aokazenozomi.unisource.tachi.WorkerHost
import com.aokazenozomi.unisource.webview.ChallengeLauncher
import unisource.tachi.android.ServiceWebViews
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * The private `:source_runtime` service process (KTD17).
 *
 * It owns every Tachi package class loader and source call: the shared
 * protocol worker runs here ([WorkerHost], driven by `TachiWorkerConnection`
 * in the app process via [ISourceRuntime]). On every start, before anything
 * touches WebView, the service deletes any leftover WebView data (KTD19/KTD20)
 * and staged artifacts, then applies its data directory suffix.
 */
class SourceRuntimeService : Service() {
    private lateinit var executor: ExecutorService
    private lateinit var worker: WorkerHost

    override fun onCreate() {
        super.onCreate()
        if (!dataDirectorySuffixApplied) {
            ServiceWebViews.wipeDataDirectories(applicationContext)
            WebView.setDataDirectorySuffix(WEBVIEW_DATA_SUFFIX)
            dataDirectorySuffixApplied = true
        }
        worker = WorkerHost(applicationContext, obtainChallengeLauncher(applicationContext))
        worker.runtime.staging.clear()
        executor = Executors.newCachedThreadPool { runnable ->
            Thread(runnable, "source-runtime-call").apply { isDaemon = true }
        }
        Log.i(TAG, "created pid=${Process.myPid()} sdk=${Build.VERSION.SDK_INT} suffix=$dataDirectorySuffixApplied")
    }

    override fun onBind(intent: Intent): IBinder = binder

    override fun onUnbind(intent: Intent): Boolean {
        val startedOrOpening = worker.isOpen || synchronized(ownerLock) { ownerToken != null }
        if (startedOrOpening) {
            Log.i(TAG, "last client unbound with a worker running or starting; ending the process")
            Process.killProcess(Process.myPid())
        }
        return false
    }

    override fun onDestroy() {
        val startedOrOpening = synchronized(ownerLock) {
            destroyed = true
            ownerToken != null
        } || worker.isOpen
        executor.shutdownNow()
        super.onDestroy()
        if (startedOrOpening) {
            Log.i(TAG, "service destroyed with a worker running or starting; ending the process")
            Process.killProcess(Process.myPid())
        }
    }

    private val ownerLock = Any()
    private val secureRandom = SecureRandom()
    private var destroyed = false

    @Volatile
    private var ownerPid: Int = -1

    @Volatile
    private var ownerToken: String? = null

    private fun newSessionToken(): String {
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

    private fun requireRemoteSyncCaller(op: String): Int {
        val callingPid = Binder.getCallingPid()
        val callingUid = Binder.getCallingUid()
        if (callingPid <= 0 || callingPid == Process.myPid() || callingUid != Process.myUid()) {
            throw SecurityException("$op rejected: caller pid=$callingPid uid=$callingUid")
        }
        return callingPid
    }

    private val binder = object : ISourceRuntime.Stub() {
        override fun hello(): IntArray {
            requireRemoteSyncCaller("ISourceRuntime.hello")
            return intArrayOf(Process.myPid(), Build.VERSION.SDK_INT)
        }

        override fun openWorker(argsJson: String?, replyTo: ISourceRuntimeReply?): String {
            val callerPid = requireRemoteSyncCaller("ISourceRuntime.openWorker")
            val reply = replyTo ?: throw IllegalArgumentException("replyTo is required")
            val token = synchronized(ownerLock) {
                if (destroyed) {
                    throw SecurityException("ISourceRuntime.openWorker rejected: service destroyed")
                }
                if (ownerToken != null) {
                    throw SecurityException(
                        "ISourceRuntime.openWorker rejected: worker already opened by pid=$ownerPid",
                    )
                }
                val generated = newSessionToken()
                ownerPid = callerPid
                ownerToken = generated
                generated
            }
            // Off the Binder thread: starting may take seconds.
            executor.execute { worker.openAndReport(argsJson ?: "[]", reply) }
            return token
        }

        override fun sendFrame(sessionToken: String?, frame: FramePayload?) {
            // Binder zeroes callingPid for `oneway` (TF_ONE_WAY) transactions from remote processes,
            // while in-process calls report Process.myPid(). Authenticate the caller with callingUid,
            // non-in-process PID, and the CSPRNG sessionToken returned by synchronous openWorker().
            val callingPid = Binder.getCallingPid()
            val callingUid = Binder.getCallingUid()
            val expectedToken = ownerToken
            val validToken = expectedToken != null &&
                !sessionToken.isNullOrEmpty() &&
                MessageDigest.isEqual(
                    expectedToken.toByteArray(Charsets.UTF_8),
                    sessionToken.toByteArray(Charsets.UTF_8),
                )
            if (callingPid == Process.myPid() || callingUid != Process.myUid() || !validToken) {
                frame?.close()
                throw SecurityException(
                    "ISourceRuntime.sendFrame rejected: caller pid=$callingPid uid=$callingUid",
                )
            }
            val payload = frame ?: return
            try {
                worker.onFrame(payload.open())
            } catch (e: Exception) {
                Log.e(TAG, "frame from the app failed validation; ending the worker", e)
                Process.killProcess(Process.myPid())
            }
        }
    }

    companion object {
        private const val TAG = "SourceRuntimeService"
        const val WEBVIEW_DATA_SUFFIX = "source_runtime"

        private val challengeLauncherLock = Any()
        private var processChallengeLauncher: ChallengeLauncher? = null

        private fun obtainChallengeLauncher(context: android.content.Context): ChallengeLauncher =
            synchronized(challengeLauncherLock) {
                processChallengeLauncher ?: ChallengeLauncher.acquire(context).also {
                    processChallengeLauncher = it
                }
            }

        @Volatile
        var dataDirectorySuffixApplied = false
            private set
    }
}
