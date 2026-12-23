package unisource.tachi.ios;

import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.TimeUnit;
import unisource.tachi.protocol.ArtifactRewrite;
import unisource.tachi.protocol.DeadlineTimer;
import unisource.tachi.protocol.OperationGuard;
import unisource.tachi.protocol.PausableDeadline;
import unisource.tachi.protocol.WorkerPlatform;

/**
 * The shared worker's iOS platform hooks (U9; KTD11, KTD12).
 *
 * Operations run under a Java {@link PausableDeadline} timer that interrupts
 * the worker thread and runs the cooperative cancel callback (ending OkHttp
 * calls and browser waits) when the deadline expires, pausing across
 * interactive browser challenges.
 */
final class IosPlatform implements WorkerPlatform {
    private static final ScheduledExecutorService TIMERS = Executors.newSingleThreadScheduledExecutor(r -> {
        Thread t = new Thread(r, "srt-ios-deadlines");
        t.setDaemon(true);
        return t;
    });

    private final long deadlineMillis;

    IosPlatform(long deadlineMillis) {
        this.deadlineMillis = deadlineMillis;
    }

    @Override
    public String getName() {
        return "ios";
    }

    @Override
    public Long pid() {
        return null;
    }

    @Override
    public ArtifactRewrite getArtifactRewrite() {
        return null;
    }

    @Override
    public OperationGuard enterOperation(Thread thread, Runnable onExpire) {
        return new PausableDeadline(deadlineMillis, new JavaTimer(thread, onExpire), System::nanoTime);
    }

    private static final class JavaTimer implements DeadlineTimer {
        private final Thread thread;
        private final Runnable onExpire;
        private Span current;

        JavaTimer(Thread thread, Runnable onExpire) {
            this.thread = thread;
            this.onExpire = onExpire;
        }

        private final class Span {
            boolean disarmed;
            boolean fired;
            ScheduledFuture<?> future;

            void run() {
                synchronized (JavaTimer.this) {
                    if (disarmed || fired) return;
                    fired = true;
                    // Interrupt and run cooperative cancellation while holding the monitor
                    // so once disarm() returns, this span can never affect a later operation.
                    thread.interrupt();
                    onExpire.run();
                }
            }
        }

        @Override
        public synchronized void arm(long ms) {
            if (current != null) {
                current.disarmed = true;
                if (current.future != null) current.future.cancel(false);
            }
            Span s = new Span();
            current = s;
            s.future = TIMERS.schedule(s::run, Math.max(0L, ms), TimeUnit.MILLISECONDS);
        }

        @Override
        public synchronized boolean disarm() {
            Span s = current;
            if (s == null) return false;
            current = null;
            s.disarmed = true;
            if (s.future != null) {
                s.future.cancel(false);
                s.future = null;
            }
            return s.fired;
        }

        @Override
        public synchronized void fireNow() {
            Span s = current;
            if (s == null || s.disarmed) return;
            if (s.future != null) {
                s.future.cancel(false);
                s.future = null;
            }
            TIMERS.execute(s::run);
        }
    }
}
