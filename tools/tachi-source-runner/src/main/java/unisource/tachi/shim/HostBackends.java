package unisource.tachi.shim;

import android.webkit.CookieManager;

/** Backends the worker installs once before loading any extension. */
public final class HostBackends {
    private static final Object LOCK = new Object();
    private static volatile WebViewBackend.Factory webViews;
    private static volatile CookieManager cookies;
    private static boolean installed;

    private HostBackends() { }

    public static void install(WebViewBackend.Factory webViewFactory, CookieManager cookieManager) {
        if (webViewFactory == null || cookieManager == null) {
            throw new IllegalArgumentException("HostBackends requires non-null webViewFactory and cookieManager");
        }
        synchronized (LOCK) {
            if (installed) {
                throw new SecurityException("HostBackends is already installed");
            }
            webViews = webViewFactory;
            cookies = cookieManager;
            installed = true;
        }
    }

    public static WebViewBackend.Factory webViews() {
        WebViewBackend.Factory f = webViews;
        if (f == null) throw new UnsupportedHostApi("android.webkit.WebView (no browser backend installed)");
        return f;
    }

    public static CookieManager cookies() {
        CookieManager c = cookies;
        if (c == null) throw new UnsupportedHostApi("android.webkit.CookieManager (no cookie backend installed)");
        return c;
    }
}

