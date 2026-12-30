package de.letzgo.abstand.ui.player

import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.ui.semantics.heading
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import de.letzgo.abstand.data.AbsAudioBookmark
import de.letzgo.abstand.data.AbsBook
import de.letzgo.abstand.data.AbsChapter
import de.letzgo.abstand.data.AbsListeningSession
import de.letzgo.abstand.data.absPlainText
import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.logic.BookChapterPlayState
import de.letzgo.abstand.model.AppModel
import de.letzgo.abstand.model.PlayerWiring
import de.letzgo.abstand.ui.AppTheme
import de.letzgo.abstand.ui.AppType
import de.letzgo.abstand.ui.SF
import de.letzgo.abstand.ui.Theme
import de.letzgo.abstand.ui.semibold
import de.letzgo.abstand.ui.components.AbstandCardEmptyState
import de.letzgo.abstand.ui.components.AbstandDialog
import de.letzgo.abstand.ui.components.AbstandDivider
import de.letzgo.abstand.ui.components.AbstandIconButton
import de.letzgo.abstand.ui.components.AbstandInsetTextField
import de.letzgo.abstand.ui.components.AbstandProminentButton
import de.letzgo.abstand.ui.detail.ListeningHistorySessionList
import de.letzgo.abstand.ui.detail.LocalDetailSectionCardBackground
import de.letzgo.abstand.ui.detail.detailSectionControlActiveTint
import de.letzgo.abstand.ui.library.LibraryPlayback
import de.letzgo.abstand.ui.formatPlaybackTime
import kotlinx.coroutines.launch
import de.letzgo.abstand.ui.components.AbstandListRow
import de.letzgo.abstand.ui.components.AbstandIconButtonStyle

/** iOS: `FullPlayerCoverPanel` — was den Cover-Bereich ersetzt (+ Read-along, iOS: Teleprompter-Zustand). */
enum class FullPlayerCoverPanel { artwork, description, bookmarks, chapters, sessions, upNext, sleepTimer, playbackRate, equalizer, readAlong }

/**
 * iOS: `FullPlayerCoverOverlayButton` — runder Panel-Knopf. Mit Cover-Tint ([LocalDetailSectionCardBackground])
 * inaktiv in der Kartenfarbe, aktiv stärker abgesetzt in derselben Farbfamilie
 * (`detailSectionControlActiveTint`); ohne Tint Palette-Karte bzw. Akzent (`AppTheme.ExpandingDock.Colors`).
 * Inaktives Symbol `textSecondary` 72 %, aktives in `foregroundOnAccent` und gefüllt ([activeIcon]).
 */
@Composable
fun FullPlayerPanelButton(icon: ImageVector, active: Boolean, accessibilityLabel: String, activeIcon: ImageVector = icon, onClick: () -> Unit) =
    FullPlayerPanelButton(icon, active, accessibilityLabel, dimmed = false, activeIcon = activeIcon, onClick = onClick)

/** [dimmed]: antippbar (für den Hinweis), aber optisch zurückgenommen (iOS: `opacity(0.45)`). */
@Composable
fun FullPlayerPanelButton(
    icon: ImageVector,
    active: Boolean,
    accessibilityLabel: String,
    dimmed: Boolean,
    activeIcon: ImageVector = icon,
    onClick: () -> Unit,
) {
    val colors = panelButtonColors()
    AbstandIconButton(
        if (active) activeIcon else icon, accessibilityLabel, onClick = onClick,
        modifier = Modifier.alpha(if (dimmed) DIMMED_ALPHA else 1f).semantics { selected = active },
        style = AbstandIconButtonStyle.Tonal,
        size = MiniPlayerMetrics.panelControlButtonSize,
        tint = if (active) colors.activeForeground else colors.inactiveForeground,
        containerColor = if (active) colors.activeBackground else colors.inactiveBackground,
    )
}

private const val DIMMED_ALPHA = 0.45f
/** iOS: `AppTheme.ExpandingDock.inactiveIconOpacity`. */
private const val INACTIVE_ICON_ALPHA = 0.72f

