package unisource.tachi.android

import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.ContextParams
import android.content.ContextWrapper
import android.content.Intent
import android.content.IntentFilter
import android.content.IntentSender
import android.content.ServiceConnection
import android.content.SharedPreferences
import android.content.res.Configuration
import android.database.DatabaseErrorHandler
import android.database.sqlite.SQLiteDatabase
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.UserHandle
import android.system.Os
import android.system.OsConstants
import android.view.Display
import androidx.annotation.RequiresApi
import dalvik.system.BaseDexClassLoader
import unisource.tachi.extensions.ArtifactException
import unisource.tachi.extensions.Digests
import unisource.tachi.extensions.HostApiClassLoader
import unisource.tachi.extensions.HostOwnership
import unisource.tachi.host.HostApplication
import unisource.tachi.host.PackageEnvironment
import unisource.tachi.host.PackageOwned
import unisource.tachi.host.PackageScope
import unisource.tachi.host.PackageStoragePaths
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.net.URL
import java.security.MessageDigest
import java.util.Collections
import java.util.Enumeration
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executor
import java.util.concurrent.atomic.AtomicLong

/**
 * Child-first class loader over an extension APK's original DEX (KTD17), the
 * ART counterpart of the desktop `PackageClassLoader`. Host-owned API
 * packages always come from the parent (this service's class loader), so
 * every package links against one copy of the source API, Kotlin, OkHttp,
 * jsoup and the Android framework; everything else in the APK wins over the
 * parent, so two packages may carry the same class names (bundled
 * `keiyoushi.*` helpers) without seeing each other's.
 */
class AndroidPackageClassLoader(
    val stagedApk: File,
    parent: ClassLoader,
    override val environment: PackageEnvironment,
    private val onWebViewClassLoaded: ((PackageEnvironment) -> Unit)? = null,
) : BaseDexClassLoader(
    stagedApk.absolutePath,
    null,
    null,
    wrapParent(parent, environment, onWebViewClassLoaded),
), PackageOwned {

    override fun loadClass(name: String, resolve: Boolean): Class<*> {
        if (HostOwnership.isBlocked(name)) throw ClassNotFoundException(name)
        if (isWebViewClass(name)) onWebViewClassLoaded?.invoke(environment)
        synchronized(this) {
            findLoadedClass(name)?.let { return it }
            if (HostOwnership.isHostOwned(name)) return parent.loadClass(name)
            return try {
                findClass(name)
            } catch (_: ClassNotFoundException) {
                parent.loadClass(name)
            }
        }
    }

    override fun getResource(name: String): URL? {
        if (HostOwnership.isBlockedResource(name)) return null
        return super.getResource(name)
    }

    override fun getResources(name: String): Enumeration<URL> {
        if (HostOwnership.isBlockedResource(name)) return Collections.emptyEnumeration()
        return super.getResources(name)
    }

    /** True if this loader defined [className] (it has been loaded from this APK). */
    fun defines(className: String): Boolean = findLoadedClass(className)?.classLoader === this

    companion object {
        private fun isWebViewClass(name: String): Boolean =
            name.startsWith("android.webkit.") || name.startsWith("androidx.webkit.")

        private fun wrapParent(
            parent: ClassLoader,
            environment: PackageEnvironment,
            onWebViewClassLoaded: ((PackageEnvironment) -> Unit)?,
        ): ClassLoader {
            if (parent is HostApiClassLoader && onWebViewClassLoaded == null) return parent
            val onClassLoaded: ((String) -> Unit)? = onWebViewClassLoaded?.let { cb ->
                { name -> if (isWebViewClass(name)) cb(environment) }
            }
            return HostApiClassLoader(parent, Any::class.java.classLoader, onClassLoaded)
        }
    }
}

/**
 * [PackageScope.StackResolver] for ART, which has no `StackWalker`: the
 * nearest stack frame whose class one live package loader defined, and only
 * one, names the package. Frames of classes several packages define (shared
 * helper names) are skipped as ambiguous.
 */
internal class AndroidPackageScope : PackageScope.StackResolver {
    private val loaders = CopyOnWriteArrayList<AndroidPackageClassLoader>()

    fun register(loader: AndroidPackageClassLoader) {
        PackageScope.requireDirectHostCaller("AndroidPackageScope.register", AndroidPackageScope::class.java)
        loaders += loader
    }

    fun unregister(environment: PackageEnvironment) {
        PackageScope.requireDirectHostCaller("AndroidPackageScope.unregister", AndroidPackageScope::class.java)
        loaders.removeAll { it.environment === environment }
    }

    fun liveLoaders(): Int = loaders.size

