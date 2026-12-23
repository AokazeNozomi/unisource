package unisource.tachi.protocol

import unisource.tachi.extensions.ArtifactException
import unisource.tachi.extensions.Digests
import unisource.tachi.extensions.ExtensionFactories
import unisource.tachi.extensions.ExtensionPackage
import unisource.tachi.extensions.SourceOperations
import unisource.tachi.host.PackageScope
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong

/**
 * Owns artifact preparation/verification and the registry of loaded extension
 * packages hosted by a [Worker].
 */
class WorkerPackageStore(
    private val runtime: PackageRuntime,
    private val options: WorkerOptions,
) {
    /** A package loaded in this process. */
    class LoadedState(val pkg: ExtensionPackage, val artifact: ArtifactBinding, val ops: SourceOperations)

    private val packages = ConcurrentHashMap<String, LoadedState>()
    private val loadLock = Any()
    private val envIds = AtomicLong(0)

    operator fun get(packageId: String): LoadedState? = packages[packageId]

    fun requireLoaded(packageId: String): LoadedState =
        packages[packageId] ?: throw WorkerError(ErrorCode.RUNTIME_UNAVAILABLE, "package $packageId is not loaded")

    fun unload(packageId: String) {
        packages.remove(packageId)?.let { closePackage(it.pkg) }
    }

    fun prepare(request: ArtifactPrepareRequest): ArtifactPrepareResponse {
        val artifact = request.artifact
        if (artifact.sha256.isEmpty() || artifact.kind.isEmpty() || request.inputPath.isEmpty() || request.outputPath.isEmpty()) {
            throw ProtocolViolation("artifact.prepare is missing required artifact, inputPath, or outputPath")
        }
        val input = File(request.inputPath)
        val output = File(request.outputPath)
        // KTD5: the request's trust anchor is the only source of trusted signers. An absent or empty list (a 1.0
        // supervisor, or no stored anchor) is refused by the verifier as artifact-incompatible; nothing else is trusted.
        val trusted = request.trustedSigners.orEmpty().map { it.lowercase() }.toSet()
        if (trusted.isEmpty()) {
            throw ArtifactException("artifact.prepare carries no trustedSigners; refusing to verify ${artifact.kind} without a stored trust anchor")
        }
        output.parentFile?.mkdirs()
        val staging = Files.createTempDirectory(output.parentFile?.toPath() ?: File(".").toPath(), ".prepare-").toFile()
        try {
            // Verify a private copy so the bytes checked are the bytes converted or staged.
            val copy = File(staging, "input.bin")
            input.copyTo(copy, overwrite = true)
            Digests.requireSha256(copy, artifact.sha256, "Input artifact")
            // KTD5/KTD11: a platform rewrite pass applies identically to both artifact paths, after verification.
            val rewrite = options.platform.artifactRewrite
            val unrewritten = File(staging, "prepared.bin")
            val prepared = runtime.prepare(artifact.kind, copy, unrewritten, trusted)
            val finalStaged = if (rewrite != null) {
                File(staging, "rewritten.bin").also { rewrite.rewrite(unrewritten, it) }
            } else {
                unrewritten
            }
            val digest = Digests.sha256(finalStaged)
            // The staging directory sits beside the output, so this is a same-directory atomic replace;
            // any failure earlier leaves a pre-existing output file untouched.
            Files.move(finalStaged.toPath(), output.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
            val versions = listOfNotNull(prepared.converterVersion, rewrite?.version, WorkerOptions.HOST_COMPATIBILITY)
            return ArtifactPrepareResponse(ArtifactBinding(digest, prepared.kind, artifact.version), prepared.producer, versions.joinToString("+"))
        } finally {
            staging.deleteRecursively()
        }
    }

    fun load(packageId: String, request: PackageLoadRequest): PackageLoadResponse {
        val artifact = request.artifact
        if (artifact.kind != runtime.loadableKind) {
            throw ArtifactException("package.load needs a prepared ${runtime.loadableKind}, got kind '${artifact.kind}'")
        }
        val path = File(request.path)
        val settings = request.settings.toHostSettings()
        Digests.requireSha256(path, artifact.sha256, "Staged artifact")
        packages.remove(packageId)?.let { closePackage(it.pkg) }
        val stateDir = File(options.stateRoot, "pkg-${envIds.incrementAndGet()}")
        val env = runtime.environment(packageId, stateDir, options, settings)
        val pkg = try {
            PackageScope.bind(env) { runtime.load(path, artifact, env) }
        } catch (t: Throwable) {
            env.close()
            runtime.packageClosed(env)
            throw t
        }
        // Source IDs are unique across every package hosted in this worker (U11); report both identities.
        val state = LoadedState(pkg, artifact, SourceOperations(pkg, artifact))
        val collisionMessage: String? = synchronized(loadLock) {
            val newIds = pkg.sources.map { it.id }.toSet()
            var error: String? = null
            for (other in packages.values) {
                val clash = newIds.intersect(other.pkg.sources.map { it.id }.toSet())
                if (clash.isNotEmpty()) {
                    error = "source IDs ${clash.sorted()} of $packageId (${artifact.sha256}) are already hosted by " +
                        "${other.pkg.packageId} (${other.artifact.sha256})"
                    break
                }
            }
            if (error == null) packages[packageId] = state
            error
        }
        if (collisionMessage != null) {
            closePackage(pkg)
            throw ArtifactException(collisionMessage)
        }
        val requiresBrowser = SourceOperations.referencesWebView(path)
        val family = ExtensionFactories.apiFamily(pkg.manifest.libVersion)
        return PackageLoadResponse(
            pkg.sources.map { source ->
                val ops = mutableListOf("search", "mangaDetails", "chapterList", "chapterPages")
                if (source is eu.kanade.tachiyomi.source.CatalogueSource) {
                    ops += "browse"
                    ops += "filters"
                }
                if (source is eu.kanade.tachiyomi.source.ConfigurableSource) ops += "settings"
                LoadedSource(source.id.toString(), source.name, source.lang.ifEmpty { null }, SourceCapabilities(ops, listOf(family), requiresBrowser))
            },
        )
    }

    fun closePackage(pkg: ExtensionPackage) {
        try {
            pkg.close()
        } finally {
            runtime.packageClosed(pkg.environment)
        }
    }

    fun closeAll() {
        for (state in packages.values.toList()) {
            try {
                closePackage(state.pkg)
            } catch (_: Throwable) {
            }
        }
        packages.clear()
    }
}
