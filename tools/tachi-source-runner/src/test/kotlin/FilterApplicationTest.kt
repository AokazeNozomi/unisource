package unisource.tachi

import eu.kanade.tachiyomi.source.CatalogueSource
import eu.kanade.tachiyomi.source.model.Filter
import eu.kanade.tachiyomi.source.model.FilterList
import eu.kanade.tachiyomi.source.model.MangasPage
import eu.kanade.tachiyomi.source.model.Page
import eu.kanade.tachiyomi.source.model.SChapter
import eu.kanade.tachiyomi.source.model.SManga
import eu.kanade.tachiyomi.source.model.SMangaUpdate
import kotlinx.coroutines.runBlocking
import unisource.tachi.extensions.ExtensionManifest
import unisource.tachi.extensions.ExtensionPackage
import unisource.tachi.extensions.SourceOperations
import unisource.tachi.host.HostSettings
import unisource.tachi.host.HostTransport
import unisource.tachi.host.PackageEnvironment
import unisource.tachi.protocol.ArtifactBinding
import unisource.tachi.protocol.BrowseRequest
import unisource.tachi.protocol.FilterValue
import unisource.tachi.protocol.FiltersRequest
import unisource.tachi.protocol.SearchRequest
import unisource.tachi.protocol.SourceIdentity
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Test
import java.nio.file.Files

class FilterApplicationTest {
    private class AuthorFilter : Filter.Text("Author")
    private class CompletedFilter : Filter.CheckBox("Completed")
    private class GenreFilter(name: String) : Filter.TriState(name)
    private class GenreGroup : Filter.Group<GenreFilter>("Genres", listOf(GenreFilter("Action"), GenreFilter("Horror")))
    private class StatusSelect : Filter.Select<String>("Status", arrayOf("All", "Ongoing", "Completed"))
    private class OrderSort : Filter.Sort("Sort", arrayOf("Popular", "Updated"))

    private class FakeFilterSource : CatalogueSource {
        override val id: Long = 42L
        override val name: String = "FakeFilter"
        override val lang: String = "en"
        override val supportsLatest: Boolean = true

        override fun getFilterList(): FilterList = FilterList(
            Filter.Header("Search Filters"),
            AuthorFilter(),
            CompletedFilter(),
            GenreGroup(),
            StatusSelect(),
            OrderSort(),
        )

        override suspend fun getPopularManga(page: Int): MangasPage = MangasPage(emptyList(), false)
        override suspend fun getLatestUpdates(page: Int): MangasPage = MangasPage(emptyList(), false)
        override suspend fun getSearchManga(page: Int, query: String, filters: FilterList): MangasPage {
            val author = (filters[1] as Filter.Text).state
            val completed = (filters[2] as Filter.CheckBox).state
            val genres = (filters[3] as Filter.Group<*>).state.map { (it as Filter.TriState).state }
            val status = (filters[4] as Filter.Select<*>).state
            val sort = (filters[5] as Filter.Sort).state
            val manga = SManga.create().apply {
                url = "/m/1"
                title = "q=$query|author=$author|completed=$completed|genres=$genres|status=$status|sort=${sort?.index}:${sort?.ascending}"
            }
            return MangasPage(listOf(manga), false)
        }

        override suspend fun getMangaUpdate(
            manga: SManga,
            chapters: List<SChapter>,
            fetchDetails: Boolean,
            fetchChapters: Boolean,
        ): SMangaUpdate = SMangaUpdate(manga, chapters)

        override suspend fun getPageList(chapter: SChapter): List<Page> = emptyList()
    }

    @Test
    fun `search and browse apply FilterValue selections onto Tachi FilterList`() = runBlocking {
        val stateDir = Files.createTempDirectory("tachi-filter-test-").toFile()
        try {
            val artifact = ArtifactBinding(sha256 = "abcd", kind = "jar", version = "1.0.0")
            val identity = SourceIdentity(ecosystem = "tachi", packageId = "pkg.filter", sourceId = "42", artifact = artifact)
            val settings = HostSettings(values = emptyMap(), secrets = emptyMap(), revision = "rev-1")
            val env = PackageEnvironment(
                packageId = "pkg.filter",
                stateDir = stateDir,
                transport = HostTransport.LIVE,
                defaultUserAgent = "TestAgent",
                settings = settings,
            )
            val manifest = ExtensionManifest(
                packageName = "pkg.filter",
                versionName = "1.0.0",
                versionCode = 1L,
                metaData = emptyMap(),
                features = setOf("tachiyomi.extension"),
            )
            val pkg = ExtensionPackage(
                manifest = manifest,
                loader = FakeFilterSource::class.java.classLoader,
                sources = listOf(FakeFilterSource()),
                environment = env,
            )
            val ops = SourceOperations(pkg, artifact)

            val descriptors = ops.filters(FiltersRequest(source = identity, settingsRevision = "rev-1")).filters
            assertEquals(listOf("1", "2", "3", "4", "5"), descriptors.map { it.id })

            val selections = listOf(
                FilterValue(id = "1", valueJson = "\"Oda\""),
                FilterValue(id = "2", valueJson = "true"),
                FilterValue(id = "3.0", valueJson = "\"include\""),
                FilterValue(id = "3.1", valueJson = "\"exclude\""),
                FilterValue(id = "4", valueJson = "\"2\""),
                FilterValue(id = "5", valueJson = "{\"index\":1,\"ascending\":true}"),
            )

            val searched = ops.search(
                SearchRequest(
                    source = identity,
                    settingsRevision = "rev-1",
                    query = "pirate",
                    filters = selections,
                ),
            )
            assertEquals(
                "q=pirate|author=Oda|completed=true|genres=[1, 2]|status=2|sort=1:true",
                searched.hits.single().title,
            )

            val browsed = ops.browse(
                BrowseRequest(
                    source = identity,
                    settingsRevision = "rev-1",
                    mode = "popular",
                    filters = selections,
                ),
            )
            assertEquals(
                "q=|author=Oda|completed=true|genres=[1, 2]|status=2|sort=1:true",
                browsed.hits.single().title,
            )
            pkg.close()
        } finally {
            stateDir.deleteRecursively()
        }
    }
}
