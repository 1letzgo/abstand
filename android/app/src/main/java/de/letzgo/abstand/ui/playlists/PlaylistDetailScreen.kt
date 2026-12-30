package de.letzgo.abstand.ui.playlists

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.semantics
import de.letzgo.abstand.data.AbsPlaylist
import de.letzgo.abstand.data.TitleListEditTarget
import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.model.AppModel
import de.letzgo.abstand.ui.AppTheme
import de.letzgo.abstand.ui.AppType
import de.letzgo.abstand.ui.SF
import de.letzgo.abstand.ui.TabDestination
import de.letzgo.abstand.ui.TabNavigator
import de.letzgo.abstand.ui.Theme
import de.letzgo.abstand.ui.components.AbstandConfirmDialog
import de.letzgo.abstand.ui.components.AbstandLoadingSpinner
import de.letzgo.abstand.ui.components.AbstandMenuButton
import de.letzgo.abstand.ui.components.AbstandPrimaryButton
import de.letzgo.abstand.ui.components.AbstandSectionEmptyState
import de.letzgo.abstand.ui.components.DetailScaffold
import de.letzgo.abstand.ui.library.LibraryBookListCard
import de.letzgo.abstand.ui.podcasts.PodcastEpisodeDetailDestination
import de.letzgo.abstand.ui.podcasts.PodcastEpisodeListRow
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

/** iOS: `PlaylistNav` — Playlist-Seite im Audiobooks- und Podcast-Tab. */
data class PlaylistDetailDestination(val playlistId: String, val libraryId: String, val title: String) : TabDestination {
    override val key: String get() = "playlist/$playlistId"

    @Composable
    override fun Content(navigator: TabNavigator) = PlaylistDetailScreen(this, navigator)
}

