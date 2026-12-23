package com.aokazenozomi.unisource.tachi

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.IBinder
import android.os.Process
import android.os.RemoteException
import androidx.annotation.Keep
import com.aokazenozomi.unisource.SourceRuntimeService
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Callbacks from [TachiWorkerConnection] to the Dart backend. Dart implements
 * it through JNIgen with every method registered as an asynchronous listener,
 * so the Java caller only posts to the isolate and returns (KTD18, KTD23).
 * All calls come from the connection's single executor thread, in order.
 */
@Keep
interface TachiWorkerListener {
    /** The worker started in the service process [pid] (the PID [TachiWorkerConnection.kill] targets). */
    fun onStarted(pid: Int, sdkInt: Int)

    /** Binding or starting the worker failed; [onExit] follows. */
    fun onStartFailed(message: String)

    /** One serialized Protobuf protocol frame from the worker. */
    fun onFrame(frame: ByteArray)

    /** One diagnostics line from the worker process (stderr). */
    fun onLog(line: String)

    /**
     * The worker's process is gone (binder death notification, or a failed
     * start). [code] is the exit code the worker reported, or 137 when the
     * process was killed. Called exactly once.
     */
    fun onExit(code: Int)
}

/**
 * App-process facade over one Tachi worker in the `:source_runtime` service
 * (KTD18): the Android counterpart of a desktop worker process, so the Dart
 * `WorkerSupervisor` drives it unchanged.
 *
 * Every method returns at once. [start] binds the service (explicitly, never
 * exported), queries its PID, and opens the worker over AIDL ([ISourceRuntime]
 * / [ISourceRuntimeReply]). Large frames travel as read-only descriptors
 * ([FramePayload]).
 */