    override fun fromStack(): PackageEnvironment? {
        if (loaders.isEmpty()) return null
        for (frame in Thread.currentThread().stackTrace) {
            val name = frame.className
            if (HostOwnership.isHostOwned(name) || HostOwnership.isHostInternal(name) || name.startsWith("dalvik.") || name.startsWith("com.android.")) continue
            var match: AndroidPackageClassLoader? = null
            var ambiguous = false
            for (loader in loaders) {
                if (loader.defines(name)) {
                    if (match != null) ambiguous = true else match = loader
                }
            }
            if (match != null && !ambiguous) return match.environment
        }
        return null
    }
}

private fun deniedContextComponentApi(api: String): Nothing =
    throw SecurityException("$api is not permitted for extension contexts")

/**
 * Confined [ContextWrapper] used as the backing context for [AndroidHostApplication]
 * and for every derived context returned by `createConfigurationContext`,
 * `createDisplayContext`, `createContextForSplit`, `createAttributionContext`,
 * `createContext`, `createDeviceContext`, and `createWindowContext`.
 *
 * Enforces identical storage, in-memory preference, database, class-loader,
 * `applicationContext`/`baseContext`, and component restrictions so extension
 * code cannot escape confinement through any derived [Context].
 */
internal class ConfinedAndroidContext(
    base: Context,
    private val rootApp: AndroidHostApplication,
    private val environment: PackageEnvironment,
) : ContextWrapper(base) {
    private fun wrapDerived(derived: Context): Context =
        ConfinedAndroidContext(derived, rootApp, environment)

    override fun getPackageName(): String = rootApp.packageName

    override fun getClassLoader(): ClassLoader = rootApp.classLoader

    override fun getApplicationContext(): Context = rootApp

    /** Never expose the underlying unconfined service Context to extension code. */
    override fun getBaseContext(): Context = this

    override fun createConfigurationContext(overrideConfiguration: Configuration): Context =
        wrapDerived(super.createConfigurationContext(overrideConfiguration))

    override fun createDisplayContext(display: Display): Context =
        wrapDerived(super.createDisplayContext(display))

    override fun createContextForSplit(splitName: String?): Context =
        wrapDerived(super.createContextForSplit(splitName))

    @RequiresApi(Build.VERSION_CODES.R)
    override fun createAttributionContext(attributionTag: String?): Context =
        wrapDerived(super.createAttributionContext(attributionTag))

    @RequiresApi(Build.VERSION_CODES.S)
    override fun createContext(contextParams: ContextParams): Context =
        wrapDerived(super.createContext(contextParams))

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    override fun createDeviceContext(deviceId: Int): Context =
        wrapDerived(super.createDeviceContext(deviceId))

    @RequiresApi(Build.VERSION_CODES.R)
    override fun createWindowContext(type: Int, options: Bundle?): Context =
        wrapDerived(super.createWindowContext(type, options))

    @RequiresApi(Build.VERSION_CODES.S)
    override fun createWindowContext(display: Display, type: Int, options: Bundle?): Context =
        wrapDerived(super.createWindowContext(display, type, options))

    override fun createDeviceProtectedStorageContext(): Context = this

    override fun createPackageContext(packageName: String?, flags: Int): Context =
        deniedContextComponentApi("Context.createPackageContext")

    override fun startActivity(intent: Intent?) =
        deniedContextComponentApi("Context.startActivity")

    override fun startActivity(intent: Intent?, options: Bundle?) =
        deniedContextComponentApi("Context.startActivity")

    override fun startActivities(intents: Array<out Intent>?) =
        deniedContextComponentApi("Context.startActivities")

    override fun startActivities(intents: Array<out Intent>?, options: Bundle?) =
        deniedContextComponentApi("Context.startActivities")

    override fun startIntentSender(
        intent: IntentSender?,
        fillInIntent: Intent?,
        flagsMask: Int,
        flagsValues: Int,
        extraFlags: Int,
    ) = deniedContextComponentApi("Context.startIntentSender")

    override fun startIntentSender(
        intent: IntentSender?,
        fillInIntent: Intent?,
        flagsMask: Int,
        flagsValues: Int,
        extraFlags: Int,
        options: Bundle?,
    ) = deniedContextComponentApi("Context.startIntentSender")

    override fun startService(service: Intent?): ComponentName? =
        deniedContextComponentApi("Context.startService")

    override fun startForegroundService(service: Intent?): ComponentName? =
        deniedContextComponentApi("Context.startForegroundService")

    override fun stopService(name: Intent?): Boolean =
        deniedContextComponentApi("Context.stopService")

    override fun bindService(service: Intent, conn: ServiceConnection, flags: Int): Boolean =
        deniedContextComponentApi("Context.bindService")

    @RequiresApi(Build.VERSION_CODES.Q)
    override fun bindService(service: Intent, flags: Int, executor: Executor, conn: ServiceConnection): Boolean =
        deniedContextComponentApi("Context.bindService")

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    override fun bindService(service: Intent, conn: ServiceConnection, flags: BindServiceFlags): Boolean =
        deniedContextComponentApi("Context.bindService")

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    override fun bindService(
        service: Intent,
        flags: BindServiceFlags,
        executor: Executor,
        conn: ServiceConnection,
    ): Boolean = deniedContextComponentApi("Context.bindService")

    @RequiresApi(Build.VERSION_CODES.Q)
    override fun bindIsolatedService(
        service: Intent,
        flags: Int,
        instanceName: String,
        executor: Executor,
        conn: ServiceConnection,
    ): Boolean = deniedContextComponentApi("Context.bindIsolatedService")

    @RequiresApi(Build.VERSION_CODES.R)
    override fun bindServiceAsUser(
        service: Intent,
        conn: ServiceConnection,
        flags: Int,
        user: UserHandle,
    ): Boolean = deniedContextComponentApi("Context.bindServiceAsUser")

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    override fun bindServiceAsUser(
        service: Intent,
        conn: ServiceConnection,
        flags: BindServiceFlags,
        user: UserHandle,
    ): Boolean = deniedContextComponentApi("Context.bindServiceAsUser")

    override fun unbindService(conn: ServiceConnection) =
        deniedContextComponentApi("Context.unbindService")

    @RequiresApi(Build.VERSION_CODES.Q)
    override fun updateServiceGroup(conn: ServiceConnection, group: Int, importance: Int) =
        deniedContextComponentApi("Context.updateServiceGroup")

    override fun sendBroadcast(intent: Intent?) =
        deniedContextComponentApi("Context.sendBroadcast")

    override fun sendBroadcast(intent: Intent?, receiverPermission: String?) =
        deniedContextComponentApi("Context.sendBroadcast")

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    override fun sendBroadcast(intent: Intent, receiverPermission: String?, options: Bundle?) =
        deniedContextComponentApi("Context.sendBroadcast")

    override fun sendBroadcastAsUser(intent: Intent?, user: UserHandle?) =
        deniedContextComponentApi("Context.sendBroadcastAsUser")

    override fun sendBroadcastAsUser(intent: Intent?, user: UserHandle?, receiverPermission: String?) =
        deniedContextComponentApi("Context.sendBroadcastAsUser")

    override fun sendOrderedBroadcast(intent: Intent?, receiverPermission: String?) =
        deniedContextComponentApi("Context.sendOrderedBroadcast")

    override fun sendOrderedBroadcast(
        intent: Intent,
        receiverPermission: String?,
        resultReceiver: BroadcastReceiver?,
        scheduler: Handler?,
        initialCode: Int,
        initialData: String?,
        initialExtras: Bundle?,
    ) = deniedContextComponentApi("Context.sendOrderedBroadcast")

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    override fun sendOrderedBroadcast(intent: Intent, receiverPermission: String?, options: Bundle?) =
        deniedContextComponentApi("Context.sendOrderedBroadcast")

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    override fun sendOrderedBroadcast(
        intent: Intent,
        receiverPermission: String?,
        options: Bundle?,
        resultReceiver: BroadcastReceiver?,
        scheduler: Handler?,
        initialCode: Int,
        initialData: String?,
        initialExtras: Bundle?,
    ) = deniedContextComponentApi("Context.sendOrderedBroadcast")

    @RequiresApi(Build.VERSION_CODES.R)
    override fun sendOrderedBroadcast(
        intent: Intent,
        receiverPermission: String?,
        receiverAppOp: String?,
        resultReceiver: BroadcastReceiver?,
        scheduler: Handler?,
        initialCode: Int,
        initialData: String?,
        initialExtras: Bundle?,
    ) = deniedContextComponentApi("Context.sendOrderedBroadcast")

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    override fun sendOrderedBroadcast(
        intent: Intent,
        initialCode: Int,
        receiverPermission: String?,
        receiverAppOp: String?,
        resultReceiver: BroadcastReceiver?,
        scheduler: Handler?,
        initialData: String?,
        initialExtras: Bundle?,
        options: Bundle?,
    ) = deniedContextComponentApi("Context.sendOrderedBroadcast")

    override fun sendOrderedBroadcastAsUser(
        intent: Intent?,
        user: UserHandle?,
        receiverPermission: String?,
        resultReceiver: BroadcastReceiver?,
        scheduler: Handler?,
        initialCode: Int,
        initialData: String?,
        initialExtras: Bundle?,
    ) = deniedContextComponentApi("Context.sendOrderedBroadcastAsUser")

    @RequiresApi(Build.VERSION_CODES.R)
    override fun sendBroadcastWithMultiplePermissions(
        intent: Intent,
        receiverPermissions: Array<out String>,
    ) = deniedContextComponentApi("Context.sendBroadcastWithMultiplePermissions")

    override fun startInstrumentation(
        className: ComponentName,
        profileFile: String?,
        arguments: Bundle?,
    ): Boolean = deniedContextComponentApi("Context.startInstrumentation")

    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    override fun sendStickyBroadcast(intent: Intent?) =
        deniedContextComponentApi("Context.sendStickyBroadcast")

    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    @RequiresApi(Build.VERSION_CODES.S)
    override fun sendStickyBroadcast(intent: Intent, options: Bundle?) =
        deniedContextComponentApi("Context.sendStickyBroadcast")

    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    override fun sendStickyBroadcastAsUser(intent: Intent?, user: UserHandle?) =
        deniedContextComponentApi("Context.sendStickyBroadcastAsUser")

    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    override fun sendStickyOrderedBroadcast(
        intent: Intent?,
        resultReceiver: BroadcastReceiver?,
        scheduler: Handler?,
        initialCode: Int,
        initialData: String?,
        initialExtras: Bundle?,
    ) = deniedContextComponentApi("Context.sendStickyOrderedBroadcast")

    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    override fun sendStickyOrderedBroadcastAsUser(
        intent: Intent?,
        user: UserHandle?,
        resultReceiver: BroadcastReceiver?,
        scheduler: Handler?,
        initialCode: Int,
        initialData: String?,
        initialExtras: Bundle?,
    ) = deniedContextComponentApi("Context.sendStickyOrderedBroadcastAsUser")

    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    override fun removeStickyBroadcast(intent: Intent?) =
        deniedContextComponentApi("Context.removeStickyBroadcast")

    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    override fun removeStickyBroadcastAsUser(intent: Intent?, user: UserHandle?) =
        deniedContextComponentApi("Context.removeStickyBroadcastAsUser")

    override fun registerReceiver(receiver: BroadcastReceiver?, filter: IntentFilter?): Intent? =
        deniedContextComponentApi("Context.registerReceiver")

    override fun registerReceiver(receiver: BroadcastReceiver?, filter: IntentFilter?, flags: Int): Intent? =
        deniedContextComponentApi("Context.registerReceiver")

    override fun registerReceiver(
        receiver: BroadcastReceiver?,
        filter: IntentFilter?,
        broadcastPermission: String?,
        scheduler: Handler?,
    ): Intent? = deniedContextComponentApi("Context.registerReceiver")

    override fun registerReceiver(
        receiver: BroadcastReceiver?,
        filter: IntentFilter?,
        broadcastPermission: String?,
        scheduler: Handler?,
        flags: Int,
    ): Intent? = deniedContextComponentApi("Context.registerReceiver")

    override fun unregisterReceiver(receiver: BroadcastReceiver?) =
        deniedContextComponentApi("Context.unregisterReceiver")

    override fun getSharedPreferences(name: String, mode: Int): SharedPreferences =
        environment.preferences(name)

    override fun deleteSharedPreferences(name: String): Boolean =
        environment.deletePreferences(name)

    override fun moveSharedPreferencesFrom(sourceContext: Context, name: String): Boolean {
        throw UnsupportedOperationException("Context.moveSharedPreferencesFrom is not supported")
    }

    override fun getDataDir(): File = environment.stateDir.apply { mkdirs() }

    override fun getNoBackupFilesDir(): File =
        PackageStoragePaths.confinedDir(environment.stateDir, "no_backup", "Context.getNoBackupFilesDir")

    override fun getFilesDir(): File =
        PackageStoragePaths.confinedDir(environment.stateDir, "files", "Context.getFilesDir")

    override fun getCacheDir(): File =
        PackageStoragePaths.confinedDir(environment.stateDir, "cache", "Context.getCacheDir")

    override fun getCodeCacheDir(): File =
        PackageStoragePaths.confinedDir(environment.stateDir, "code_cache", "Context.getCodeCacheDir")

    override fun getDir(name: String, mode: Int): File {
        val safe = PackageStoragePaths.validateSegment(name, "Context.getDir")
        return PackageStoragePaths.confinedDir(environment.stateDir, "app_$safe", "Context.getDir")
    }

    override fun getExternalFilesDir(type: String?): File {
        val root = PackageStoragePaths.confinedDir(environment.stateDir, "external_files", "Context.getExternalFilesDir")
        return if (type.isNullOrEmpty()) root else PackageStoragePaths.confinedDir(root, type, "Context.getExternalFilesDir")
    }

    override fun getExternalFilesDirs(type: String?): Array<File> = arrayOf(getExternalFilesDir(type))

    override fun getExternalCacheDir(): File =
        PackageStoragePaths.confinedDir(environment.stateDir, "external_cache", "Context.getExternalCacheDir")

    override fun getExternalCacheDirs(): Array<File> = arrayOf(getExternalCacheDir())

    override fun getObbDir(): File =
        PackageStoragePaths.confinedDir(environment.stateDir, "obb", "Context.getObbDir")

    override fun getObbDirs(): Array<File> = arrayOf(getObbDir())

    @Suppress("DEPRECATION")
    override fun getExternalMediaDirs(): Array<File> =
        arrayOf(PackageStoragePaths.confinedDir(environment.stateDir, "external_media", "Context.getExternalMediaDirs"))

    override fun getFileStreamPath(name: String): File =
        PackageStoragePaths.confinedFile(filesDir, name, "Context.getFileStreamPath")

    override fun openFileInput(name: String): FileInputStream =
        FileInputStream(PackageStoragePaths.confinedFile(filesDir, name, "Context.openFileInput"))

    override fun openFileOutput(name: String, mode: Int): FileOutputStream =
        FileOutputStream(
            PackageStoragePaths.confinedFile(filesDir, name, "Context.openFileOutput"),
            (mode and MODE_APPEND) != 0,
        )

    override fun deleteFile(name: String): Boolean =
        PackageStoragePaths.confinedFile(filesDir, name, "Context.deleteFile").delete()

    override fun fileList(): Array<String> = filesDir.list() ?: emptyArray()

    override fun getDatabasePath(name: String): File {
        throw UnsupportedOperationException("Context.getDatabasePath is not supported")
    }

    override fun openOrCreateDatabase(
        name: String,
        mode: Int,
        factory: SQLiteDatabase.CursorFactory?,
    ): SQLiteDatabase {
        throw UnsupportedOperationException("Context.openOrCreateDatabase is not supported")
    }

    override fun openOrCreateDatabase(
        name: String,
        mode: Int,
        factory: SQLiteDatabase.CursorFactory?,
        errorHandler: DatabaseErrorHandler?,
    ): SQLiteDatabase {
        throw UnsupportedOperationException("Context.openOrCreateDatabase is not supported")
    }

    override fun deleteDatabase(name: String): Boolean {
        throw UnsupportedOperationException("Context.deleteDatabase is not supported")
    }

    override fun databaseList(): Array<String> = emptyArray()

    override fun moveDatabaseFrom(sourceContext: Context, name: String): Boolean {
        throw UnsupportedOperationException("Context.moveDatabaseFrom is not supported")
    }
}

