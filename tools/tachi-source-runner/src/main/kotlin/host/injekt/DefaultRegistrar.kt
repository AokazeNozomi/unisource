package uy.kohesive.injekt.registry.default

import uy.kohesive.injekt.api.InjektRegistrar

/**
 * Binary-compatible replacement for `injekt-core`'s `DefaultRegistrar`, delegating
 * to Mihon's `PatchedDefaultRegister` (public in JVM bytecode, internal in Kotlin metadata).
 */
open class DefaultRegistrar : InjektRegistrar by createPatchedRegistrar()

internal fun createPatchedRegistrar(): InjektRegistrar =
    Class.forName("dev.mihon.injekt.PatchedDefaultRegister")
        .getDeclaredConstructor()
        .newInstance() as InjektRegistrar
