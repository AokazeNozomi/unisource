package unisource.tachi.protocol

import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong

/**
 * Tracks in-flight reverse (`rreq`) requests sent from a [Worker] to its
 * supervisor, matching incoming `rres` frames and cancelling pending requests
 * when their originating operation finishes.
 */
class ReverseRequestTracker {
    private class PendingReverse(val of: String, val future: CompletableFuture<ByteArray>)

    private val pending = ConcurrentHashMap<String, PendingReverse>()
    private val nextId = AtomicLong()

    /** Registers a new reverse request for originating operation [of], returning `(id, future)`. */
    fun register(of: String): Pair<String, CompletableFuture<ByteArray>> {
        val id = "r${nextId.incrementAndGet()}"
        val future = CompletableFuture<ByteArray>()
        pending[id] = PendingReverse(of, future)
        return id to future
    }

    /** Completes the reverse request referenced by an incoming `rres` [frame]. */
    fun complete(frame: Frame) {
        val entry = pending.remove(frame.id) ?: return
        when {
            frame.err != null -> entry.future.completeExceptionally(WorkerError.fromProto(frame.err))
            frame.ok != null -> entry.future.complete(frame.ok)
            else -> entry.future.completeExceptionally(WorkerError(ErrorCode.PROTOCOL_VIOLATION, "rres without ok or err"))
        }
    }

    /** Fails a single registered reverse request (for example when its frame cannot be sent). */
    fun fail(id: String, error: Throwable) {
        pending.remove(id)?.future?.completeExceptionally(error)
    }

    /** Fails every pending reverse request belonging to finished operation [of]. */
    fun failAllFor(of: String) {
        val it = pending.entries.iterator()
        while (it.hasNext()) {
            val (_, entry) = it.next()
            if (entry.of == of) {
                it.remove()
                entry.future.completeExceptionally(WorkerError(ErrorCode.CANCELLED, "originating operation finished"))
            }
        }
    }
}