/**
 * The Application a package receives on Android: a real [android.content.ContextWrapper]
 * over a [ConfinedAndroidContext] wrapping the service context, so framework code
 * (WebView, system services, resources, the main looper) works, while preferences
 * stay the package's in-memory stores (KTD9: never the framework's file-backed
 * SharedPreferences), caches and files stay in the package's private state directory,
 * derived contexts stay confined, and component/IPC APIs are blocked.
 */
class AndroidHostApplication(environment: PackageEnvironment, base: Context) : HostApplication(environment) {
    private val hostPackageName: String = base.packageName
    private val confined: ConfinedAndroidContext = ConfinedAndroidContext(base, this, environment)

    init {
        attachBaseContext(confined)
    }

    /** The app's real package name: framework code (WebView data directories, PreferenceManager) needs it. */
    override fun getPackageName(): String = hostPackageName

    /** Never expose the underlying unconfined service Context to extension code. */
    override fun getBaseContext(): Context = this

    override fun createConfigurationContext(overrideConfiguration: Configuration): Context =
        confined.createConfigurationContext(overrideConfiguration)

    override fun createDisplayContext(display: Display): Context =
        confined.createDisplayContext(display)

    override fun createContextForSplit(splitName: String?): Context =
        confined.createContextForSplit(splitName)

