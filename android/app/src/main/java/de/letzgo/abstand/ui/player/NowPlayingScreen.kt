package de.letzgo.abstand.ui.player

import de.letzgo.abstand.l10n.tr
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.rememberCoroutineScope
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import de.letzgo.abstand.data.AbsEbookFormat
import de.letzgo.abstand.model.AppModel
import de.letzgo.abstand.reader.EbookNarrationSync
import de.letzgo.abstand.store.EbookLocalStore
import de.letzgo.abstand.ui.components.AbstandConfirmDialog
import de.letzgo.abstand.ui.components.AbstandInlineSpinner
import de.letzgo.abstand.ui.formatPlaybackTime
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import de.letzgo.abstand.data.AbsBook
import de.letzgo.abstand.data.CoverImageTier
import de.letzgo.abstand.data.swiftTrim
import de.letzgo.abstand.model.PlayerWiring
import de.letzgo.abstand.ui.AppTheme
import de.letzgo.abstand.ui.AppType
import de.letzgo.abstand.ui.SF
import de.letzgo.abstand.ui.Theme
import de.letzgo.abstand.ui.bold
import de.letzgo.abstand.ui.components.AbstandAlert
import de.letzgo.abstand.ui.components.AbstandEmptyScreen
import de.letzgo.abstand.ui.components.AbstandLabeledLoadingState
import de.letzgo.abstand.ui.components.LocalCoverEnvironment
import de.letzgo.abstand.ui.components.abstandCardChrome
import de.letzgo.abstand.ui.components.abstandDetailScrollBackground
import de.letzgo.abstand.ui.detail.DetailSectionCardsTinted
import de.letzgo.abstand.ui.detail.rememberDetailCoverTint
import de.letzgo.abstand.ui.library.coverRevisionFor
import de.letzgo.abstand.data.AbsApiClient
import de.letzgo.abstand.store.CoverImageCache
import de.letzgo.abstand.ui.components.CoverImage
import de.letzgo.abstand.ui.components.CoverImageContentMode

/** Hat das Buch ein eBook (Reader-Knopf im Vollplayer)? */
private val AbsBook.hasEbook: Boolean
    get() = media.ebookFile != null || !media.ebookFormat.isNullOrBlank()

/**
 * iOS: `NowPlayingDetailView` — Vollbild-Player: großes Cover (bzw. aufgeklapptes Panel), Titel/Autor,
 * Buch- und Kapitel-Scrubber, Panel-Knöpfe (Kapitel, Bookmarks, Hörverlauf, Beschreibung, Read along), Transport,
 * Utility-Leiste (EQ, Tempo, Sleep als Panels im Cover-Kasten, Ausgabe, Download).
 *
 * @param readAlong Teleprompter (iOS: `ReadAlongPanelButton`, `readAlongKaraokeCard`);
 *   `null` blendet Read along aus.
 * @param onOpenEbook „Open ebook“ für Bücher mit eBook; `null` blendet den Knopf aus.
 */
