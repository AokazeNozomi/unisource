package unisource.tachi.protocol

import unisource.tachi.extensions.ApkConverter
import unisource.tachi.extensions.ArtifactException
import unisource.tachi.extensions.ArtifactVerifier
import unisource.tachi.extensions.ExtensionFactories
import unisource.tachi.extensions.ExtensionLoader
import unisource.tachi.extensions.ExtensionPackage
import unisource.tachi.host.DesktopPackageScope
import unisource.tachi.host.PackageEnvironment
import unisource.tachi.webkit.BrowserBridge
import unisource.tachi.webkit.WebkitHost
import java.io.File
import java.io.InputStream
import java.io.OutputStream

/**
 * The JVM package runtime (U3) of the desktop worker and the iOS embedding: JAR verification or
 * APK → dex2jar, child-first JVM loading, KTD20 webkit shim.
 */
object JvmPackageRuntime : PackageRuntime {
    override val workerName: String get() = WorkerOptions.WORKER_NAME
    override val apiFamilies: Set<String> get() = ExtensionFactories.apiFamilies
    override val loadableKind: String = "jar"

    override fun runtimeIdentity(): Map<String, String> = mapOf(
        "javaVersion" to Runtime.version().toString(),
        "javaVendor" to System.getProperty("java.vendor").orEmpty(),
    )

    override fun attach(worker: Worker): WorkerBrowser {
        DesktopPackageScope.install()
        val bridge = BrowserBridge(worker)
        WebkitHost.install(bridge)
        return bridge
    }

    override fun prepare(kind: String, verifiedCopy: File, output: File, trusted: Set<String>): PackageRuntime.PreparedArtifact = when (kind) {
        "jar" -> {
            ArtifactVerifier.verifyJar(verifiedCopy, trusted)
            ApkConverter.writeAtomically(output.toPath(), verifiedCopy.readBytes())
            PackageRuntime.PreparedArtifact("jar", "tachi-jvm/jar-verify", "jar-verify.1")
        }
        "apk" -> {
            ArtifactVerifier.verifyApk(verifiedCopy, trusted)
            ApkConverter.convert(verifiedCopy, output)
            PackageRuntime.PreparedArtifact("jar", "tachi-jvm/apk-dex2jar", ApkConverter.CONVERTER_VERSION)
        }
        else -> throw ArtifactException("artifact kind '$kind' is not a Tachi artifact (jar or apk)")
    }

    override fun load(path: File, artifact: ArtifactBinding, environment: PackageEnvironment): ExtensionPackage =
        ExtensionLoader.load(path, environment, artifact.sha256)
}

/** The desktop worker process ([ProcessPlatform]; its pid is read when first used). */
val DesktopPlatform: WorkerPlatform by lazy { ProcessPlatform("desktop", ProcessHandle.current().pid()) }

/** A worker over [input]/[output] that runs packages on the JVM ([JvmPackageRuntime]). */
fun Worker(input: InputStream, output: OutputStream, options: WorkerOptions): Worker =
    Worker(input, output, options, JvmPackageRuntime)