    @RequiresApi(Build.VERSION_CODES.R)
    override fun createAttributionContext(attributionTag: String?): Context =
        confined.createAttributionContext(attributionTag)

    @RequiresApi(Build.VERSION_CODES.S)
    override fun createContext(contextParams: ContextParams): Context =
        confined.createContext(contextParams)

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    override fun createDeviceContext(deviceId: Int): Context =
        confined.createDeviceContext(deviceId)

    @RequiresApi(Build.VERSION_CODES.R)
    override fun createWindowContext(type: Int, options: Bundle?): Context =
        confined.createWindowContext(type, options)

    @RequiresApi(Build.VERSION_CODES.S)
    override fun createWindowContext(display: Display, type: Int, options: Bundle?): Context =
        confined.createWindowContext(display, type, options)

    override fun createDeviceProtectedStorageContext(): Context = this

    override fun createPackageContext(packageName: String?, flags: Int): Context =
        deniedContextComponentApi("Context.createPackageContext")

    override fun startActivity(intent: Intent?) =
        deniedContextComponentApi("Context.startActivity")

    override fun startActivity(intent: Intent?, options: Bundle?) =
        deniedContextComponentApi("Context.startActivity")

    override fun startActivities(intents: Array<out Intent>?) =
        deniedContextComponentApi("Context.startActivities")

