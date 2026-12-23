package unisource.tachi.extensions

import eu.kanade.tachiyomi.source.CatalogueSource
import eu.kanade.tachiyomi.source.Source
import eu.kanade.tachiyomi.source.model.Filter
import eu.kanade.tachiyomi.source.model.FilterList
import eu.kanade.tachiyomi.source.model.SChapter
import eu.kanade.tachiyomi.source.model.SManga
import eu.kanade.tachiyomi.source.model.UpdateStrategy
import eu.kanade.tachiyomi.source.online.HttpSource
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.floatOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import unisource.tachi.protocol.ArtifactBinding
import unisource.tachi.protocol.BrowseRequest
import unisource.tachi.protocol.ChapterPage
import unisource.tachi.protocol.DetailsRequest
import unisource.tachi.protocol.DetailsResponse
import unisource.tachi.protocol.DisposeRequest
import unisource.tachi.protocol.ErrorCode
import unisource.tachi.protocol.FilterValue
import unisource.tachi.protocol.FiltersRequest
import unisource.tachi.protocol.FiltersResponse
import unisource.tachi.protocol.MangaMetadata
import unisource.tachi.protocol.NativeChapter
import unisource.tachi.protocol.NativeMangaRef
import unisource.tachi.protocol.PageListRequest
import unisource.tachi.protocol.PageListResponse
import unisource.tachi.protocol.SearchHit
import unisource.tachi.protocol.SearchRequest
import unisource.tachi.protocol.SearchResponse
import unisource.tachi.protocol.SourceFilterDescriptor
import unisource.tachi.protocol.SourceFilterOption
import unisource.tachi.protocol.SourceIdentity
import unisource.tachi.protocol.WorkerError
import java.io.File
import java.math.BigDecimal
import java.time.Instant
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong
import java.util.zip.ZipFile

/**
 * Search, details and dispose for one loaded package, mapping Tachi models to
 * typed Protobuf protocol messages.
 */
class SourceOperations(private val pkg: ExtensionPackage, private val artifact: ArtifactBinding) {
    private class Handle(val sourceId: String, val manga: SManga)

    private val handles = ConcurrentHashMap<String, Handle>()
    private val handleIds = AtomicLong()

    fun handleCount(): Int = handles.size

    private fun resolveSource(identity: SourceIdentity, settingsRevision: String): Source {
        if (identity.packageId != pkg.packageId) throw WorkerError(ErrorCode.STALE_REFERENCE, "source belongs to ${identity.packageId}, not ${pkg.packageId}")
        if (identity.artifact != artifact) throw WorkerError(ErrorCode.STALE_REFERENCE, "source was bound to artifact ${identity.artifact.sha256}, loaded artifact is ${artifact.sha256}")
        if (settingsRevision != pkg.environment.settings.revision) {
            throw WorkerError(ErrorCode.STALE_REFERENCE, "settings revision $settingsRevision is not the package's current revision")
        }
        return pkg.source(identity.sourceId) ?: throw WorkerError(ErrorCode.STALE_REFERENCE, "package does not host source ${identity.sourceId}")
    }

    suspend fun search(request: SearchRequest): SearchResponse {
        val identity = request.source
        val revision = request.settingsRevision
        val source = resolveSource(identity, revision) as? CatalogueSource
            ?: throw WorkerError(ErrorCode.UNSUPPORTED_API, "source ${identity.sourceId} is not a catalogue source")
        val page = request.cursor?.let {
            it.toIntOrNull()?.takeIf { n -> n >= 1 } ?: throw WorkerError(ErrorCode.STALE_REFERENCE, "unknown cursor $it")
        } ?: 1
        val filterList = applyFilters(source.getFilterList(), request.filters)
        val result = source.getSearchManga(page, request.query, filterList)
        val hits = result.mangas.map { manga ->
            val handle = "h${handleIds.incrementAndGet()}"
            handles[handle] = Handle(identity.sourceId, manga)
            SearchHit(
                ref = NativeMangaRef(identity, manga.url, revision, mangaContext(manga).toString()),
                title = manga.safeTitle() ?: manga.url,
                coverUrl = manga.thumbnail_url,
                authors = splitNames(manga.author),
                handle = handle,
            )
        }
        return SearchResponse(
            hits = hits,
            nextCursor = if (result.hasNextPage) (page + 1).toString() else null,
            warnings = pkg.environment.currentOperation?.warnings.orEmpty(),
        )
    }

