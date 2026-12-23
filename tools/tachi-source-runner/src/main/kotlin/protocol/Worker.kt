package unisource.tachi.protocol

import kotlinx.coroutines.Job
import kotlinx.coroutines.runBlocking
import unisource.tachi.extensions.ArtifactException
import unisource.tachi.extensions.HostOwnership
import unisource.tachi.extensions.UnsupportedApiException
import unisource.tachi.host.HostInjekt
import unisource.tachi.host.HostOperationException
import unisource.tachi.host.OperationContext
import unisource.tachi.host.PackageScope
import unisource.tachi.host.WorkerLimits
import unisource.tachi.shim.HostFailures
import java.io.BufferedInputStream
import java.io.InputStream
import java.io.OutputStream
import java.util.ArrayDeque
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * The single Tachi worker (KTD1, KTD4): the desktop JVM process, the iOS
 * embedding (KTD11) and the Android `:source_runtime` service (KTD17), which
 * differ only in their [PackageRuntime] (how packages are prepared, loaded and
 * browsed) and [WorkerPlatform] (process identity, platform deadlines, artifact
 * rewrite). Reads protocol frames from [input], writes frames to [output] (and
 * nothing else), and hosts every loaded package in its own class loader.
 *
 * Concurrency: one operation at a time per package, enforced here even though
 * the supervisor already guarantees it; different packages run concurrently on
 * a fixed pool of [WorkerLimits.poolSize] threads (KTD25). Deadlines are the
 * supervisor's (plus iOS's native one); the worker answers `cancel` cooperatively by cancelling the
 * operation's coroutine, its package's HTTP calls and browser sessions, and
 * interrupting its thread.
 */
