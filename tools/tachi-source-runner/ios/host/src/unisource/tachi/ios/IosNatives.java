package unisource.tachi.ios;

/**
 * Services implemented by the native dispatcher (`packages/source_runtime_ios/
 * src/source_runtime_ios.c`), bound with {@code RegisterNatives} when the VM
 * starts. No library is loaded: the image refuses JNI library loads from
 * anything but the class library (R18).
 */
final class IosNatives {
    private IosNatives() {}

    /** Output streams of a worker channel. */
    static final int STDOUT = 1;
    static final int STDERR = 2;

    /** Blocks until bytes from Dart arrive for {@code worker}; -1 once its input is closed or {@code token} is invalid. */
    static native int read(long worker, long token, byte[] buffer, int offset, int length);

    /** Hands bytes to Dart (listener callback; never blocks on the Dart isolate); ignores invalid {@code token}. */
    static native void write(long worker, long token, int stream, byte[] buffer, int offset, int length);
}