    suspend fun details(request: DetailsRequest): DetailsResponse {
        val identity = request.source
        val revision = request.settingsRevision
        val source = resolveSource(identity, revision)
        val ref = request.ref
        if (ref.settingsRevision != revision) throw WorkerError(ErrorCode.STALE_REFERENCE, "reference was confirmed under settings revision ${ref.settingsRevision}")
        if (ref.source != identity) throw WorkerError(ErrorCode.STALE_REFERENCE, "reference belongs to a different source identity")
        val handleId = request.handle
        val original = if (handleId != null) {
            val h = handles[handleId] ?: throw WorkerError(ErrorCode.STALE_REFERENCE, "handle $handleId was not issued by this worker")
            if (h.sourceId != identity.sourceId) throw WorkerError(ErrorCode.STALE_REFERENCE, "handle $handleId belongs to another source")
            h.manga
        } else {
            rehydrate(ref)
        }
        val update = source.getMangaUpdate(original.copy(), emptyList(), true, true)
        val manga = update.manga
        val http = source as? HttpSource
        val title = manga.safeTitle()?.takeIf { it.isNotBlank() } ?: original.safeTitle()
            ?: throw WorkerError(ErrorCode.SOURCE_ERROR, "source returned no title for ${ref.mangaId}")
        return DetailsResponse(
            metadata = MangaMetadata(
                title = title,
                altTitles = emptyList(),
                authors = splitNames(manga.author ?: original.author),
                artists = splitNames(manga.artist ?: original.artist),
                description = manga.description ?: original.description,
                tags = manga.getGenres() ?: original.getGenres() ?: emptyList(),
                status = status(manga.status),
                contentRating = "unknown",
                url = http?.let { runCatching { it.getMangaUrl(manga.withUrl(original.url)) }.getOrNull() },
                coverUrl = manga.thumbnail_url ?: original.thumbnail_url,
            ),
            chapters = update.chapters.mapIndexed { index, chapter -> toNativeChapter(chapter, index, http) },
        )
    }

    suspend fun browse(request: BrowseRequest): SearchResponse {
        val identity = request.source
        val revision = request.settingsRevision
        val source = resolveSource(identity, revision) as? CatalogueSource
            ?: throw WorkerError(ErrorCode.UNSUPPORTED_API, "source ${identity.sourceId} is not a catalogue source")
        val page = request.cursor?.let {
            it.toIntOrNull()?.takeIf { n -> n >= 1 } ?: throw WorkerError(ErrorCode.STALE_REFERENCE, "unknown cursor $it")
        } ?: 1
        if (request.mode == "listing" && request.listingId != null && request.listingId != "popular" && request.listingId != "latest") {
            throw WorkerError(ErrorCode.CAPABILITY_UNAVAILABLE, "source ${identity.sourceId} does not expose listing ${request.listingId}", operation = "browse")
        }
        val isLatest = request.mode == "latest" || (request.mode == "listing" && request.listingId == "latest")
        val result = if (request.filters.isNotEmpty()) {
            source.getSearchManga(page, "", applyFilters(source.getFilterList(), request.filters))
        } else if (isLatest) {
            if (!source.supportsLatest) {
                throw WorkerError(ErrorCode.CAPABILITY_UNAVAILABLE, "source ${identity.sourceId} does not support latest updates", operation = "browse")
            }
            source.getLatestUpdates(page)
        } else {
            source.getPopularManga(page)
        }
        val hits = result.mangas.map { manga ->
            val handle = "h${handleIds.incrementAndGet()}"
            handles[handle] = Handle(identity.sourceId, manga)
            SearchHit(
                ref = NativeMangaRef(identity, manga.url, revision, mangaContext(manga).toString()),
                title = manga.safeTitle() ?: manga.url,
                coverUrl = manga.thumbnail_url,
                authors = splitNames(manga.author),
                handle = handle,
            )
        }
        return SearchResponse(
            hits = hits,
            nextCursor = if (result.hasNextPage) (page + 1).toString() else null,
            warnings = pkg.environment.currentOperation?.warnings.orEmpty(),
        )
    }