@Composable
fun NowPlayingScreen(
    wiring: PlayerWiring,
    onDismiss: () -> Unit,
    modifier: Modifier = Modifier,
    readAlong: NowPlayingReadAlong? = null,
    onOpenEbook: ((AbsBook) -> Unit)? = null,
) {
    val player = wiring.player
    val palette = Theme.palette
    val book by player.activeBook.collectAsState()
    val episodeId by player.activePlaybackEpisodeId.collectAsState()
    // Download des laufenden Titels fertig: Mitlesen freigeben, ohne dass der Titel neu lädt.
    val localFolder by player.localFolder.collectAsState()
    val preparing by wiring.isPreparingPlayback.collectAsState()
    val restoringLaunch by wiring.isRestoringLaunchPlayback.collectAsState()
    // iOS: Startzustand aus dem Player — laufender Teleprompter öffnet direkt die Read-along-Karte.
    var panel by rememberSaveable {
        mutableStateOf(if (readAlong?.isModeActive?.value == true) FullPlayerCoverPanel.readAlong else FullPlayerCoverPanel.artwork)
    }
    var downloadWarning by remember { mutableStateOf(false) }
    // Titelwechsel: zurück zum Cover (Panels gehören zum vorherigen Titel).
    LaunchedEffect(book?.id, episodeId) { if (panel != FullPlayerCoverPanel.readAlong) panel = FullPlayerCoverPanel.artwork }
    if (readAlong == null && panel == FullPlayerCoverPanel.readAlong) panel = FullPlayerCoverPanel.artwork

    // iOS: `resolvedFullPlayerCoverTint` + `fullPlayerBackground` — Cover-Tint wie Buch-Detail (gleicher
    // Hero-Cache-Key wie das sichtbare Cover; Folgen: Stub-ID = Sendung). Palette-Wechsel rechnen neu.
    val tintBook = book
    val env = LocalCoverEnvironment.current
    val coverRevision = coverRevisionFor(tintBook?.updatedAt)
    val heroUrl = tintBook?.let { bk -> env.serverBaseURL?.let { AbsApiClient.itemCoverURL(it, bk.id, CoverImageTier.hero) } }
    val heroKey = tintBook?.let { CoverImageCache.cacheKey(CoverImageCache.scopeId(it.id, CoverImageTier.hero), coverRevision) }
    val tint = rememberDetailCoverTint(heroUrl, heroKey, persistItemId = tintBook?.id)

    BoxWithConstraints(
        modifier
            .fillMaxSize()
            .then(if (tintBook != null) Modifier.abstandDetailScrollBackground(tint.background) else Modifier.background(palette.background))
            .windowInsetsPadding(WindowInsets.safeDrawing)
            .padding(horizontal = MiniPlayerMetrics.fullPlayerCoverInset),
    ) {
      // iOS: `.detailSectionCardsTinted(fromBackgroundTint:)` — Panel-Knöpfe in Cover-Kartenfarbe.
      DetailSectionCardsTinted(tint.card) {
        val landscape = maxWidth > maxHeight
        Column(Modifier.fillMaxSize(), horizontalAlignment = Alignment.CenterHorizontally) {
            DismissGrabber(onDismiss)
            val b = book
            if (b == null) {
                Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
                    // iOS: `showsConnectionLoading` (`isRestoringLaunchPlayback || isPreparingPlayback`).
                    if (preparing || restoringLaunch) {
                        AbstandLabeledLoadingState(text = if (restoringLaunch) tr("Loading last position…") else tr("Loading…"))
                    } else {
                        AbstandEmptyScreen(title = tr("Nothing playing"), icon = SF.waveform, description = tr("Choose an audiobook in the library."))
                    }
                }
                return@Column
            }
            val isAudiobook = episodeId.isNullOrBlank()
            val panelKinds = buildList {
                if (isAudiobook) add(FullPlayerCoverPanel.chapters)
                if (isAudiobook) add(FullPlayerCoverPanel.bookmarks)
                add(FullPlayerCoverPanel.upNext)
                add(FullPlayerCoverPanel.sessions)
                add(FullPlayerCoverPanel.description)
                if (readAlong != null) add(FullPlayerCoverPanel.readAlong)
            }
            // iOS: Read along nur mit vollständigem Download — sonst Hinweis statt Panel.
            val onPanelButton: (FullPlayerCoverPanel) -> Unit = { k ->
                if (k == FullPlayerCoverPanel.readAlong && readAlong != null) {
                    if (!readAlong.isDownloadReady()) {
                        downloadWarning = true
                    } else {
                        readAlong.toggle()
                        panel = if (panel == k) FullPlayerCoverPanel.artwork else k
                    }
                } else {
                    panel = if (panel == k) FullPlayerCoverPanel.artwork else k
                }
            }
            val ebookAction = onOpenEbook?.takeIf { isAudiobook && b.hasEbook }
            // iOS: `EbookPositionPanelButton` — nur mit EPUB auf dem Gerät.
            val hasCachedEpub = remember(b.id) {
                EbookLocalStore.cachedEbookIfPresent(AppModel.shared.session.cacheAccountDir(), b.id)?.second == AbsEbookFormat.epub
            }
            val ebookJump = if (isAudiobook && hasCachedEpub) rememberEbookPositionJump() else null
            val expanded = panel != FullPlayerCoverPanel.artwork
            val header: @Composable (Modifier) -> Unit = { m -> PlayerHeaderArea(wiring, b, panel, readAlong, ebookJump, m) }
            val controls: @Composable ColumnScope.() -> Unit = {
                val readAlongReady = remember(localFolder, b.id, episodeId) { readAlong?.isDownloadReady() != false }
                PanelControlRow(
                    panelKinds, panel, onToggle = onPanelButton,
                    readAlongDimmed = !readAlongReady,
                    onOpenEbook = ebookAction?.let { { it(b) } },
                )
                FullPlayerTransportRow(wiring, Modifier.padding(top = if (panelKinds.isEmpty()) MiniPlayerMetrics.spacingAbovePlayRow else AppTheme.Layout.tightSpacing))
                FullPlayerUtilityBar(wiring, panel, onToggle = onPanelButton)
            }
            if (landscape) {
                Row(Modifier.weight(1f).fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(MiniPlayerMetrics.fullPlayerCoverInset)) {
                    header(Modifier.weight(1f).fillMaxHeight())
                    Column(Modifier.weight(1f).fillMaxHeight()) {
                        Spacer(Modifier.weight(1f))
                        if (!expanded) {
                            TitleArea(wiring, b)
                            FullPlayerScrubberSection(wiring)
                            Spacer(Modifier.weight(1f))
                        }
                        controls()
                    }
                }
            } else {
                Column(Modifier.weight(1f).widthIn(max = MiniPlayerMetrics.fullPlayerContentMaxWidth).fillMaxWidth()) {
                    header(Modifier.weight(1f).fillMaxWidth())
                    if (!expanded) {
                        TitleArea(wiring, b)
                        FullPlayerScrubberSection(wiring)
                    }
                }
                Column(Modifier.widthIn(max = MiniPlayerMetrics.fullPlayerContentMaxWidth).fillMaxWidth()) { controls() }
            }
        }
      }
    }
    if (downloadWarning) ReadAlongDownloadWarning { downloadWarning = false }
}

