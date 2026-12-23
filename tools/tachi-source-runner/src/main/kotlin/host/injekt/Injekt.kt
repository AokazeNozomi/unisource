package uy.kohesive.injekt

import unisource.tachi.host.PackageScope
import uy.kohesive.injekt.api.InjektScope
import uy.kohesive.injekt.api.InjektScopedMain
import uy.kohesive.injekt.api.fullType
import uy.kohesive.injekt.api.get
import uy.kohesive.injekt.api.logger
import uy.kohesive.injekt.registry.default.DefaultRegistrar
import kotlin.reflect.KClass

private val injektLock = Any()

@Volatile
private var currentInjekt: InjektScope = InjektScope(DefaultRegistrar())

@Volatile
private var injektSealed: Boolean = false

/**
 * Global Injekt scope (API-compatible replacement for `uy.kohesive.injekt:injekt-core`).
 *
 * Only host-internal code may reassign [Injekt], and once [sealInjekt] is called
 * during [unisource.tachi.host.HostInjekt.install], every reassignment attempt
 * (including `dev.mihon.injekt.patchInjekt()`) fails with [SecurityException].
 */
var Injekt: InjektScope
    get() = currentInjekt
    set(value) {
        synchronized(injektLock) {
            if (injektSealed) {
                throw SecurityException("Injekt is sealed and cannot be reassigned")
            }
            PackageScope.requireHostCaller("uy.kohesive.injekt.Injekt")
            currentInjekt = value
        }
    }

internal fun sealInjekt(scope: InjektScope) {
    synchronized(injektLock) {
        PackageScope.requireHostCaller("uy.kohesive.injekt.Injekt")
        if (injektSealed) {
            throw SecurityException("Injekt is already sealed")
        }
        currentInjekt = scope
        injektSealed = true
    }
}

abstract class InjektMain : InjektScopedMain(Injekt)

inline fun <reified T : Any> injectLazy(): Lazy<T> =
    lazy { Injekt.get(fullType<T>()) }

inline fun <reified T : Any> injectValue(): Lazy<T> =
    lazyOf(Injekt.get(fullType<T>()))

inline fun <reified T : Any> injectLazy(key: Any): Lazy<T> =
    lazy { Injekt.get(fullType<T>(), key) }

inline fun <reified T : Any> injectValue(key: Any): Lazy<T> =
    lazyOf(Injekt.get(fullType<T>(), key))

inline fun <reified R : Any, reified T : Any> R.injectLogger(): Lazy<T> =
    lazy { Injekt.logger(fullType<T>(), R::class.java) }

inline fun <reified T : Any, O : Any> injectLogger(forClass: KClass<O>): Lazy<T> =
    lazy { Injekt.logger(fullType<T>(), forClass.java) }

inline fun <reified T : Any, O : Any> injectLogger(forClass: Class<O>): Lazy<T> =
    lazy { Injekt.logger(fullType<T>(), forClass) }

inline fun <reified T : Any> injectLogger(byName: String): Lazy<T> =
    lazy { Injekt.logger(fullType<T>(), byName) }