    suspend fun pageList(request: PageListRequest): PageListResponse {
        val identity = request.source
        val revision = request.settingsRevision
        val source = resolveSource(identity, revision)
        val manga = request.manga
        if (manga.settingsRevision != revision) {
            throw WorkerError(ErrorCode.STALE_REFERENCE, "reference was confirmed under settings revision ${manga.settingsRevision}")
        }
        if (manga.source != identity) {
            throw WorkerError(ErrorCode.STALE_REFERENCE, "reference belongs to a different source identity")
        }
        val http = source as? HttpSource
        val chapter = rehydrateChapter(request.chapter)
        val rawPages = source.getPageList(chapter)
        val headers: Map<String, String> = http?.headers?.let { h ->
            buildMap {
                for (i in 0 until h.size) put(h.name(i), h.value(i))
            }
        }.orEmpty()
        val pages = rawPages.mapIndexed { idx, p ->
            val resolvedUrl = p.imageUrl?.takeIf { it.isNotBlank() }
                ?: if (http != null) {
                    http.getImageUrl(p).takeIf { it.isNotBlank() }
                } else {
                    p.url.takeIf { it.isNotBlank() }
                }
            ChapterPage(
                index = if (p.index >= 0) p.index else idx,
                imageUrl = resolvedUrl,
                headers = headers,
            )
        }
        return PageListResponse(
            pages = pages,
            warnings = pkg.environment.currentOperation?.warnings.orEmpty(),
        )
    }