class Worker(
    input: InputStream,
    private val output: OutputStream,
    private val options: WorkerOptions,
    private val runtime: PackageRuntime,
) {
    private val reader = BufferedInputStream(input, 1 shl 16)
    private val writeLock = Any()

    @Volatile
    private var generation = -1L

    @Volatile
    private var maxFrameBytes = Wire.MAX_FRAME_BYTES

    /** The KTD25 limits this worker runs under (the supervisor's, when it passed them). */
    val limits: WorkerLimits get() = options.sizing.limits

    /**
     * The supervisor's interaction bound, from its latest `interaction.started` (protocol 1.3). Until one
     * arrives, host-driven pauses use this worker's own [WorkerLimits.interactionTimeoutMs].
     */
    @Volatile
    private var supervisorInteractionTimeoutMs: Long? = null

    private fun interactionBoundMs(): Long = supervisorInteractionTimeoutMs ?: limits.interactionTimeoutMs

    /**
     * How long an operation's browser session closes may hold its reply: the rule's measured
     * `browserCloseWaitMs` (storage deletion confirmed, KTD9). Without a measurement for this platform
     * (explicit limits, or a rule that predates it) the close is bounded only by the operation deadline.
     */
    val browserCloseWaitMs: Long get() = options.sizing.rule?.browserCloseWaitMs ?: limits.operationDeadlineMs

    private val threadIds = AtomicInteger()
    private val pool = ThreadPoolExecutor(
        options.sizing.limits.poolSize, options.sizing.limits.poolSize, 0, TimeUnit.MILLISECONDS, LinkedBlockingQueue(),
    ) { r -> Thread(r, "tachi-op-${threadIds.incrementAndGet()}").apply { isDaemon = true } }

    private val packages = WorkerPackageStore(runtime, options)
    private val queues = HashMap<String, ArrayDeque<OpTask>>()
    private val runningPackages = HashSet<String>()
    private val tasks = ConcurrentHashMap<String, OpTask>()
    private val reverse = ReverseRequestTracker()

    /** Browser hooks; set in init (the runtime may need this worker to build them). */
    val browser: WorkerBrowser

    inner class OpTask(val frame: Frame, val op: WorkerOp) : OperationContext {
        override val requestId: String get() = frame.id

        @Volatile
        override var sourceId: String? = null
        val packageId: String = frame.pkg!!

        @Volatile
        var thread: Thread? = null

        @Volatile
        var job: Job? = null

        /** The platform deadline of the running operation (KTD11; a no-op on desktop). */
        @Volatile
        var guard: OperationGuard? = null

        @Volatile
        override var isCancelled = false

        /** True between `interaction.started` and `interaction.ended` (protocol 1.3); guarded by [interactionLock]. */
        private var interacting = false

        /** Pauses held: the supervisor's interaction (at most one) plus host-driven ones ([pauseDeadline]). */
        private var pauses = 0
        private val interactionLock = Any()

        /**
         * `interaction.started`: pause the platform deadline, bounded by the supervisor's [timeoutMs]. The
         * supervisor sends one pair per operation however many shows overlap, so a repeated start is ignored
         * rather than counted. A host-driven pause already holding the deadline (a Cloudflare challenge pauses
         * before its show is sent) takes the supervisor's bound instead of keeping the worker's own.
         */
        fun interactionStarted(timeoutMs: Long?): Unit = synchronized(interactionLock) {
            if (interacting || finished) return
            interacting = true
            if (timeoutMs != null) supervisorInteractionTimeoutMs = timeoutMs
            if (pauses++ == 0) guard?.pause(interactionBoundMs()) else guard?.rebound(interactionBoundMs())
        }

        /** `interaction.ended`: resume the platform deadline. Never resumed on a show's `rres` alone. */
        fun interactionEnded(): Unit = synchronized(interactionLock) {
            if (!interacting) return
            interacting = false
            release()
        }

        override fun pauseDeadline(): Unit = synchronized(interactionLock) {
            if (!finished && pauses++ == 0) guard?.pause(interactionBoundMs())
        }

        override fun resumeDeadline(): Unit = synchronized(interactionLock) {
            release()
        }

        private fun release() {
            if (pauses == 0) return
            if (--pauses == 0) guard?.resume()
        }

        /** Set (under [writeLock]) once the reply is being written: no reverse request may follow it. */
        @Volatile
        var finished = false
        val hostFailures = java.util.concurrent.CopyOnWriteArrayList<Throwable>()
        private val warningSet = java.util.concurrent.CopyOnWriteArraySet<String>()

        override fun addWarning(warning: String) {
            warningSet += warning
        }

        override val warnings: List<String> get() = warningSet.toList()

        override fun recordHostFailure(failure: Throwable) {
            hostFailures += failure
        }

        /**
         * Attaches the platform deadline [newGuard] to this task under [interactionLock],
         * replaying any interaction pause or cancellation that arrived before [execute] reached
         * this point.
         */
        fun attachGuard(newGuard: OperationGuard): Unit = synchronized(interactionLock) {
            guard = newGuard
            if (pauses > 0) newGuard.pause(interactionBoundMs())
            if (isCancelled) newGuard.expireNow()
        }

        fun detachGuard(): Unit = synchronized(interactionLock) {
            guard = null
        }

        fun cancel() {
            synchronized(interactionLock) {
                isCancelled = true
                guard?.expireNow()
            }
            stopWork()
        }

        /** Stops the operation's host work cooperatively; also what a platform deadline calls. */
        fun stopWork() {
            job?.cancel()
            packages[packageId]?.pkg?.environment?.cancelActiveCalls()
            browser.cancelOperation(requestId)
            thread?.interrupt()
        }
    }

    init {
        HostInjekt.install()
        // Shims report host failures (unsupported API, browser capability) to the running operation.
        HostFailures.install(hostFailureSink)
        browser = runtime.attach(this)
    }

    /** Runs until `shutdown` or end of input. Returns the process exit code. */
    fun run(): Int {
        try {
            while (true) {
                val frame = try {
                    Wire.readFrame(reader, maxFrameBytes) ?: break
                } catch (e: ProtocolViolation) {
                    fatal("malformed frame: ${e.message}")
                    return 2
                } catch (e: java.io.EOFException) {
                    fatal("incomplete frame: ${e.message}")
                    return 2
                }
                if (generation >= 0 && frame.gen != generation) {
                    fatal("frame for generation ${frame.gen}, current generation is $generation")
                    return 2
                }
                if (!dispatch(frame)) return 0
            }
            return 0
        } finally {
            closeAll()
        }
    }

    private fun fatal(message: String) {
        System.err.println("[worker] protocol violation: $message")
    }

    /** Returns false when the worker should exit. */
    private fun dispatch(frame: Frame): Boolean {
        when (frame.t) {
            FrameType.REQ -> {
                val op = WorkerOp.fromWire(frame.op)
                when {
                    frame.op == null -> replyError(frame, WorkerError(ErrorCode.PROTOCOL_VIOLATION, "request has no op"))
                    op == WorkerOp.HANDSHAKE -> handshake(frame)
                    op == WorkerOp.SHUTDOWN -> {
                        closeAll()
                        reply(frame, ok = Wire.EMPTY_BYTES)
                        output.flush()
                        return false
                    }
                    generation < 0 -> replyError(frame, WorkerError(ErrorCode.PROTOCOL_VIOLATION, "handshake required first"))
                    op == null -> replyError(frame, WorkerError(ErrorCode.PROTOCOL_VIOLATION, "unknown operation ${frame.op}"))
                    op.perPackage && frame.pkg == null -> replyError(frame, WorkerError(ErrorCode.PROTOCOL_VIOLATION, "${op.wire} needs pkg"))
                    else -> enqueue(OpTask(frame, op))
                }
            }
            FrameType.CANCEL -> cancel(frame.id)
            FrameType.RRES -> reverse.complete(frame)
            // Events are handled here, on the frame reader, never on a thread that waits for an rres:
            // a held request may be what keeps the worker's own reverse request from being answered.
            FrameType.EVENT -> {
                val p = frame.payload ?: return true
                when (frame.op) {
                    WorkerEvent.BROWSER_MESSAGE -> browser.onMessage(p)
                    WorkerEvent.INTERACTION_STARTED -> Wire.decodeOrNull<InteractionStarted>(p)?.let { e ->
                        interactionTask(e.of)?.interactionStarted(e.timeoutMs)
                    }
                    WorkerEvent.INTERACTION_ENDED -> Wire.decodeOrNull<InteractionEnded>(p)?.let { e -> interactionTask(e.of)?.interactionEnded() }
                }
            }
            FrameType.RES, FrameType.RREQ, FrameType.UNSPECIFIED -> fatal("unexpected frame type ${frame.t} from supervisor")
        }
        return true
    }

    private fun interactionTask(of: String): OpTask? = tasks[of]

    private fun handshake(frame: Frame) {
        val p = frame.payload ?: return replyError(frame, WorkerError(ErrorCode.PROTOCOL_VIOLATION, "handshake needs a payload"))
        val request = try {
            Wire.decode<HandshakeRequest>(p, "handshake")
        } catch (e: ProtocolViolation) {
            return replyError(frame, WorkerError(ErrorCode.PROTOCOL_VIOLATION, e.message ?: "bad handshake"))
        }
        if (Wire.VERSION !in request.protocolVersions) {
            return replyError(frame, WorkerError(ErrorCode.PROTOCOL_VIOLATION, "supervisor offers ${request.protocolVersions}; worker speaks ${Wire.VERSION}"))
        }
        generation = frame.gen
        maxFrameBytes = if (request.maxFrameBytes > 0) minOf(request.maxFrameBytes, Wire.MAX_FRAME_BYTES.toLong()).toInt() else Wire.MAX_FRAME_BYTES
        val l = options.sizing.limits
        reply(
            frame,
            ok = Wire.encode(
                HandshakeResponse(
                    protocolVersion = Wire.VERSION,
                    worker = runtime.workerName,
                    workerVersion = WorkerOptions.WORKER_VERSION,
                    pid = options.platform.pid(),
                    capabilities = WorkerCapabilities(
                        apiFamilies = runtime.apiFamilies.sorted(),
                        browser = options.browser,
                    ),
                    limits = WorkerReportedLimits(
                        poolSize = l.poolSize,
                        operationDeadlineMs = l.operationDeadlineMs,
                        cancelGraceMs = l.cancelGraceMs,
                        interactionTimeoutMs = l.interactionTimeoutMs,
                        shutdownGraceMs = l.shutdownGraceMs,
                    ),
                    hostCompatibility = WorkerOptions.HOST_COMPATIBILITY,
                    platform = options.platform.name,
                    networkMode = options.networkMode,
                ),
            ),
        )
    }

    // --- per-package queueing --------------------------------------------------------------

    private fun enqueue(task: OpTask) {
        tasks[task.frame.id] = task
        synchronized(queues) {
            queues.getOrPut(task.packageId) { ArrayDeque() }.addLast(task)
            pump(task.packageId)
        }
    }

    /** Starts the package's next queued operation if none is running. Caller holds [queues]. */
    private fun pump(packageId: String) {
        if (packageId in runningPackages) return
        val next = queues[packageId]?.pollFirst() ?: return
        runningPackages += packageId
        pool.execute { execute(next) }
    }

    private fun cancel(id: String) {
        val task = tasks[id] ?: return
        var dequeued = false
        synchronized(queues) {
            dequeued = queues[task.packageId]?.remove(task) == true
        }
        if (dequeued) {
            task.isCancelled = true
            tasks.remove(id)
            replyError(task.frame, WorkerError(ErrorCode.CANCELLED, "cancelled before it started"))
        } else {
            task.cancel()
        }
    }

    private fun execute(task: OpTask) {
        task.thread = Thread.currentThread()
        val state = packages[task.packageId]
        val env = state?.pkg?.environment
        var ok: ByteArray? = null
        var error: WorkerError? = null
        var failure: Throwable? = null
        val guard = options.platform.enterOperation(Thread.currentThread(), task::stopWork)
        task.attachGuard(guard)
        try {
            if (task.isCancelled) throw WorkerError(ErrorCode.CANCELLED, "cancelled")
            env?.currentOperation = task
            val job = Job()
            task.job = job
            if (task.isCancelled) {
                job.cancel()
                throw WorkerError(ErrorCode.CANCELLED, "cancelled")
            }
            ok = runBlocking(job) {
                if (env != null) PackageScope.bind(env) { runOp(task) } else runOp(task)
            }
        } catch (t: Throwable) {
            failure = t
        } finally {
            // End the platform deadline before anything else runs on this thread: after close() no deadline
            // check can fire here, so mapping the error and writing the reply cannot be interrupted.
            guard.close()
            task.detachGuard()
            env?.currentOperation = null
            Thread.interrupted()
        }
        if (failure != null) {
            // A show that ended in interaction-required is the operation's failure even when the source then
            // waited out the deadline (protocol 1.3: the interaction bound is interaction-required, not timeout).
            val interaction = task.hostFailures.firstOrNull { (it as? HostOperationException)?.code == ErrorCode.INTERACTION_REQUIRED }
            error = if (guard.expired && !task.isCancelled && interaction == null) {
                WorkerError(ErrorCode.TIMEOUT, "operation stopped by its deadline", cause = failure)
            } else {
                mapError(failure, task)
            }
        }
        if (task.isCancelled) error = WorkerError(ErrorCode.CANCELLED, "cancelled")
        browser.closeSessionsOf(task.frame.id)
        synchronized(writeLock) {
            task.finished = true
            failReverseRequestsOf(task.frame.id)
        }
        browser.operationFinished(task.frame.id)
        tasks.remove(task.frame.id)
        if (error != null) replyError(task.frame, error) else reply(task.frame, ok = ok ?: Wire.EMPTY_BYTES)
        synchronized(queues) {
            runningPackages -= task.packageId
            pump(task.packageId)
        }
    }

    private suspend fun runOp(task: OpTask): ByteArray {
        val p = task.frame.payload ?: Wire.EMPTY_BYTES
        val state = if (task.op.requiresLoaded) requireLoaded(task.packageId) else null
        return when (task.op) {
            WorkerOp.ARTIFACT_PREPARE -> Wire.encode(prepare(Wire.decode(p, task.op.wire)))
            WorkerOp.PACKAGE_LOAD -> Wire.encode(load(task.packageId, Wire.decode(p, task.op.wire)))
            WorkerOp.PACKAGE_UNLOAD -> {
                packages.unload(task.packageId)
                Wire.EMPTY_BYTES
            }
            WorkerOp.SETTINGS_UPDATE -> {
                state!!.pkg.environment.replaceSettings(Wire.decode<SettingsUpdateRequest>(p, task.op.wire).settings.toHostSettings())
                Wire.EMPTY_BYTES
            }
            WorkerOp.SEARCH -> {
                val req = Wire.decode<SearchRequest>(p, task.op.wire)
                if (req.source.packageId.isEmpty() || req.source.sourceId.isEmpty()) {
                    throw ProtocolViolation("search is missing source packageId or sourceId")
                }
                task.sourceId = req.source.sourceId
                Wire.encode(state!!.ops.search(req))
            }
            WorkerOp.DETAILS -> {
                val req = Wire.decode<DetailsRequest>(p, task.op.wire)
                if (req.source.packageId.isEmpty() || req.source.sourceId.isEmpty() || req.ref.mangaId.isEmpty()) {
                    throw ProtocolViolation("details is missing required source or ref fields")
                }
                task.sourceId = req.source.sourceId
                Wire.encode(state!!.ops.details(req))
            }
            WorkerOp.BROWSE -> {
                val req = Wire.decode<BrowseRequest>(p, task.op.wire)
                if (req.source.packageId.isEmpty() || req.source.sourceId.isEmpty()) {
                    throw ProtocolViolation("browse is missing source packageId or sourceId")
                }
                task.sourceId = req.source.sourceId
                Wire.encode(state!!.ops.browse(req))
            }
            WorkerOp.PAGE_LIST -> {
                val req = Wire.decode<PageListRequest>(p, task.op.wire)
                if (req.source.packageId.isEmpty() || req.source.sourceId.isEmpty() || req.chapter.chapterId.isEmpty()) {
                    throw ProtocolViolation("page_list is missing required source or chapter fields")
                }
                task.sourceId = req.source.sourceId
                Wire.encode(state!!.ops.pageList(req))
            }
            WorkerOp.FILTERS -> {
                val req = Wire.decode<FiltersRequest>(p, task.op.wire)
                if (req.source.packageId.isEmpty() || req.source.sourceId.isEmpty()) {
                    throw ProtocolViolation("filters is missing source packageId or sourceId")
                }
                task.sourceId = req.source.sourceId
                Wire.encode(state!!.ops.filters(req))
            }
            WorkerOp.DISPOSE -> {
                val request = Wire.decode<DisposeRequest>(p, task.op.wire)
                task.sourceId = request.source.sourceId.ifEmpty { null }
                state!!.ops.dispose(request)
                if (request.handlesOrNull == null) browser.sourceSessionClosed(state.pkg.environment, request.source.sourceId)
                Wire.EMPTY_BYTES
            }
            WorkerOp.HANDSHAKE, WorkerOp.SHUTDOWN -> error("${task.op.wire} is answered on the frame reader")
        }
    }

    private fun requireLoaded(packageId: String): WorkerPackageStore.LoadedState =
        packages.requireLoaded(packageId)

    // --- operations --------------------------------------------------------------------------

    private fun prepare(request: ArtifactPrepareRequest): ArtifactPrepareResponse = packages.prepare(request)

    private fun load(packageId: String, request: PackageLoadRequest): PackageLoadResponse =
        packages.load(packageId, request)

    // --- reverse requests (KTD20) --------------------------------------------------------------

    /**
     * Sends a `host.browser.*` reverse request on behalf of the in-flight
     * operation [of]. Fails with `cancelled` if that operation has finished, so
     * no reverse request can ever follow its reply, and with
     * `capability-unavailable` if the supervisor negotiated a protocol minor
     * older than the operation ([HostBrowserOp.sinceMinor]).
     */
    fun reverseRequest(of: String, request: HostBrowserRequest): CompletableFuture<ByteArray> {
        val op = request.op
        synchronized(writeLock) {
            val task = tasks[of]
            if (task == null || task.finished || task.isCancelled) {
                return CompletableFuture<ByteArray>().apply {
                    completeExceptionally(WorkerError(ErrorCode.CANCELLED, "originating operation $of is no longer in flight"))
                }
            }
            val (id, future) = reverse.register(of)
            val frame = Frame(v = Wire.VERSION, t = FrameType.RREQ, id = id, gen = generation, op = op.wire, of = of, payload = request.toPayload())
            try {
                writeFrame(frame)
            } catch (t: Throwable) {
                reverse.fail(id, t)
            }
            return future
        }
    }

    private fun failReverseRequestsOf(of: String) {
        reverse.failAllFor(of)
    }

    // --- replies ---------------------------------------------------------------------------------

    private fun reply(request: Frame, ok: ByteArray) {
        val frame = Frame(v = Wire.VERSION, t = FrameType.RES, id = request.id, gen = generation, ok = ok)
        synchronized(writeLock) {
            val encoded = frame.encode()
            if (encoded.size > maxFrameBytes) {
                val errFrame = Frame(
                    v = Wire.VERSION,
                    t = FrameType.RES,
                    id = request.id,
                    gen = generation,
                    err = WorkerError(ErrorCode.SOURCE_ERROR, "reply of ${encoded.size} bytes exceeds the $maxFrameBytes-byte frame limit").toProto(),
                )
                Wire.writeLengthPrefixed(output, errFrame.encode())
            } else {
                Wire.writeLengthPrefixed(output, encoded)
            }
        }
    }

    private fun replyError(request: Frame, error: WorkerError) {
        synchronized(writeLock) {
            val frame = Frame(v = Wire.VERSION, t = FrameType.RES, id = request.id, gen = generation, err = error.toProto())
            val encoded = frame.encode()
            if (encoded.size > maxFrameBytes) {
                val budget = maxOf(64, maxFrameBytes - 256)
                val truncated = WorkerError(
                    error.code,
                    (error.message ?: error.code).take(budget) + " [truncated]",
                    error.operation,
                )
                val fallback = Frame(v = Wire.VERSION, t = FrameType.RES, id = request.id, gen = generation, err = truncated.toProto()).encode()
                if (fallback.size <= maxFrameBytes) {
                    Wire.writeLengthPrefixed(output, fallback)
                } else {
                    val minimal = Frame(
                        v = Wire.VERSION,
                        t = FrameType.RES,
                        id = request.id,
                        gen = generation,
                        err = WorkerError(error.code, "error reply exceeded $maxFrameBytes-byte frame limit").toProto(),
                    ).encode()
                    Wire.writeLengthPrefixed(output, minimal)
                }
            } else {
                Wire.writeLengthPrefixed(output, encoded)
            }
        }
    }

    private fun writeFrame(frame: Frame) {
        synchronized(writeLock) {
            val encoded = frame.encode()
            if (encoded.size > maxFrameBytes) {
                throw WorkerError(ErrorCode.SOURCE_ERROR, "frame ${frame.op ?: frame.t} of ${encoded.size} bytes exceeds the $maxFrameBytes-byte frame limit")
            }
            Wire.writeLengthPrefixed(output, encoded)
        }
    }

    private fun closeAll() {
        for (task in tasks.values) task.cancel()
        pool.shutdownNow()
        packages.closeAll()
    }

    companion object {
        private val hostFailureSink = java.util.function.Consumer<Throwable> { failure ->
            PackageScope.current()?.currentOperation?.recordHostFailure(failure)
        }

        /** Maps a failure to a protocol error (KTD4 error codes; distinct host errors per U3). */
        fun mapError(t: Throwable, task: OperationContext?): WorkerError {
            if (t is WorkerError) return t
            if (task?.isCancelled == true) return WorkerError(ErrorCode.CANCELLED, "cancelled")
            if (t is ArtifactException) return WorkerError(ErrorCode.ARTIFACT_INCOMPATIBLE, t.message ?: "artifact rejected", cause = t)
            if (t is UnsupportedApiException) return WorkerError(ErrorCode.UNSUPPORTED_API, t.message ?: "unsupported API", cause = t)
            if (t is ProtocolViolation) return WorkerError(ErrorCode.PROTOCOL_VIOLATION, t.message ?: "bad payload", cause = t)
            // A host failure recorded during the operation wins even if extension code wrapped it.
            val recorded = (task as? OpTask)?.hostFailures?.firstOrNull()
            for (candidate in listOfNotNull(recorded) + generateSequence(t) { it.cause }.take(16).toList()) {
                hostError(candidate)?.let { return it }
            }
            val root = generateSequence(t) { it.cause }.take(16).last()
            val message = if (root === t) "${t.javaClass.simpleName}: ${t.message}" else "${t.javaClass.simpleName}: ${t.message} (cause ${root.javaClass.simpleName}: ${root.message})"
            return WorkerError(ErrorCode.SOURCE_ERROR, message, cause = t)
        }

        private fun hostError(t: Throwable): WorkerError? = when (t) {
            is WorkerError -> t.takeIf { it.code != ErrorCode.CANCELLED }
            is HostOperationException -> WorkerError(t.code, t.message ?: t.code, t.operation, t)
            is unisource.tachi.shim.UnsupportedHostApi -> WorkerError(ErrorCode.CAPABILITY_UNAVAILABLE, t.message ?: "unsupported", "host.api:${t.api()}", t)
            is NoClassDefFoundError, is ClassNotFoundException -> {
                val name = (t.message ?: "").replace('/', '.').substringBefore(' ')
                if (HostOwnership.isHostOwned(name)) WorkerError(ErrorCode.CAPABILITY_UNAVAILABLE, "missing host class $name", "host.class:$name", t) else null
            }
            else -> null
        }
    }
}