    override fun startActivities(intents: Array<out Intent>?, options: Bundle?) =
        deniedContextComponentApi("Context.startActivities")

    override fun startIntentSender(
        intent: IntentSender?,
        fillInIntent: Intent?,
        flagsMask: Int,
        flagsValues: Int,
        extraFlags: Int,
    ) = deniedContextComponentApi("Context.startIntentSender")

    override fun startIntentSender(
        intent: IntentSender?,
        fillInIntent: Intent?,
        flagsMask: Int,
        flagsValues: Int,
        extraFlags: Int,
        options: Bundle?,
    ) = deniedContextComponentApi("Context.startIntentSender")

    override fun startService(service: Intent?): ComponentName? =
        deniedContextComponentApi("Context.startService")

    override fun startForegroundService(service: Intent?): ComponentName? =
        deniedContextComponentApi("Context.startForegroundService")

    override fun stopService(name: Intent?): Boolean =
        deniedContextComponentApi("Context.stopService")

    override fun bindService(service: Intent, conn: ServiceConnection, flags: Int): Boolean =
        deniedContextComponentApi("Context.bindService")

    @RequiresApi(Build.VERSION_CODES.Q)
    override fun bindService(service: Intent, flags: Int, executor: Executor, conn: ServiceConnection): Boolean =
        deniedContextComponentApi("Context.bindService")

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    override fun bindService(service: Intent, conn: ServiceConnection, flags: BindServiceFlags): Boolean =
        deniedContextComponentApi("Context.bindService")

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    override fun bindService(
        service: Intent,
        flags: BindServiceFlags,
        executor: Executor,
        conn: ServiceConnection,
    ): Boolean = deniedContextComponentApi("Context.bindService")