/** iOS: `AppTheme.ExpandingDock.Colors` für die Panel-Knöpfe (mit/ohne Cover-Tint). */
internal data class PanelButtonColors(
    val activeBackground: Color,
    val activeForeground: Color,
    val inactiveBackground: Color,
    val inactiveForeground: Color,
)

@Composable
internal fun panelButtonColors(): PanelButtonColors {
    val palette = Theme.palette
    val card = LocalDetailSectionCardBackground.current
    val activeBg = if (card != null) detailSectionControlActiveTint(card, palette) else Theme.accent
    return PanelButtonColors(
        activeBackground = activeBg,
        activeForeground = palette.foregroundOnAccent(activeBg),
        inactiveBackground = card ?: palette.card,
        inactiveForeground = palette.textSecondary.copy(alpha = INACTIVE_ICON_ALPHA),
    )
}

/** iOS: kompakte Kreise auf der Teleprompter-Karte (±, `FullPlayerCoverOverlayButton(compact: true)`). */
@Composable
fun CompactPanelButton(icon: ImageVector, accessibilityLabel: String, enabled: Boolean = true, onClick: () -> Unit) {
    val colors = panelButtonColors()
    AbstandIconButton(
        icon, accessibilityLabel, onClick = onClick,
        enabled = enabled,
        style = AbstandIconButtonStyle.Tonal,
        size = AppTheme.Layout.compactIconButtonSize,
        tint = colors.inactiveForeground,
        containerColor = colors.inactiveBackground,
    )
}

/**
 * iOS: `fullPlayerExpandedCoverCard` — Kartenfläche des aufgeklappten Panels (volle Höhe, ohne Schatten):
 * Karte 35 %, Haarlinie, 24er-Ecken.
 */
@Composable
fun FullPlayerPanelCard(modifier: Modifier = Modifier, content: @Composable () -> Unit) {
    val palette = Theme.palette
    val shape = RoundedCornerShape(MiniPlayerMetrics.coverSurfaceCornerRadius)
    Box(
        modifier
            .fillMaxSize()
            .clip(shape)
            .background(palette.card.copy(alpha = MiniPlayerMetrics.expandedPanelCardAlpha))
            .border(AppTheme.Layout.hairlineWidth, palette.scheme.outlineVariant.copy(alpha = MiniPlayerMetrics.coverCardBorderAlpha), shape),
    ) { content() }
}

/** iOS: `fullPlayerCoverPanelContent(title:)` — Panel-Überschrift in Paper-Serife, `textSecondary`. */
@Composable
private fun PlayerPanelHeader(title: String) {
    Text(
        title,
        style = AppType.titleMedium.semibold,
        color = Theme.palette.textSecondary,
        maxLines = 1,
        modifier = Modifier
            .padding(start = AppTheme.Layout.cardPadding, end = AppTheme.Layout.cardPadding, top = AppTheme.Layout.cardPadding)
            .semantics { heading() },
    )
}

/** Panel-Gerüst: Überschrift, darunter der Inhalt über die restliche Höhe. */
@Composable
internal fun PlayerPanelScaffold(title: String, content: @Composable ColumnScope.() -> Unit) {
    Column(Modifier.fillMaxSize(), verticalArrangement = Arrangement.spacedBy(AppTheme.Layout.stackSpacing)) {
        PlayerPanelHeader(title)
        content()
    }
}

/** iOS: Description-Panel (`resolvedBookDescriptionText`). */
@Composable
fun DescriptionPanel(book: AbsBook) {
    val palette = Theme.palette
    val text = remember(book.id, book.media.metadata.description) {
        book.media.metadata.descriptionPlain?.trim()?.ifEmpty { null } ?: absPlainText(book.media.metadata.description).trim()
    }
    PlayerPanelScaffold(tr("Description")) {
        if (text.isEmpty()) {
            AbstandCardEmptyState(tr("No description"), Modifier.padding(horizontal = AppTheme.Layout.cardPadding))
        } else {
            Text(
                text,
                style = AppType.bodyLarge,
                color = palette.textPrimary,
                modifier = Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState())
                    .padding(start = AppTheme.Layout.cardPadding, end = AppTheme.Layout.cardPadding, bottom = AppTheme.Layout.cardPadding),
            )
        }
    }
}