/** iOS: Alert „Download required“ (Read along ohne vollständigen Download). */
@Composable
private fun ReadAlongDownloadWarning(onDismiss: () -> Unit) {
    AbstandAlert(tr("Download required"), onDismiss = onDismiss, message = tr("Read along only works when the audiobook or podcast is fully downloaded."))
}

/** Drag-Griff (M3 32 × 4 in 48-dp-Zeile; iOS 36 × 5) — Tippen schließt. */
@Composable
private fun DismissGrabber(onDismiss: () -> Unit) {
    Box(
        Modifier
            .fillMaxWidth()
            .height(AppTheme.Layout.minTapTarget)
            .clickable(onClick = onDismiss)
            .semantics { contentDescription = tr("Close player") },
        contentAlignment = Alignment.Center,
    ) {
        Box(
            Modifier
                .size(MiniPlayerMetrics.dismissGrabberWidth, MiniPlayerMetrics.dismissGrabberHeight)
                .background(Theme.palette.textSecondary.copy(alpha = AppTheme.grabberAlpha), CircleShape),
        )
    }
}

/** iOS: `playerHeaderArea` — Cover oder aufgeklapptes Panel, mit Überblendung. */
@Composable
private fun PlayerHeaderArea(
    wiring: PlayerWiring,
    book: AbsBook,
    panel: FullPlayerCoverPanel,
    readAlong: NowPlayingReadAlong?,
    ebookJump: EbookPositionJumpState?,
    modifier: Modifier,
) {
    AnimatedContent(
        targetState = panel,
        transitionSpec = { fadeIn() togetherWith fadeOut() },
        modifier = modifier.padding(vertical = AppTheme.Layout.stackSpacing),
        label = "nowPlayingPanel",
    ) { p ->
        when (p) {
            FullPlayerCoverPanel.artwork -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                // iOS: `fullPlayerSquareCoverCard` — Karte mit Schatten und Haarlinie (`.separator` 35 %).
                val shape = RoundedCornerShape(MiniPlayerMetrics.coverCornerRadius)
                Box(
                    Modifier
                        .padding(MiniPlayerMetrics.fullPlayerCoverCardMargin / 2)
                        .aspectRatio(1f, matchHeightConstraintsFirst = true)
                        .abstandCardChrome(Theme.palette.card, shape, AppTheme.CardElevation.Hero)
                        .border(AppTheme.Layout.hairlineWidth, Theme.palette.scheme.outlineVariant.copy(alpha = MiniPlayerMetrics.coverCardBorderAlpha), shape),
                ) {
                    CoverImage(
                        itemId = book.id,
                        tier = CoverImageTier.hero,
                        cacheRevision = coverRevisionFor(book.updatedAt),
                        contentMode = CoverImageContentMode.Fit,
                        modifier = Modifier.fillMaxSize(),
                        contentDescription = book.displayTitle,
                    )
                }
            }
            FullPlayerCoverPanel.description -> FullPlayerPanelCard { DescriptionPanel(book) }
            FullPlayerCoverPanel.chapters -> FullPlayerPanelCard { ChaptersPanel(wiring) }
            FullPlayerCoverPanel.bookmarks -> FullPlayerPanelCard { BookmarksPanel(wiring, book.id) }
            FullPlayerCoverPanel.sessions -> FullPlayerPanelCard { SessionsPanel(wiring, isEpisode = wiring.podcastEpisodeForActivePlayback() != null) }
            FullPlayerCoverPanel.upNext -> FullPlayerPanelCard { UpNextPanel() }
            FullPlayerCoverPanel.sleepTimer -> FullPlayerPanelCard { SleepTimerPanel(wiring.player) }
            FullPlayerCoverPanel.playbackRate -> FullPlayerPanelCard { PlaybackRatePanel(wiring.player) }
            FullPlayerCoverPanel.equalizer -> FullPlayerPanelCard { EqualizerPanel(wiring.player) }
            FullPlayerCoverPanel.readAlong -> FullPlayerPanelCard {
                if (readAlong != null) {
                    Column(Modifier.fillMaxSize()) {
                        Box(Modifier.weight(1f).fillMaxWidth()) { readAlong.content() }
                        // iOS: eBook-Sprung links, ±-Schriftgröße rechts auf der Teleprompter-Karte.
                        Row(
                            Modifier.fillMaxWidth().padding(AppTheme.Layout.stackSpacing),
                            horizontalArrangement = Arrangement.spacedBy(AppTheme.Layout.stackSpacing),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            ebookJump?.let { EbookPositionPanelButton(it) }
                            Spacer(Modifier.weight(1f))
                            CompactPanelButton(SF.textformatSizeSmaller, tr("Smaller text"), onClick = readAlong.decreaseFont)
                            CompactPanelButton(SF.textformatSizeLarger, tr("Larger text"), onClick = readAlong.increaseFont)
                        }
                    }
                }
            }
        }
    }
}