    @RequiresApi(Build.VERSION_CODES.Q)
    override fun bindIsolatedService(
        service: Intent,
        flags: Int,
        instanceName: String,
        executor: Executor,
        conn: ServiceConnection,
    ): Boolean = deniedContextComponentApi("Context.bindIsolatedService")

    @RequiresApi(Build.VERSION_CODES.R)
    override fun bindServiceAsUser(
        service: Intent,
        conn: ServiceConnection,
        flags: Int,
        user: UserHandle,
    ): Boolean = deniedContextComponentApi("Context.bindServiceAsUser")

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    override fun bindServiceAsUser(
        service: Intent,
        conn: ServiceConnection,
        flags: BindServiceFlags,
        user: UserHandle,
    ): Boolean = deniedContextComponentApi("Context.bindServiceAsUser")

    override fun unbindService(conn: ServiceConnection) =
        deniedContextComponentApi("Context.unbindService")

    @RequiresApi(Build.VERSION_CODES.Q)
    override fun updateServiceGroup(conn: ServiceConnection, group: Int, importance: Int) =
        deniedContextComponentApi("Context.updateServiceGroup")

    override fun sendBroadcast(intent: Intent?) =
        deniedContextComponentApi("Context.sendBroadcast")

    override fun sendBroadcast(intent: Intent?, receiverPermission: String?) =
        deniedContextComponentApi("Context.sendBroadcast")

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    override fun sendBroadcast(intent: Intent, receiverPermission: String?, options: Bundle?) =
        deniedContextComponentApi("Context.sendBroadcast")

    override fun sendBroadcastAsUser(intent: Intent?, user: UserHandle?) =
        deniedContextComponentApi("Context.sendBroadcastAsUser")

    override fun sendBroadcastAsUser(intent: Intent?, user: UserHandle?, receiverPermission: String?) =
        deniedContextComponentApi("Context.sendBroadcastAsUser")

    override fun sendOrderedBroadcast(intent: Intent?, receiverPermission: String?) =
        deniedContextComponentApi("Context.sendOrderedBroadcast")

    override fun sendOrderedBroadcast(
        intent: Intent,
        receiverPermission: String?,
        resultReceiver: BroadcastReceiver?,
        scheduler: Handler?,
        initialCode: Int,
        initialData: String?,
        initialExtras: Bundle?,
    ) = deniedContextComponentApi("Context.sendOrderedBroadcast")

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    override fun sendOrderedBroadcast(intent: Intent, receiverPermission: String?, options: Bundle?) =
        deniedContextComponentApi("Context.sendOrderedBroadcast")

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    override fun sendOrderedBroadcast(
        intent: Intent,
        receiverPermission: String?,
        options: Bundle?,
        resultReceiver: BroadcastReceiver?,
        scheduler: Handler?,
        initialCode: Int,
        initialData: String?,
        initialExtras: Bundle?,
    ) = deniedContextComponentApi("Context.sendOrderedBroadcast")