/**
 * iOS: Kapitel-Panel (`BookChapterListView` / `BookChapterRowView`) — Titel, „Start – Ende“, Status
 * (fertig / laufend) und Play-Symbol; Trenner dazwischen. Tippen springt an den Kapitelanfang und
 * startet die Wiedergabe (iOS: `play(book:resumeAtOverride:autoPlay: true)`).
 */
@Composable
fun ChaptersPanel(wiring: PlayerWiring) {
    val player = wiring.player
    val book by player.activeBook.collectAsState()
    val ordinal by player.currentChapterOrdinal.collectAsState()
    val progressMap by AppModel.shared.progress.progressByItemId.collectAsState()
    val chapters = remember(book?.id, book?.media?.chapters) { player.sortedChapters }
    val progress = book?.id?.let { progressMap[it] }
    val current = (ordinal - 1).coerceAtLeast(0)
    val listState = rememberLazyListState(initialFirstVisibleItemIndex = (current - 2).coerceAtLeast(0))
    PlayerPanelScaffold(tr("Chapters")) {
    if (chapters.isEmpty()) {
        AbstandCardEmptyState(tr("No chapters available."), Modifier.padding(horizontal = AppTheme.Layout.cardPadding))
        return@PlayerPanelScaffold
    }
    LazyColumn(state = listState, modifier = Modifier.weight(1f).fillMaxWidth()) {
        itemsIndexed(chapters, key = { i, c -> "${c.id}-$i" }) { i, c ->
            PlayerChapterRow(c, BookChapterPlayState.resolve(c, progress)) {
                player.seek(c.start)
                player.play()
            }
            if (i < chapters.lastIndex) AbstandDivider(Modifier.padding(horizontal = AppTheme.Layout.cardPadding))
        }
    }
    }
}

/** iOS: `BookChapterRowView` — Status-Symbol nur für fertig/laufend, dahinter `play.circle` in Akzent. */
@Composable
private fun PlayerChapterRow(chapter: AbsChapter, playState: BookChapterPlayState, onPlay: () -> Unit) {
    val accent = Theme.accent
    AbstandListRow(
        title = chapter.title,
        subtitle = "${formatPlaybackTime(chapter.start)} – ${formatPlaybackTime(chapter.end)}",
        onClick = onPlay,
        titleStyle = AppType.titleMedium,
        titleMaxLines = Int.MAX_VALUE,
        verticalPadding = AppTheme.Layout.withinSectionSpacing,
        modifier = Modifier
            .padding(horizontal = AppTheme.Layout.cardPadding)
            .semantics(mergeDescendants = true) { contentDescription = tr("Play from chapter %1\$s", chapter.title) },
    ) {
        when (playState) {
            BookChapterPlayState.Completed -> Icon(SF.checkmarkCircleFill, contentDescription = null, tint = accent)
            BookChapterPlayState.InProgress -> Icon(SF.playCircleFill, contentDescription = null, tint = accent)
            BookChapterPlayState.NotStarted -> Unit
        }
        Icon(SF.playCircle, contentDescription = null, tint = accent)
    }
}

/**
 * iOS: Sessions-Panel („Listening history“) — `ListeningHistorySessionList` der aktuellen Folge bzw. des
 * Buchs; geladen beim Öffnen des Panels (iOS: `.task(id: coverPanel)`), Tippen startet ab Session-Start.
 */
