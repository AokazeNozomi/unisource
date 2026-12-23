# Consumer R8 rules for apps that depend on source_runtime_android.

# --- Dart-only entry points -------------------------------------------------
# Only Dart (JNIgen bindings) references the facade types, by name and JNI
# signature, so R8 sees no callers. They carry @androidx.annotation.Keep; these
# rules repeat that so a missing annotation rule cannot strip them. The
# service is kept by its manifest entry.
-keep class com.aokazenozomi.unisource.tachi.TachiWorkerConnection { public *; }
-keep interface com.aokazenozomi.unisource.tachi.TachiWorkerListener { *; }
-keep class com.aokazenozomi.unisource.browser.AppForegroundMonitor { public *; }
-keep interface com.aokazenozomi.unisource.browser.AppForegroundListener { *; }

# Keep host-internal classes checked by HostOwnership.isHostInternal so R8
# release minification never renames classes relied upon by stack-based guards.
-keep class com.aokazenozomi.unisource.tachi.WorkerHost** { *; }
-keep class com.aokazenozomi.unisource.webview.ChallengeLauncher** { *; }
-keep class com.aokazenozomi.unisource.webview.ChallengeActivity** { *; }
-keep class unisource.tachi.** { *; }

# The extension host surface (Mihon source API, Kotlin, OkHttp, jsoup, ...)
# is kept by the :tachi_source_host module's own consumer rules.
