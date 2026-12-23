package unisource.tachi.host

import android.app.Application
import android.content.Context
import dev.mihon.injekt.patchInjekt
import eu.kanade.tachiyomi.network.JavaScriptEngine
import eu.kanade.tachiyomi.network.NetworkHelper
import kotlinx.serialization.json.Json
import uy.kohesive.injekt.Injekt
import uy.kohesive.injekt.api.InjektFactory
import uy.kohesive.injekt.api.InjektModule
import uy.kohesive.injekt.api.InjektRegistrar
import uy.kohesive.injekt.api.InjektScope
import uy.kohesive.injekt.api.TypeReference
import uy.kohesive.injekt.api.addFactory
import uy.kohesive.injekt.api.addSingleton
import uy.kohesive.injekt.sealInjekt

/**
 * Dependency injection for extensions (Injekt, as Mihon provides it).
 * Application, Context and NetworkHelper resolve to the calling package's
 * instances; Json matches Mihon's app configuration.
 *
 * Once installed, both the global [Injekt] reference and its registrar are
 * sealed so extension code cannot overwrite host factories, register forged
 * bindings, or reassign the global `Injekt` scope.
 */
object HostInjekt {
    @Volatile
    private var installed = false

    @Synchronized
    fun install() {
        if (installed) return
        patchInjekt()
        val registrar = Injekt.registrar
        val scope = InjektScope(registrar)
        scope.addFactory<Application> { PackageScope.require("Application").application }
        scope.addFactory<Context> { PackageScope.require("Context").application }
        scope.addFactory<NetworkHelper> { PackageScope.require("NetworkHelper").network }
        scope.addFactory<JavaScriptEngine> { JavaScriptEngine(PackageScope.require("JavaScriptEngine").application) }
        scope.addSingleton<Json>(
            Json {
                ignoreUnknownKeys = true
                explicitNulls = false
            },
        )
        sealInjekt(InjektScope(SealedInjektRegistrar(registrar)))
        installed = true
    }
}

/**
 * Read-only [InjektRegistrar] wrapper installed after [HostInjekt.install].
 * Delegates all lookups to [delegate] and rejects every mutating registration
 * call with [SecurityException].
 */
private class SealedInjektRegistrar(
    private val delegate: InjektRegistrar,
) : InjektRegistrar, InjektFactory by delegate {
    override fun <T : Any> hasFactory(forType: TypeReference<T>): Boolean =
        delegate.hasFactory(forType)

    override fun <T : Any> addSingleton(forType: TypeReference<T>, singleInstance: T): Unit =
        reject("addSingleton")

    override fun <R : Any> addSingletonFactory(forType: TypeReference<R>, factoryCalledOnce: () -> R): Unit =
        reject("addSingletonFactory")

    override fun <R : Any> addFactory(forType: TypeReference<R>, factoryCalledEveryTime: () -> R): Unit =
        reject("addFactory")

    override fun <R : Any> addPerThreadFactory(forType: TypeReference<R>, factoryCalledOncePerThread: () -> R): Unit =
        reject("addPerThreadFactory")

    override fun <R : Any, K : Any> addPerKeyFactory(forType: TypeReference<R>, factoryCalledPerKey: (K) -> R): Unit =
        reject("addPerKeyFactory")

    override fun <R : Any, K : Any> addPerThreadPerKeyFactory(forType: TypeReference<R>, factoryCalledPerKeyPerThread: (K) -> R): Unit =
        reject("addPerThreadPerKeyFactory")

    override fun <R : Any> addLoggerFactory(
        forLoggerType: TypeReference<R>,
        factoryByName: (String) -> R,
        factoryByClass: (Class<Any>) -> R,
    ): Unit = reject("addLoggerFactory")

    override fun <O : Any, T : O> addAlias(
        existingRegisteredType: TypeReference<T>,
        otherAncestorOrInterface: TypeReference<O>,
    ): Unit = reject("addAlias")

    override fun importModule(submodule: InjektModule): Unit =
        reject("importModule")

    private fun reject(operation: String): Nothing {
        throw SecurityException("Injekt registry is sealed; $operation is not permitted")
    }
}