@Composable
fun SessionsPanel(wiring: PlayerWiring, isEpisode: Boolean) {
    val reachable by wiring.networkReachable.collectAsState()
    val book by wiring.player.activeBook.collectAsState()
    val episodeId by wiring.player.activePlaybackEpisodeId.collectAsState()
    var sessions by remember(book?.id, episodeId) { mutableStateOf<List<AbsListeningSession>>(emptyList()) }
    LaunchedEffect(book?.id, episodeId) { sessions = wiring.loadListeningSessionsForActivePlayback() }
    PlayerPanelScaffold(tr("Listening history")) {
    Column(Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState())
        .padding(start = AppTheme.Layout.cardPadding, end = AppTheme.Layout.cardPadding, bottom = AppTheme.Layout.cardPadding)) {
        ListeningHistorySessionList(
            sessions = sessions,
            isNetworkReachable = reachable,
            emptyOnlineText = if (isEpisode) tr("No listening sessions recorded for this episode yet.") else tr("No listening sessions recorded for this book yet."),
            emptyOfflineText = tr("No listening history cached yet."),
            onJump = wiring::playFromListeningSessionStart,
        )
    }
    }
}

/** iOS: `bookmarksCoverCard` — Liste oben, „Add“ unten rechts; Tippen springt und spielt (`jumpToBookmark(autoPlay: true)`), Löschen mit Rückfrage. */
@Composable
fun BookmarksPanel(wiring: PlayerWiring, audiobookId: String) {
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    val all by wiring.bookmarks.collectAsState()
    val list = remember(all, audiobookId) { all.filter { it.libraryItemId == audiobookId }.sortedBy { it.time } }
    var adding by remember { mutableStateOf(false) }
    var deleting by remember { mutableStateOf<AbsAudioBookmark?>(null) }
    var busy by remember { mutableStateOf(false) }

    PlayerPanelScaffold(tr("Bookmarks")) {
        if (list.isEmpty()) {
            Box(Modifier.weight(1f).fillMaxWidth()) {
                AbstandCardEmptyState(tr("No bookmarks"), Modifier.padding(AppTheme.Layout.cardPadding), message = tr("Add a bookmark at the current position."))
            }
        } else {
            LazyColumn(Modifier.weight(1f).fillMaxWidth()) {
                itemsIndexed(list, key = { _, b -> b.id }) { _, b ->
                    AbstandListRow(
                        title = b.title.ifBlank { tr("Bookmark") },
                        subtitle = formatPlaybackTime(b.time.toDouble()),
                        onClick = { scope.launch { LibraryPlayback.jumpToBookmark(context, b, autoPlay = true) } },
                        titleMaxLines = 2,
                        modifier = Modifier.padding(start = AppTheme.Layout.cardPadding),
                    ) {
                        AbstandIconButton(SF.trash, tr("Delete bookmark"), onClick = { deleting = b }, tint = AppTheme.danger)
                    }
                }
            }
        }
        Row(Modifier.fillMaxWidth().padding(AppTheme.Layout.cardPadding), horizontalArrangement = Arrangement.End) {
            AbstandProminentButton(text = tr("Add"), icon = SF.plus, onClick = { adding = true }, isBusy = busy)
        }
    }

    if (adding) {
        var title by remember { mutableStateOf("") }
        AbstandDialog(
            title = tr("Add bookmark"),
            onDismiss = { adding = false },
            confirmLabel = tr("Add"),
            onConfirm = {
                busy = true
                scope.launch {
                    wiring.addBookmarkAtCurrentPosition(title)
                    busy = false
                }
            },
        ) {
            AbstandInsetTextField(value = title, placeholder = tr("Title (optional)"), label = tr("Bookmark title"), onValueChange = { title = it })
        }
    }
    deleting?.let { b ->
        AbstandDialog(
            title = tr("Delete bookmark?"),
            onDismiss = { deleting = null },
            message = b.title.ifBlank { formatPlaybackTime(b.time.toDouble()) },
            confirmLabel = tr("Delete"),
            destructive = true,
            dismissOnConfirm = false,
            onConfirm = {
                deleting = null
                scope.launch { wiring.deleteBookmark(b) }
            },
        )
    }
}