/** iOS: `fullPlayerTitleArea` — Titel (`title2.bold`), darunter Show (Folge) bzw. Autor. */
@Composable
private fun TitleArea(wiring: PlayerWiring, book: AbsBook) {
    val palette = Theme.palette
    val episodeId by wiring.player.activePlaybackEpisodeId.collectAsState()
    val secondary = run {
        val show = if (episodeId.isNullOrBlank()) null else wiring.podcastEpisodeForActivePlayback()?.showTitle?.swiftTrim()
        if (!show.isNullOrEmpty() && show != "—") show else book.displayAuthors.swiftTrim()
    }
    Column(
        Modifier.fillMaxWidth().padding(bottom = MiniPlayerMetrics.titleToScrubberSpacing),
        verticalArrangement = Arrangement.spacedBy(AppTheme.Layout.tightSpacing),
    ) {
        Text(book.displayTitle, style = AppType.headlineSmall, color = palette.textPrimary, maxLines = 3, overflow = TextOverflow.Ellipsis)
        if (secondary.isNotEmpty() && secondary != "—") {
            Text(secondary, style = AppType.titleMedium, color = palette.textSecondary, maxLines = 2, overflow = TextOverflow.Ellipsis)
        }
    }
}

/** iOS: `fullPlayerPanelControlRow` — Panel-Knöpfe gleichmäßig verteilt (+ „Open ebook“). */
@Composable
private fun PanelControlRow(
    kinds: List<FullPlayerCoverPanel>,
    active: FullPlayerCoverPanel,
    onToggle: (FullPlayerCoverPanel) -> Unit,
    readAlongDimmed: Boolean,
    onOpenEbook: (() -> Unit)?,
) {
    if (kinds.isEmpty() && onOpenEbook == null) return
    Row(
        Modifier
            .fillMaxWidth()
            .padding(top = MiniPlayerMetrics.scrubberVerticalSpacing, bottom = MiniPlayerMetrics.spacingAbovePlayRow),
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        kinds.forEach { k ->
            val on = active == k
            // Sieben Knöpfe auf schmalen Geräten: gleichmäßig etwas kleiner statt den letzten zu stauchen.
            Box(Modifier.weight(1f, fill = false)) {
            when (k) {
                FullPlayerCoverPanel.description -> FullPlayerPanelButton(SF.docText, on, activeIcon = SF.docTextFill, accessibilityLabel = if (on) tr("Hide description") else tr("Show description")) { onToggle(k) }
                FullPlayerCoverPanel.bookmarks -> FullPlayerPanelButton(SF.textBookClosed, on, activeIcon = SF.textBookClosedFill, accessibilityLabel = if (on) tr("Hide bookmarks") else tr("Show bookmarks")) { onToggle(k) }
                FullPlayerCoverPanel.chapters -> FullPlayerPanelButton(SF.listBullet, on, if (on) tr("Hide chapters") else tr("Show chapters")) { onToggle(k) }
                FullPlayerCoverPanel.sessions -> FullPlayerPanelButton(SF.clockArrowCirclepath, on, if (on) tr("Hide listening history") else tr("Show listening history")) { onToggle(k) }
                FullPlayerCoverPanel.upNext -> FullPlayerPanelButton(SF.textInsert, on, if (on) tr("Hide up next") else tr("Show up next")) { onToggle(k) }
                FullPlayerCoverPanel.readAlong -> {
                    FullPlayerPanelButton(SF.textWordSpacing, on, if (on) tr("Stop read-along transcript") else tr("Start read-along transcript"), dimmed = readAlongDimmed) { onToggle(k) }
                }
                else -> Unit
            }
            }
        }
        onOpenEbook?.let { Box(Modifier.weight(1f, fill = false)) { FullPlayerPanelButton(SF.bookClosedFill, false, tr("Open eBook"), onClick = it) } }
    }
}