@Keep
class TachiWorkerConnection(context: Context, private val listener: TachiWorkerListener) {
    private val appContext: Context = context.applicationContext
    private val executor: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "tachi-worker-client").apply { isDaemon = true }
    }
    private val exited = AtomicBoolean(false)
    private val started = AtomicBoolean(false)

    private val bindLock = Any()
    private var closed = false
    private var bound = false
    private var linked: IBinder? = null

    @Volatile private var remote: ISourceRuntime? = null
    @Volatile private var pendingRemote: ISourceRuntime? = null
    @Volatile private var sessionToken: String? = null
    @Volatile private var exitCode = KILLED
    @Volatile private var argsJson: String = "[]"
    @Volatile private var sdkInt: Int = 0

    /** PID of the service process hosting this worker, or 0 before [TachiWorkerListener.onStarted]. */
    @Volatile
    var pid: Int = 0
        private set

    /** Descriptor (large-frame) transfers received so far in this process, for receipts. */
    val descriptorFramesReceived: Long get() = FramePayload.descriptorFramesReceived.get()

    /** Descriptors closed so far in this process, for receipts. */
    val descriptorsClosed: Long get() = FramePayload.descriptorsClosed.get()

    /**
     * Clearable AIDL reply stub + ServiceConnection + DeathRecipient so
     * framework binder refs cannot pin this connection or the JNI listener
     * proxy after exit (KTD23).
     */
    private class Relay(@Volatile var target: TachiWorkerConnection?) :
        ISourceRuntimeReply.Stub(),
        ServiceConnection,
        IBinder.DeathRecipient {
        override fun onStarted(error: String?) {
            target?.let { t -> t.post { t.started(error) } }
        }

        override fun onFrame(frame: FramePayload?) {
            val payload = frame ?: return
            val t = target
            if (t == null) {
                payload.close()
                return
            }
            // Binder thread: hand off; the executor validates and decodes in arrival order.
            val accepted = t.post {
                val bytes = try {
                    payload.open()
                } catch (e: Exception) {
                    t.listener.onLog("[client] frame failed validation: ${e.message}; ending the worker")
                    t.kill()
                    return@post
                }
                t.listener.onFrame(bytes)
            }
            if (!accepted) payload.close()
        }

        override fun onLog(line: String?) {
            target?.let { t -> t.post { t.listener.onLog(line ?: "") } }
        }

        override fun onExit(code: Int) {
            target?.exitCode = code
        }

        override fun binderDied() {
            target?.onGone()
        }

        override fun onServiceConnected(name: ComponentName, service: IBinder) {
            target?.let { t -> t.post { t.open(service) } }
        }

        override fun onServiceDisconnected(name: ComponentName) = Unit

        override fun onBindingDied(name: ComponentName) {
            target?.onGone()
        }

        override fun onNullBinding(name: ComponentName) {
            target?.let { t -> t.post { t.fail("service returned no binder") } }
        }
    }

    private val relay = Relay(this)

    /**
     * Binds the service and starts the worker with [argsJson] (a JSON array of
     * worker arguments). Returns false if this connection was already started.
     */
    fun start(argsJson: String): Boolean {
        if (!started.compareAndSet(false, true)) return false
        this.argsJson = argsJson
        val ok = try {
            appContext.bindService(Intent(appContext, SourceRuntimeService::class.java), relay, Context.BIND_AUTO_CREATE)
        } catch (_: SecurityException) {
            false
        }
        val unbindNow = synchronized(bindLock) {
            if (ok && closed) {
                true
            } else {
                bound = ok
                false
            }
        }
        if (unbindNow) {
            runCatching { appContext.unbindService(relay) }
        } else if (!ok) {
            post { fail("bindService returned false") }
        }
        return true
    }

    /** Sends one serialized Protobuf frame one-way. Returns false when the worker is not running. */
    fun send(frame: ByteArray): Boolean {
        val target = remote ?: return false
        val token = sessionToken ?: return false
        if (exited.get()) return false
        return try {
            FramePayload.fromBytes(frame).use { target.sendFrame(token, it) }
            true
        } catch (_: RemoteException) {
            false
        } catch (e: IllegalArgumentException) {
            post { listener.onLog("[client] refused to send: ${e.message}") }
            false
        }
    }

    /**
     * Kills the worker's service process by the PID it reported at start.
     * The end is then observed as a binder death ([TachiWorkerListener.onExit]).
     */
    fun kill(): Boolean {
        val target = pid
        if (target <= 0 || target == Process.myPid()) return false
        Process.killProcess(target)
        return true
    }

    /** Unbinds without killing; the service ends its worker when no client is bound. */
    fun close() {
        synchronized(bindLock) { closed = true }
        unbind()
        executor.shutdown()
    }

    private fun open(service: IBinder) {
        if (exited.get()) return
        try {
            service.linkToDeath(relay, 0)
            val alreadyClosed = synchronized(bindLock) {
                if (closed || exited.get()) {
                    true
                } else {
                    linked = service
                    false
                }
            }
            if (alreadyClosed) {
                runCatching { service.unlinkToDeath(relay, 0) }
                return
            }
            val proxy = ISourceRuntime.Stub.asInterface(service)
            val info = proxy.hello()
            pid = info[0]
            sdkInt = info[1]
            pendingRemote = proxy
            sessionToken = proxy.openWorker(argsJson, relay)
        } catch (e: RemoteException) {
            fail("worker start failed: ${e.message}")
        } catch (e: SecurityException) {
            fail("worker start rejected: ${e.message}")
        }
    }

    private fun started(error: String?) {
        if (exited.get()) return
        if (error != null) {
            fail(error)
            return
        }
        remote = pendingRemote
        listener.onStarted(pid, sdkInt)
    }

    private fun fail(message: String) {
        listener.onStartFailed(message)
        unbind()
        reportExit(START_FAILED)
    }

    private fun onGone() {
        unbind()
        post { reportExit(exitCode) }
    }

    private fun reportExit(code: Int) {
        if (exited.compareAndSet(false, true)) {
            remote = null
            sessionToken = null
            listener.onExit(code)
            relay.target = null
        }
    }

    private fun unbind() {
        val link: IBinder?
        val wasBound: Boolean
        synchronized(bindLock) {
            link = linked
            linked = null
            wasBound = bound
            bound = false
        }
        link?.let { runCatching { it.unlinkToDeath(relay, 0) } }
        if (wasBound) {
            runCatching { appContext.unbindService(relay) }
        }
    }

    private fun post(block: () -> Unit): Boolean {
        return try {
            executor.execute(block)
            true
        } catch (_: RejectedExecutionException) {
            // Closed: callbacks after close are dropped by design.
            false
        }
    }

    companion object {
        /** Exit code reported when the process was killed (no exit code arrived). */
        const val KILLED = 137

        /** Exit code reported when the worker never started. */
        const val START_FAILED = 70
    }
}
