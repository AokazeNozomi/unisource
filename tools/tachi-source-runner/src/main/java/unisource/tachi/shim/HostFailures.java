package unisource.tachi.shim;

import java.util.function.Consumer;

/**
 * Lets shims report a host-level failure (unsupported API, browser capability)
 * to the operation that is running, even when extension code later wraps or
 * swallows the exception. The worker installs the sink.
 */
public final class HostFailures {
    private static final Object LOCK = new Object();
    private static final Consumer<Throwable> NOOP = t -> { };
    private static volatile Consumer<Throwable> sink = NOOP;
    private static boolean installed;

    private HostFailures() { }

    public static void install(Consumer<Throwable> newSink) {
        if (newSink == null) {
            throw new IllegalArgumentException("HostFailures sink must not be null");
        }
        synchronized (LOCK) {
            if (installed) {
                if (sink == newSink) return;
                throw new SecurityException("HostFailures is already installed");
            }
            sink = newSink;
            installed = true;
        }
    }

    public static void record(Throwable failure) {
        sink.accept(failure);
    }
}