/** Zustand des Player-Buttons „Jump to eBook position" (Ziel wird erst berechnet, dann bestätigt). */
class EbookPositionJumpState(private val scope: CoroutineScope) {
    var isBusy by mutableStateOf(false)
        private set
    var notice by mutableStateOf<String?>(null)
    var pendingTarget by mutableStateOf<EbookNarrationSync.PlayerJumpTarget?>(null)

    fun resolve() {
        if (isBusy) return
        isBusy = true
        scope.launch {
            EbookNarrationSync.playerReadingTarget()
                .onSuccess { pendingTarget = it }
                .onFailure { notice = it.message }
            isBusy = false
        }
    }
}

@Composable
private fun rememberEbookPositionJump(): EbookPositionJumpState {
    val scope = rememberCoroutineScope()
    return remember(scope) { EbookPositionJumpState(scope) }
}

/**
 * iOS: `EbookPositionPanelButton` — spielt ab der Stelle, an der man im eBook zuletzt gelesen hat; vorher
 * Rückfrage mit Kapitel und Zielzeit (der Sprung ersetzt die aktuelle Hörposition).
 */
@Composable
private fun EbookPositionPanelButton(state: EbookPositionJumpState) {
    if (state.isBusy) {
        Box(Modifier.size(AppTheme.Layout.compactIconButtonSize), contentAlignment = Alignment.Center) {
            AbstandInlineSpinner(color = Theme.palette.textPrimary)
        }
    } else {
        // Gleiche Größe wie ± in derselben Zeile der Read-Along-Karte.
        CompactPanelButton(SF.book, tr("Jump to eBook position")) { state.resolve() }
    }
    state.pendingTarget?.let { target ->
        val time = formatPlaybackTime(target.position)
        val place = target.chapterTitle?.let { "$it · $time" } ?: time
        AbstandConfirmDialog(
            title = tr("Jump to eBook position?"),
            confirmLabel = tr("Jump"),
            onConfirm = { EbookNarrationSync.jumpPlayer(target) },
            onDismiss = { state.pendingTarget = null },
            message = tr("Playback continues at %1\$s, where you're reading in the eBook. Your current listening position will be replaced.", place),
            destructive = false,
        )
    }
    state.notice?.let { text ->
        AbstandAlert(tr("Can't jump to the eBook position"), onDismiss = { state.notice = null }, message = text)
    }
}