    @RequiresApi(Build.VERSION_CODES.R)
    override fun sendOrderedBroadcast(
        intent: Intent,
        receiverPermission: String?,
        receiverAppOp: String?,
        resultReceiver: BroadcastReceiver?,
        scheduler: Handler?,
        initialCode: Int,
        initialData: String?,
        initialExtras: Bundle?,
    ) = deniedContextComponentApi("Context.sendOrderedBroadcast")

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    override fun sendOrderedBroadcast(
        intent: Intent,
        initialCode: Int,
        receiverPermission: String?,
        receiverAppOp: String?,
        resultReceiver: BroadcastReceiver?,
        scheduler: Handler?,
        initialData: String?,
        initialExtras: Bundle?,
        options: Bundle?,
    ) = deniedContextComponentApi("Context.sendOrderedBroadcast")

    override fun sendOrderedBroadcastAsUser(
        intent: Intent?,
        user: UserHandle?,
        receiverPermission: String?,
        resultReceiver: BroadcastReceiver?,
        scheduler: Handler?,
        initialCode: Int,
        initialData: String?,
        initialExtras: Bundle?,
    ) = deniedContextComponentApi("Context.sendOrderedBroadcastAsUser")

    @RequiresApi(Build.VERSION_CODES.R)
    override fun sendBroadcastWithMultiplePermissions(
        intent: Intent,
        receiverPermissions: Array<out String>,
    ) = deniedContextComponentApi("Context.sendBroadcastWithMultiplePermissions")

    override fun startInstrumentation(
        className: ComponentName,
        profileFile: String?,
        arguments: Bundle?,
    ): Boolean = deniedContextComponentApi("Context.startInstrumentation")

    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    override fun sendStickyBroadcast(intent: Intent?) =
        deniedContextComponentApi("Context.sendStickyBroadcast")

    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    @RequiresApi(Build.VERSION_CODES.S)
    override fun sendStickyBroadcast(intent: Intent, options: Bundle?) =
        deniedContextComponentApi("Context.sendStickyBroadcast")

    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    override fun sendStickyBroadcastAsUser(intent: Intent?, user: UserHandle?) =
        deniedContextComponentApi("Context.sendStickyBroadcastAsUser")

    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    override fun sendStickyOrderedBroadcast(
        intent: Intent?,
        resultReceiver: BroadcastReceiver?,
        scheduler: Handler?,
        initialCode: Int,
        initialData: String?,
        initialExtras: Bundle?,
    ) = deniedContextComponentApi("Context.sendStickyOrderedBroadcast")

    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    override fun sendStickyOrderedBroadcastAsUser(
        intent: Intent?,
        user: UserHandle?,
        resultReceiver: BroadcastReceiver?,
        scheduler: Handler?,
        initialCode: Int,
        initialData: String?,
        initialExtras: Bundle?,
    ) = deniedContextComponentApi("Context.sendStickyOrderedBroadcastAsUser")

    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    override fun removeStickyBroadcast(intent: Intent?) =
        deniedContextComponentApi("Context.removeStickyBroadcast")

    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    override fun removeStickyBroadcastAsUser(intent: Intent?, user: UserHandle?) =
        deniedContextComponentApi("Context.removeStickyBroadcastAsUser")

    override fun registerReceiver(receiver: BroadcastReceiver?, filter: IntentFilter?): Intent? =
        deniedContextComponentApi("Context.registerReceiver")

    override fun registerReceiver(receiver: BroadcastReceiver?, filter: IntentFilter?, flags: Int): Intent? =
        deniedContextComponentApi("Context.registerReceiver")

    override fun registerReceiver(
        receiver: BroadcastReceiver?,
        filter: IntentFilter?,
        broadcastPermission: String?,
        scheduler: Handler?,
    ): Intent? = deniedContextComponentApi("Context.registerReceiver")

    override fun registerReceiver(
        receiver: BroadcastReceiver?,
        filter: IntentFilter?,
        broadcastPermission: String?,
        scheduler: Handler?,
        flags: Int,
    ): Intent? = deniedContextComponentApi("Context.registerReceiver")

    override fun unregisterReceiver(receiver: BroadcastReceiver?) =
        deniedContextComponentApi("Context.unregisterReceiver")

    override fun getDataDir(): File = confined.dataDir

    override fun getNoBackupFilesDir(): File = confined.noBackupFilesDir

    override fun getFilesDir(): File = confined.filesDir

    override fun getCacheDir(): File = confined.cacheDir

    override fun getCodeCacheDir(): File = confined.codeCacheDir

    override fun getDir(name: String, mode: Int): File = confined.getDir(name, mode)

    override fun getExternalFilesDir(type: String?): File = confined.getExternalFilesDir(type)

    override fun getExternalFilesDirs(type: String?): Array<File> = confined.getExternalFilesDirs(type)

