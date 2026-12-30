package de.letzgo.abstand.ui.playlists

import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import de.letzgo.abstand.data.AbsPlaylist
import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.logic.BooksBrowseSection
import de.letzgo.abstand.model.AppModel
import de.letzgo.abstand.ui.components.AbstandAlert
import de.letzgo.abstand.ui.components.AbstandLoadingSpinner
import de.letzgo.abstand.ui.components.AbstandSectionEmptyState
import de.letzgo.abstand.ui.library.LibraryGridRow
import de.letzgo.abstand.ui.components.TabContentSectionTitle
import de.letzgo.abstand.ui.library.FacetBrowseTileCard

/** Zustand des Bereichs „Playlists“ für eine Bibliothek. */
internal data class PlaylistsBrowseState(val playlists: List<AbsPlaylist>, val isLoading: Boolean, val canLoad: Boolean)

/** iOS: `PlaylistsBrowseSection` — lädt nur, solange der Bereich sichtbar ist ([isActive]). */
@Composable
internal fun rememberPlaylistsBrowseState(libraryId: String?, isActive: Boolean, model: AppModel = AppModel.shared): PlaylistsBrowseState {
    val byLibrary by model.playlists.playlistsByLibraryId.collectAsState()
    val loading by model.playlists.loadingLibraryIds.collectAsState()
    val reachable by model.session.isNetworkReachable.collectAsState()
    val offline by model.session.offlineHomeMode.collectAsState()
    val offlineAuto by model.session.offlineHomeModeAuto.collectAsState()
    val canLoad = reachable && !offline && !offlineAuto
    LaunchedEffect(libraryId, isActive, canLoad) {
        if (isActive && libraryId != null) model.playlists.load(libraryId)
    }
    return PlaylistsBrowseState(byLibrary[libraryId].orEmpty(), libraryId in loading, canLoad)
}

/** Inhalt des Bereichs in der `LazyColumn` des Audiobooks- bzw. Podcast-Tabs. */
internal fun LazyListScope.playlistsBrowseSection(
    state: PlaylistsBrowseState,
    tileColumns: Int,
    countsEpisodes: Boolean,
    onOpen: (AbsPlaylist) -> Unit,
) {
    item(key = "playlists-title") { TabContentSectionTitle(BooksBrowseSection.PLAYLISTS.title) }
    when {
        state.playlists.isEmpty() && state.isLoading -> item(key = "playlists-loading") { AbstandLoadingSpinner() }
        state.playlists.isEmpty() -> item(key = "playlists-empty") {
            AbstandSectionEmptyState(
                when {
                    !state.canLoad -> tr("Connect to the network to load playlists.")
                    countsEpisodes -> tr("No playlists yet. Open an episode and choose “Add to…” to create one.")
                    else -> tr("No playlists yet. Open a book and choose “Add to…” to create one.")
                },
            )
        }
        else -> items(state.playlists.chunked(tileColumns), key = { "playlist-${it.first().id}" }) { row ->
            LibraryGridRow(row, tileColumns) { playlist ->
                FacetBrowseTileCard(
                    BooksBrowseSection.PLAYLISTS, playlist.name, playlist.items.size, { onOpen(playlist) }, countsEpisodes = countsEpisodes,
                )
            }
        }
    }
}

/** iOS: `titleListErrorAlert` — einheitliche Fehlermeldung für Playlists und Sammlungen. */
@Composable
internal fun TitleListErrorAlert(message: String?, onDismiss: () -> Unit) {
    if (message != null) AbstandAlert(tr("Couldn’t save changes"), onDismiss, message)
}
