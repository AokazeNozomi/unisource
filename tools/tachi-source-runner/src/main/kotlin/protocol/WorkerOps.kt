package unisource.tachi.protocol

import unisource.tachi.extensions.ArtifactException
import unisource.tachi.extensions.HostOwnership
import unisource.tachi.extensions.UnsupportedApiException
import unisource.tachi.host.HostOperationException
import unisource.tachi.host.OperationContext
import java.io.OutputStream

/**
 * Pure operation dispatch, bounded-frame reply encoding, and error mapping
 * helpers used by [Worker].
 */
internal object WorkerOps {
    suspend fun runOp(
        task: Worker.OpTask,
        packages: WorkerPackageStore,
        browser: WorkerBrowser,
    ): ByteArray {
        val p = task.frame.payload ?: Wire.EMPTY_BYTES
        val state = if (task.op.requiresLoaded) packages.requireLoaded(task.packageId) else null
        return when (task.op) {
            WorkerOp.ARTIFACT_PREPARE -> Wire.encode(packages.prepare(Wire.decode(p, task.op.wire)))
            WorkerOp.PACKAGE_LOAD -> Wire.encode(packages.load(task.packageId, Wire.decode(p, task.op.wire)))
            WorkerOp.PACKAGE_UNLOAD -> {
                packages.unload(task.packageId)
                Wire.EMPTY_BYTES
            }
            WorkerOp.SETTINGS_UPDATE -> {
                state!!.pkg.environment.replaceSettings(
                    Wire.decode<SettingsUpdateRequest>(p, task.op.wire).settings.toHostSettings(),
                )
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
                if (request.handlesOrNull == null) {
                    browser.sourceSessionClosed(state.pkg.environment, request.source.sourceId)
                }
                Wire.EMPTY_BYTES
            }
            WorkerOp.HANDSHAKE, WorkerOp.SHUTDOWN -> error("${task.op.wire} is answered on the frame reader")
        }
    }

    fun writeReply(output: OutputStream, request: Frame, generation: Long, maxFrameBytes: Int, ok: ByteArray) {
        val frame = Frame(v = Wire.VERSION, t = FrameType.RES, id = request.id, gen = generation, ok = ok)
        val encoded = frame.encode()
        if (encoded.size > maxFrameBytes) {
            val errFrame = Frame(
                v = Wire.VERSION,
                t = FrameType.RES,
                id = request.id,
                gen = generation,
                err = WorkerError(
                    ErrorCode.SOURCE_ERROR,
                    "reply of ${encoded.size} bytes exceeds the $maxFrameBytes-byte frame limit",
                ).toProto(),
            )
            Wire.writeLengthPrefixed(output, errFrame.encode())
        } else {
            Wire.writeLengthPrefixed(output, encoded)
        }
    }

    fun writeErrorReply(output: OutputStream, request: Frame, generation: Long, maxFrameBytes: Int, error: WorkerError) {
        val frame = Frame(v = Wire.VERSION, t = FrameType.RES, id = request.id, gen = generation, err = error.toProto())
        val encoded = frame.encode()
        if (encoded.size > maxFrameBytes) {
            val budget = maxOf(64, maxFrameBytes - 256)
            val truncated = WorkerError(
                error.code,
                (error.message ?: error.code).take(budget) + " [truncated]",
                error.operation,
            )
            val fallback = Frame(
                v = Wire.VERSION,
                t = FrameType.RES,
                id = request.id,
                gen = generation,
                err = truncated.toProto(),
            ).encode()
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

    /** Maps a failure to a protocol error (KTD4 error codes; distinct host errors per U3). */
    fun mapError(t: Throwable, task: OperationContext?): WorkerError {
        if (t is WorkerError) return t
        if (task?.isCancelled == true) return WorkerError(ErrorCode.CANCELLED, "cancelled")
        if (t is ArtifactException) return WorkerError(ErrorCode.ARTIFACT_INCOMPATIBLE, t.message ?: "artifact rejected", cause = t)
        if (t is UnsupportedApiException) return WorkerError(ErrorCode.UNSUPPORTED_API, t.message ?: "unsupported API", cause = t)
        if (t is ProtocolViolation) return WorkerError(ErrorCode.PROTOCOL_VIOLATION, t.message ?: "bad payload", cause = t)
        // A host failure recorded during the operation wins even if extension code wrapped it.
        val recorded = (task as? Worker.OpTask)?.hostFailures?.firstOrNull()
        for (candidate in listOfNotNull(recorded) + generateSequence(t) { it.cause }.take(16).toList()) {
            hostError(candidate)?.let { return it }
        }
        val root = generateSequence(t) { it.cause }.take(16).last()
        val message = if (root === t) {
            "${t.javaClass.simpleName}: ${t.message}"
        } else {
            "${t.javaClass.simpleName}: ${t.message} (cause ${root.javaClass.simpleName}: ${root.message})"
        }
        return WorkerError(ErrorCode.SOURCE_ERROR, message, cause = t)
    }

    private fun hostError(t: Throwable): WorkerError? = when (t) {
        is WorkerError -> t.takeIf { it.code != ErrorCode.CANCELLED }
        is HostOperationException -> WorkerError(t.code, t.message ?: t.code, t.operation, t)
        is unisource.tachi.shim.UnsupportedHostApi -> WorkerError(
            ErrorCode.CAPABILITY_UNAVAILABLE,
            t.message ?: "unsupported",
            "host.api:${t.api()}",
            t,
        )
        is NoClassDefFoundError, is ClassNotFoundException -> {
            val name = (t.message ?: "").replace('/', '.').substringBefore(' ')
            if (HostOwnership.isHostOwned(name)) {
                WorkerError(ErrorCode.CAPABILITY_UNAVAILABLE, "missing host class $name", "host.class:$name", t)
            } else {
                null
            }
        }
        else -> null
    }
}