    override fun getExternalCacheDir(): File = confined.externalCacheDir

    override fun getExternalCacheDirs(): Array<File> = confined.externalCacheDirs

    override fun getObbDir(): File = confined.obbDir

    override fun getObbDirs(): Array<File> = confined.obbDirs

    @Suppress("DEPRECATION")
    override fun getExternalMediaDirs(): Array<File> = confined.externalMediaDirs

    override fun getFileStreamPath(name: String): File = confined.getFileStreamPath(name)

    override fun openFileInput(name: String): FileInputStream = confined.openFileInput(name)

    override fun openFileOutput(name: String, mode: Int): FileOutputStream = confined.openFileOutput(name, mode)

    override fun deleteFile(name: String): Boolean = confined.deleteFile(name)

    override fun fileList(): Array<String> = confined.fileList()

    override fun deleteSharedPreferences(name: String): Boolean = confined.deleteSharedPreferences(name)

    override fun moveSharedPreferencesFrom(sourceContext: Context, name: String): Boolean =
        confined.moveSharedPreferencesFrom(sourceContext, name)

    override fun getDatabasePath(name: String): File = confined.getDatabasePath(name)

    override fun openOrCreateDatabase(
        name: String,
        mode: Int,
        factory: SQLiteDatabase.CursorFactory?,
    ): SQLiteDatabase = confined.openOrCreateDatabase(name, mode, factory)

    override fun openOrCreateDatabase(
        name: String,
        mode: Int,
        factory: SQLiteDatabase.CursorFactory?,
        errorHandler: DatabaseErrorHandler?,
    ): SQLiteDatabase = confined.openOrCreateDatabase(name, mode, factory, errorHandler)

    override fun deleteDatabase(name: String): Boolean = confined.deleteDatabase(name)

    override fun databaseList(): Array<String> = confined.databaseList()

    override fun moveDatabaseFrom(sourceContext: Context, name: String): Boolean =
        confined.moveDatabaseFrom(sourceContext, name)
}

/**
 * Private, read-only staging for admitted APKs (Android 14 dynamic code
 * loading order): the file is created in no-backup storage and marked
 * read-only through its path before any byte is written; the bytes go
 * through the descriptor that was already open, are synced, and are digested
 * on the way. A staged artifact is never writable by path, on any API level.
 */
class ArtifactStagingArea(context: Context) {
    val directory: File = File(context.noBackupFilesDir, "source_runtime/staged").apply { mkdirs() }
    private val ids = AtomicLong()

    /** Removes everything staged by an earlier process (a killed service leaves its copies). */
    fun clear() {
        // Includes ART's oat/ directory for previously loaded secondary DEX.
        directory.listFiles()?.forEach { it.setWritable(true); it.deleteRecursively() }
    }

    /**
     * Copies [source] into staging as a new read-only file and returns it.
     * Fails (and removes the copy) unless its digest is [expectedSha256].
     */
    fun stage(source: File, expectedSha256: String): File {
        val target = File(directory, "${expectedSha256.take(16)}-${ids.incrementAndGet()}.apk")
        target.delete()
        val digest = MessageDigest.getInstance("SHA-256")
        try {
            FileOutputStream(target).use { out ->
                check(target.setReadOnly()) { "could not mark ${target.name} read-only" }
                FileInputStream(source).use { input ->
                    val buffer = ByteArray(64 * 1024)
                    while (true) {
                        val n = input.read(buffer)
                        if (n < 0) break
                        digest.update(buffer, 0, n)
                        out.write(buffer, 0, n)
                    }
                }
                out.fd.sync()
            }
            val actual = digest.digest().joinToString("") { "%02x".format(it) }
            if (!actual.equals(expectedSha256, ignoreCase = true)) {
                throw ArtifactException("staged copy digest $actual does not match $expectedSha256")
            }
            requireLoadable(target, expectedSha256)
            return target
        } catch (t: Throwable) {
            target.delete()
            throw t
        }
    }

    /**
     * Refuses a path outside private staging, a file with any write bit or
     * writable by this process, and a digest mismatch, before any class loader
     * exists (checked on every API level, not only where ART enforces it).
     */
    fun requireLoadable(file: File, expectedSha256: String) {
        if (file.canonicalFile.parentFile != directory.canonicalFile) throw ArtifactException("${file.name} is outside private staging")
        val mode = Os.stat(file.absolutePath).st_mode
        val writeBits = OsConstants.S_IWUSR or OsConstants.S_IWGRP or OsConstants.S_IWOTH
        if ((mode and writeBits) != 0 || file.canWrite()) throw ArtifactException("${file.name} is writable; refusing to load mutable code")
        Digests.requireSha256(file, expectedSha256, "Staged APK")
    }

    fun release(file: File) {
        file.delete()
    }
}