/** iOS: `PlaylistDetailView`. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun PlaylistDetailScreen(nav: PlaylistDetailDestination, navigator: TabNavigator, model: AppModel = AppModel.shared) {
    val store = model.playlists
    val scope = rememberCoroutineScope()
    val byLibrary by store.playlistsByLibraryId.collectAsState()
    val loading by store.loadingLibraryIds.collectAsState()
    val reachable by model.session.isNetworkReachable.collectAsState()
    val preparing by model.player.isPreparingPlayback.collectAsState()
    val playlist = byLibrary[nav.libraryId]?.firstOrNull { it.id == nav.playlistId }
    val isLoading = nav.libraryId in loading

    val listMenu = rememberTitleListMenuState(playlist?.items.orEmpty(), model = model)
    var refreshing by remember { mutableStateOf(false) }
    var editTarget by remember { mutableStateOf<TitleListEditTarget?>(null) }
    var confirmDelete by remember { mutableStateOf(false) }
    var isDeleting by remember { mutableStateOf(false) }
    var errorText by remember { mutableStateOf<String?>(null) }
    var wasShown by remember { mutableStateOf(false) }
    var closed by remember { mutableStateOf(false) }

    fun close() {
        if (closed) return
        closed = true
        navigator.pop()
    }

    LaunchedEffect(nav.playlistId) { if (playlist == null) store.load(nav.libraryId) }
    SideEffect { if (playlist != null) store.setVisible(playlist) }
    DisposableEffect(nav.playlistId) { onDispose { store.clearVisible(nav.playlistId) } }
    // Gelöscht oder letzter Titel entfernt.
    LaunchedEffect(playlist == null, isLoading) {
        if (playlist != null) wasShown = true else if (wasShown && !isLoading && editTarget == null) close()
    }

    DetailScaffold(
        onBack = { navigator.pop() },
        coverTint = Theme.palette.background,
        actions = {
            AbstandMenuButton(SF.ellipsisCircle, tr("More actions"), enabled = playlist != null && !isDeleting, tint = Theme.palette.textSecondary) {
                TitleListMenuItems(listMenu, model)
                if (playlist?.items?.isNotEmpty() == true) divider()
                item(tr("Edit"), { editTarget = playlist?.let(TitleListEditTarget::of) }, icon = SF.pencil, enabled = reachable)
                item(tr("Delete playlist"), { confirmDelete = true }, icon = SF.trash, destructive = true, enabled = reachable)
            }
        },
    ) { padding ->
        PullToRefreshBox(
            isRefreshing = refreshing,
            onRefresh = {
                scope.launch {
                    refreshing = true
                    try {
                        store.load(nav.libraryId, force = true)
                    } finally {
                        refreshing = false
                    }
                }
            },
            modifier = Modifier.fillMaxSize(),
        ) {
            LazyColumn(
                modifier = Modifier.fillMaxSize(),
                contentPadding = PaddingValues(
                    start = AppTheme.Layout.tabPaddingH, end = AppTheme.Layout.tabPaddingH,
                    top = padding.calculateTopPadding() + AppTheme.Layout.withinSectionSpacing,
                    bottom = padding.calculateBottomPadding(),
                ),
                verticalArrangement = Arrangement.spacedBy(AppTheme.Layout.withinSectionSpacing),
            ) {
                item(key = "header") {
                    PlaylistHeader(playlist, nav.title, playEnabled = !preparing) { playlist?.let { p -> model.scope.launch { store.play(p) } } }
                }
                when {
                    playlist != null && playlist.items.isNotEmpty() -> items(playlist.items, key = { it.id }) { item ->
                        when (item) {
                            is AbsPlaylist.Item.Book -> LibraryBookListCard(item.book, usesSquareCenterCropCover = !item.book.isPureEbookLibraryItem)
                            is AbsPlaylist.Item.Episode -> PodcastEpisodeListRow(model.podcasts, item.episode) {
                                navigator.push(PodcastEpisodeDetailDestination(item.episode))
                            }
                        }
                    }
                    playlist == null && isLoading -> item(key = "loading") { AbstandLoadingSpinner() }
                    // Nach dem Löschen nicht noch kurz „leer“ zeigen.
                    !isDeleting && !closed -> item(key = "empty") { AbstandSectionEmptyState(tr("This playlist is empty.")) }
                }
            }
        }
    }

    TitleListDialogs(listMenu, model)
    editTarget?.let { target ->
        TitleListEditSheet(target, onDismiss = {
            editTarget = null
            if (store.playlist(nav.playlistId, nav.libraryId) == null) close()
        })
    }
    if (confirmDelete && playlist != null) {
        AbstandConfirmDialog(
            title = tr("Delete playlist?"),
            confirmLabel = tr("Delete playlist"),
            onConfirm = {
                isDeleting = true
                scope.launch {
                    try {
                        store.deletePlaylist(playlist)
                        close()
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        isDeleting = false
                        errorText = e.message
                    }
                }
            },
            onDismiss = { confirmDelete = false },
            message = tr("The playlist is removed from your account. The titles stay in the library."),
        )
    }
    TitleListErrorAlert(errorText) { errorText = null }
}

@Composable
private fun PlaylistHeader(playlist: AbsPlaylist?, fallbackTitle: String, playEnabled: Boolean, onPlay: () -> Unit) {
    val palette = Theme.palette
    Column(
        Modifier.fillMaxWidth().padding(bottom = AppTheme.Layout.sectionSpacing - AppTheme.Layout.withinSectionSpacing),
        verticalArrangement = Arrangement.spacedBy(AppTheme.Layout.rowSpacing),
    ) {
        Column(verticalArrangement = Arrangement.spacedBy(AppTheme.Layout.compactSpacing)) {
            Text(playlist?.name ?: fallbackTitle, style = AppType.headlineSmall, color = palette.textPrimary, modifier = Modifier.fillMaxWidth())
            Text(tr("Playlist"), style = AppType.titleSmall, color = Theme.accent)
            if (playlist != null && playlist.items.isNotEmpty()) {
                Text(playlist.countLabel, style = AppType.bodyMedium, color = palette.textSecondary)
            }
        }
        if (playlist != null && playlist.items.isNotEmpty()) {
            AbstandPrimaryButton(
                tr("Play"), onPlay, icon = SF.playFill, enabled = playEnabled,
                modifier = Modifier.semantics { onClick(label = tr("Start with the first title you haven’t finished"), action = null) },
            )
        }
    }
}