    private fun rehydrateChapter(native: NativeChapter): SChapter {
        val ctx = native.contextJson.takeIf { it.isNotBlank() }?.let {
            runCatching { Json.parseToJsonElement(it) as? JsonObject }.getOrNull()
        }
        fun str(k: String) = (ctx?.get(k) as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
        return SChapter.create().apply {
            url = str("url") ?: native.chapterId
            name = str("name") ?: native.title ?: native.chapterId
            (ctx?.get("date_upload") as? JsonPrimitive)?.longOrNull?.let { date_upload = it }
            (ctx?.get("chapter_number") as? JsonPrimitive)?.floatOrNull?.takeIf { it.isFinite() }?.let { chapter_number = it }
                ?: native.chapterNumber?.toFloat()?.takeIf { it.isFinite() }?.let { chapter_number = it }
            scanlator = str("scanlator") ?: native.scanlators.takeIf { it.isNotEmpty() }?.joinToString(", ")
            (ctx?.get("memo") as? JsonObject)?.let { memo = it }
        }
    }

    fun filters(request: FiltersRequest): FiltersResponse {
        val identity = request.source
        val revision = request.settingsRevision
        val source = resolveSource(identity, revision) as? CatalogueSource
            ?: throw WorkerError(ErrorCode.UNSUPPORTED_API, "source ${identity.sourceId} is not a catalogue source")
        val mapped = source.getFilterList().mapIndexedNotNull { idx, f -> mapFilter("$idx", f) }
        return FiltersResponse(filters = mapped)
    }

    private fun applyFilters(filterList: FilterList, selections: List<FilterValue>): FilterList {
        if (selections.isEmpty()) return filterList
        val byId = LinkedHashMap<String, JsonElement>()
        for (sel in selections) {
            val parsed = sel.valueJson.takeIf { it.isNotBlank() }?.let {
                runCatching { Json.parseToJsonElement(it) }.getOrNull()
            } ?: continue
            byId[sel.id] = parsed
        }
        filterList.forEachIndexed { idx, filter -> applyFilter("$idx", filter, byId) }
        return filterList
    }

    private fun applyFilter(id: String, filter: Filter<*>, byId: Map<String, JsonElement>) {
        val raw = byId[id]
        when (filter) {
            is Filter.Header, is Filter.Separator -> Unit
            is Filter.Text -> {
                if (raw is JsonPrimitive) raw.contentOrNull?.let { filter.state = it }
            }
            is Filter.CheckBox -> {
                if (raw is JsonPrimitive) {
                    val b = raw.booleanOrNull ?: raw.contentOrNull?.lowercase()?.let { it == "true" || it == "include" || it == "1" }
                    if (b != null) filter.state = b
                }
            }
            is Filter.TriState -> {
                if (raw is JsonPrimitive) {
                    val next = when {
                        raw.booleanOrNull == true -> Filter.TriState.STATE_INCLUDE
                        raw.booleanOrNull == false -> Filter.TriState.STATE_IGNORE
                        raw.intOrNull != null -> raw.intOrNull!!.coerceIn(0, 2)
                        else -> when (raw.contentOrNull?.lowercase()) {
                            "include", "included", "true", "1" -> Filter.TriState.STATE_INCLUDE
                            "exclude", "excluded", "2" -> Filter.TriState.STATE_EXCLUDE
                            else -> Filter.TriState.STATE_IGNORE
                        }
                    }
                    filter.state = next
                }
            }
            is Filter.Select<*> -> {
                if (raw is JsonPrimitive && filter.values.isNotEmpty()) {
                    val idx = raw.intOrNull ?: raw.contentOrNull?.toIntOrNull()
                    if (idx != null) filter.state = idx.coerceIn(0, filter.values.lastIndex)
                }
            }
            is Filter.Sort -> {
                if (filter.values.isNotEmpty()) {
                    when (raw) {
                        is JsonObject -> {
                            val idxPrim = (raw["index"] ?: raw["id"]) as? JsonPrimitive
                            val idx = idxPrim?.intOrNull ?: idxPrim?.contentOrNull?.toIntOrNull()
                            val asc = (raw["ascending"] as? JsonPrimitive)?.booleanOrNull ?: false
                            if (idx != null) {
                                filter.state = Filter.Sort.Selection(idx.coerceIn(0, filter.values.lastIndex), asc)
                            }
                        }
                        is JsonPrimitive -> {
                            val idx = raw.intOrNull ?: raw.contentOrNull?.toIntOrNull()
                            if (idx != null) {
                                filter.state = Filter.Sort.Selection(idx.coerceIn(0, filter.values.lastIndex), false)
                            }
                        }
                        else -> Unit
                    }
                }
            }
            is Filter.Group<*> -> {
                val nested = mutableMapOf<String, JsonElement>()
                if (raw is JsonArray) {
                    for (item in raw) {
                        val obj = item as? JsonObject ?: continue
                        val childId = (obj["id"] as? JsonPrimitive)?.contentOrNull ?: continue
                        val childVal = obj["value"] ?: continue
                        nested[childId] = childVal
                    }
                }
                val merged = if (nested.isEmpty()) byId else byId + nested
                filter.state.forEachIndexed { i, child ->
                    (child as? Filter<*>)?.let { applyFilter("$id.$i", it, merged) }
                }
            }
        }
    }

    private fun mapFilter(id: String, filter: Filter<*>): SourceFilterDescriptor? = when (filter) {
        is Filter.Header, is Filter.Separator -> null
        is Filter.Text -> SourceFilterDescriptor(id = id, title = filter.name, kind = "text")
        is Filter.CheckBox -> SourceFilterDescriptor(id = id, title = filter.name, kind = "toggle")
        is Filter.TriState -> SourceFilterDescriptor(id = id, title = filter.name, kind = "toggle", supportsExclude = true)
        is Filter.Select<*> -> SourceFilterDescriptor(
            id = id,
            title = filter.name,
            kind = "select",
            options = filter.values.mapIndexed { i, v -> SourceFilterOption(id = "$i", label = v.toString()) },
        )
        is Filter.Sort -> SourceFilterDescriptor(
            id = id,
            title = filter.name,
            kind = "sort",
            options = filter.values.mapIndexed { i, v -> SourceFilterOption(id = "$i", label = v) },
        )
        is Filter.Group<*> -> SourceFilterDescriptor(
            id = id,
            title = filter.name,
            kind = "group",
            children = filter.state.mapIndexedNotNull { i, child ->
                (child as? Filter<*>)?.let { mapFilter("$id.$i", it) }
            },
        )
    }

    fun dispose(request: DisposeRequest) {
        val sourceId = request.source.sourceId
        val listed = request.handlesOrNull
        if (listed == null) {
            handles.entries.removeIf { it.value.sourceId == sourceId }
        } else {
            for (h in listed) if (handles[h]?.sourceId == sourceId) handles.remove(h)
        }
    }

    private fun SManga.withUrl(url: String): SManga = also { runCatching { this.url }.getOrNull() ?: run { this.url = url } }

    private fun toNativeChapter(chapter: SChapter, index: Int, http: HttpSource?): NativeChapter {
        val finiteNumber = chapter.chapter_number.takeIf { it.isFinite() }
        val ctx = buildJsonObject {
            put("url", chapter.url)
            put("name", chapter.name)
            put("date_upload", chapter.date_upload)
            put("chapter_number", decimal(finiteNumber ?: -1f))
            put("scanlator", chapter.scanlator)
            put("memo", chapter.memo)
        }
        return NativeChapter(
            chapterId = chapter.url,
            sourceOrder = index,
            contextJson = ctx.toString(),
            title = chapter.name,
            chapterNumber = finiteNumber?.takeIf { it >= 0f }?.let { BigDecimal(it.toString()).toDouble() },
            volumeNumber = null,
            scanlators = splitNames(chapter.scanlator),
            language = null,
            dateUploaded = chapter.date_upload.takeIf { it > 0 }?.let { Instant.ofEpochMilli(it).toString() },
            url = http?.let { runCatching { it.getChapterUrl(chapter) }.getOrNull() },
        )
    }

    companion object {
        fun decimal(f: Float): JsonPrimitive = JsonPrimitive(BigDecimal((if (f.isFinite()) f else -1f).toString()))

        fun splitNames(value: String?): List<String> =
            value?.split(",")?.map { it.trim() }?.filter { it.isNotEmpty() }?.distinct().orEmpty()

        fun status(s: Int): String = when (s) {
            SManga.ONGOING -> "ongoing"
            SManga.COMPLETED, SManga.PUBLISHING_FINISHED -> "completed"
            SManga.CANCELLED -> "cancelled"
            SManga.ON_HIATUS -> "hiatus"
            else -> "unknown"
        }

        fun SManga.safeTitle(): String? = try {
            title
        } catch (_: UninitializedPropertyAccessException) {
            null
        }

        fun mangaContext(m: SManga): JsonObject = buildJsonObject {
            put("url", m.url)
            put("title", m.safeTitle())
            put("artist", m.artist)
            put("author", m.author)
            put("description", m.description)
            put("genre", m.genre)
            put("status", m.status)
            put("thumbnail_url", m.thumbnail_url)
            put("update_strategy", m.update_strategy.name)
            put("initialized", m.initialized)
            put("memo", m.memo)
        }

        /** Rebuilds the source-returned SManga from a durable reference (KTD3). */
        fun rehydrate(ref: NativeMangaRef): SManga {
            val c = ref.contextObject()
            fun s(k: String) = (c[k] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
            return SManga.create().apply {
                url = s("url") ?: ref.mangaId
                s("title")?.let { title = it }
                artist = s("artist")
                author = s("author")
                description = s("description")
                genre = s("genre")
                status = (c["status"] as? JsonPrimitive)?.intOrNull ?: SManga.UNKNOWN
                thumbnail_url = s("thumbnail_url")
                update_strategy = s("update_strategy")?.let { runCatching { UpdateStrategy.valueOf(it) }.getOrNull() } ?: UpdateStrategy.ALWAYS_UPDATE
                initialized = (c["initialized"] as? JsonPrimitive)?.booleanOrNull ?: false
                (c["memo"] as? JsonObject)?.let { memo = it }
            }
        }

        private val DEX_ENTRY = Regex("""^classes\d*\.dex$""")

        fun referencesWebView(jar: File): Boolean {
            val needle = "android/webkit/WebView".toByteArray()
            ZipFile(jar).use { zip ->
                for (e in zip.entries()) {
                    if (!e.name.endsWith(".class") && !DEX_ENTRY.matches(e.name)) continue
                    val bytes = zip.getInputStream(e).use { it.readBytes() }
                    if (indexOf(bytes, needle) >= 0) return true
                }
            }
            return false
        }

        private fun indexOf(haystack: ByteArray, needle: ByteArray): Int {
            outer@ for (i in 0..haystack.size - needle.size) {
                for (j in needle.indices) if (haystack[i + j] != needle[j]) continue@outer
                return i
            }
            return -1
        }
    }
}
