package androidx.webkit;

/**
 * androidx.webkit.WebViewFeature for the desktop host (KTD20). Because the desktop host does not
 * ship {@code androidx.webkit.WebViewCompat}, no feature (including {@link #DOCUMENT_START_SCRIPT})
 * is advertised as supported.
 */
public final class WebViewFeature {
    public static final String DOCUMENT_START_SCRIPT = "DOCUMENT_START_SCRIPT";
    public static final String WEB_MESSAGE_LISTENER = "WEB_MESSAGE_LISTENER";
    public static final String USER_AGENT_METADATA = "USER_AGENT_METADATA";

    private WebViewFeature() { }

    public static boolean isFeatureSupported(String feature) {
        return false;
    }
}
