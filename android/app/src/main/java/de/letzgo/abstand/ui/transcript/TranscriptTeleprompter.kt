package de.letzgo.abstand.ui.transcript

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.rememberScrollableState
import androidx.compose.foundation.gestures.scrollable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.wrapContentHeight
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.GraphicEq
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableDoubleStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import de.letzgo.abstand.data.Prefs
import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.logic.PlayerTeleprompterMetrics
import de.letzgo.abstand.logic.PlayerTranscriptLine
import de.letzgo.abstand.logic.PlayerTranscriptParagraphs
import de.letzgo.abstand.logic.PlayerTranscriptTimeline
import de.letzgo.abstand.logic.PlayerTranscriptWord
import de.letzgo.abstand.logic.TeleprompterBrowse
import de.letzgo.abstand.player.PlaybackController
import de.letzgo.abstand.transcript.PlaybackTranscription
import de.letzgo.abstand.transcript.PlayerLiveTranscriptionController
import de.letzgo.abstand.transcript.SpeechModelOffer
import de.letzgo.abstand.ui.AppTheme
import de.letzgo.abstand.ui.AppType
import de.letzgo.abstand.ui.SF
import de.letzgo.abstand.ui.Theme
import de.letzgo.abstand.ui.components.AbstandLabeledLoadingState
import de.letzgo.abstand.ui.components.AbstandPrimaryButton
import de.letzgo.abstand.ui.components.AbstandProminentButton
import de.letzgo.abstand.ui.components.AbstandProgressBar
import kotlin.math.floor
import kotlin.math.roundToInt
import kotlinx.coroutines.delay

/**
 * iOS: Schriftgröße des Teleprompters (`PlayerTeleprompterMetrics.savedFontSize`/`persistFontSize`,
 * +/- am Player). Compose-State, damit eine Änderung sofort neu umbricht.
 */
object TeleprompterFontSize {
    private var saved by mutableStateOf(load())

    private fun load(): Double? =
        if (Prefs.has(PlayerTeleprompterMetrics.FONT_SIZE_STORAGE_KEY)) {
            PlayerTeleprompterMetrics.clampFontSize(Prefs.double(PlayerTeleprompterMetrics.FONT_SIZE_STORAGE_KEY))
        } else null

    /** Gespeicherte Nutzergröße (`null` = Auto-Fit). */
    val current: Double? get() = saved

    /** iOS: `bumpFontSize(delta:sizingViewportHeight:storedFontSize:)`. */
    fun bump(delta: Double, sizingViewportHeight: Double = 300.0) {
        val next = PlayerTeleprompterMetrics.bumpFontSize(delta, sizingViewportHeight, saved)
        Prefs.setDouble(PlayerTeleprompterMetrics.FONT_SIZE_STORAGE_KEY, next)
        saved = next
    }

    fun increase() = bump(PlayerTeleprompterMetrics.FONT_SIZE_STEP)
    fun decrease() = bump(-PlayerTeleprompterMetrics.FONT_SIZE_STEP)
}

/**
 * iOS: `PlayerLiveTranscriptPanelView` — Read-Along-Teleprompter für den `transcriptContent`-Slot von
 * Now Playing. Startet die Session beim Einblenden ([autoStart]) und beendet sie beim Ausblenden
 * ([stopOnDispose]); präsentiert das Wort-Sheet selbst. Hält den Bildschirm an, solange die Wiedergabe
 * läuft oder vorbereitet wird. Senkrechtes Wischen blättert, ohne die Wiedergabe zu versetzen.
 */
@Composable
fun TranscriptTeleprompter(
    modifier: Modifier = Modifier,
    autoStart: Boolean = true,
    stopOnDispose: Boolean = true,
) {
    val context = LocalContext.current
    val controller = remember { PlayerLiveTranscriptionController.shared(context) }
    val player = remember { PlaybackController.shared(context) }

    val modeActive by controller.isTeleprompterModeActive.collectAsState()
    val lines by controller.transcriptLines.collectAsState()
    val ready by controller.isTeleprompterReady.collectAsState()
    val error by controller.errorMessage.collectAsState()
    val preparing by controller.isPreparing.collectAsState()
    val downloadProgress by controller.modelDownloadProgress.collectAsState()
    val offer by controller.speechModelOffer.collectAsState()
    val fallbackNotice by controller.localeFallbackNotice.collectAsState()
    val selection by controller.wordLookupSelection.collectAsState()
    val activeBook by player.activeBook.collectAsState()
    val localFolder by player.localFolder.collectAsState()
    val stalled by controller.isTranscriptionStalled.collectAsState()
    val isPlaying by player.isPlaying.collectAsState()

    var browse by remember { mutableStateOf<TeleprompterBrowse?>(null) }
    val browsePosition = browse?.position(lines)
    LaunchedEffect(modeActive, lines) {
        if (!modeActive || browse?.position(lines) == null) browse = null
    }
    // Fehlt an der Hörstelle Text (Sprung in unerkanntes Gebiet), keine alten Zeilen stehen lassen;
    // kurze Lücken (gespeicherter Text nach einem Sprung) flackern nicht.
    var contentVisible by remember { mutableStateOf(true) }
    LaunchedEffect(ready) {
        if (!ready) delay(CONTENT_HIDE_DELAY_MS)
        contentVisible = ready
    }

    LaunchedEffect(activeBook?.id, localFolder, autoStart) {
        if (autoStart && activeBook != null && !controller.isTeleprompterModeActive.value && !controller.isSessionBusy.value &&
            controller.isReadAlongDownloadReady()
        ) {
            controller.startTeleprompterMode()
        }
    }
    DisposableEffect(stopOnDispose) {
        onDispose { if (stopOnDispose && controller.isTeleprompterModeActive.value) controller.disable() }
    }
    // iOS: `isIdleTimerDisabled` während Read Along.
    val view = LocalView.current
    val keepsScreenOn = modeActive && (isPlaying || preparing || downloadProgress != null)
    DisposableEffect(keepsScreenOn) {
        view.keepScreenOn = keepsScreenOn
        onDispose { view.keepScreenOn = false }
    }

    Box(modifier.fillMaxSize()) {
        val showsContent = lines.isNotEmpty() && (contentVisible || browsePosition != null)
        val retry = {
            controller.disable()
            controller.startTeleprompterMode()
        }
        if (showsContent) {
            TeleprompterLines(controller, player, lines, isPlaying, selection?.word, browsePosition, onBrowse = { browse = it })
        }
        when {
            offer != null -> SpeechModelOfferCard(offer!!, onDownload = { controller.approveSpeechModelDownload() })
            !showsContent && error != null -> ErrorOverlay(error!!, retry)
            !showsContent && modeActive && stalled -> ErrorOverlay(tr("Transcription stopped making progress. Try again."), retry)
            !showsContent && modeActive -> {
                val progress = downloadProgress
                if (progress != null) {
                    DownloadingOverlay(progress)
                } else {
                    AbstandLabeledLoadingState(text = if (preparing) tr("Preparing transcript…") else tr("Transcribing audio…"))
                }
            }
            !showsContent && !modeActive && error == null -> IdleOverlay(
                downloadReady = activeBook != null && remember(activeBook?.id, localFolder) { controller.isReadAlongDownloadReady() },
                hasBook = activeBook != null,
                onStart = { controller.startTeleprompterMode() },
            )
        }
        if (showsContent && browsePosition != null) {
            AbstandProminentButton(
                text = tr("Back to current line"),
                onClick = { browse = null },
                modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = AppTheme.Layout.withinSectionSpacing),
            )
        }
        fallbackNotice?.let { notice ->
            Text(
                notice,
                style = AppType.bodySmall,
                color = Theme.palette.textSecondary,
                maxLines = 2,
                modifier = Modifier
                    .align(Alignment.TopStart)
                    .fillMaxWidth()
                    .background(Theme.palette.card.copy(alpha = 0.9f))
                    .padding(AppTheme.Layout.withinSectionSpacing),
            )
        }
    }

    selection?.let { sel ->
        TranscriptWordLookupSheet(selection = sel, onDismiss = { controller.clearWordLookupSelection() })
    }
}

private const val CONTENT_HIDE_DELAY_MS = 400L
/** Deckkraft aller Zeilen beim Blättern. */
private const val BROWSE_OPACITY = 0.72

/**
 * Zeilen-Stack: gesprochene Zeile in der Mitte, kurzer Smoothstep-Übergang um jeden Zeilenstart (60 fps).
 * Mit [browsePosition] steht stattdessen die gewählte Zeile in der Mitte: Tippen spielt ab dort, langes
 * Drücken schlägt nach.
 */
@Composable
private fun TeleprompterLines(
    controller: PlayerLiveTranscriptionController,
    player: PlaybackController,
    lines: List<PlayerTranscriptLine>,
    isPlaying: Boolean,
    selectedWord: PlayerTranscriptWord?,
    browsePosition: Double?,
    onBrowse: (TeleprompterBrowse?) -> Unit,
) {
    val palette = Theme.palette
    val accent = Theme.accent
    val syncGeneration by controller.teleprompterSyncGeneration.collectAsState()
    var displayTime by remember { mutableDoubleStateOf(PlaybackTranscription.livePosition(player)) }
    // iOS: `TimelineView(.animation)` + `ReadAlongPlaybackClock` — direkt die Player-Zeit je Frame.
    // In der Pause nur bei Positionsänderungen (Sprung), sonst liefe die Bildschleife umsonst.
    LaunchedEffect(syncGeneration, isPlaying) {
        if (!isPlaying) {
            player.globalPosition.collect { displayTime = PlaybackTranscription.livePosition(player) }
        }
        while (true) {
            withFrameNanos { }
            displayTime = PlaybackTranscription.livePosition(player)
        }
    }
    val currentBrowsePosition by rememberUpdatedState(browsePosition)
    val currentLines by rememberUpdatedState(lines)

    BoxWithConstraints(Modifier.fillMaxSize().clipToBounds()) {
        val widthDp = maxWidth.value.toDouble()
        val heightPx = constraints.maxHeight.toFloat()
        val fontSizeOverride = TeleprompterFontSize.current
        val layout = remember(widthDp, fontSizeOverride) {
            // Schrift wie im quadratischen Cover (Breite) — iOS `sizingViewportHeight = width`.
            PlayerTeleprompterMetrics.layout(sizingViewportHeight = maxOf(widthDp, 1.0), userFontSize = fontSizeOverride)
        }
        val padding = PlayerTeleprompterMetrics.CARD_CONTENT_PADDING
        LaunchedEffect(widthDp, layout) {
            controller.updateTeleprompterContentWidth(maxOf(0.0, widthDp - 2 * padding), layout)
        }
        val density = LocalDensity.current
        val rowStridePx = with(density) { layout.rowStride.dp.toPx() }
        val slotHeightPx = with(density) { layout.slotHeight.dp.toPx() }

        val fractional by remember(lines) { derivedStateOf { currentBrowsePosition ?: controller.fractionalActiveLinePosition(displayTime) } }
        val centerIdx by remember(lines) { derivedStateOf { floor(fractional).toInt() } }
        val paragraphs = remember(lines) { PlayerTranscriptParagraphs.paragraphIndices(lines) }
        // Über die Zeile, nicht das Wort: in Pausen zwischen Wörtern gibt es keinen Treffer,
        // die Markierung darf dort nicht springen.
        val activeLineIndex by remember(lines) { derivedStateOf { PlayerTranscriptTimeline.activeLineIndex(lines, displayTime) } }
        val activeParagraph by remember(paragraphs) { derivedStateOf { paragraphs.getOrNull(activeLineIndex) } }
        // Wortmarkierung der aktiven Zeile: ändert sich nur beim nächsten Wort (Recomposition nur dann).
        val spokenWordIndex by remember(lines) {
            derivedStateOf { PlayerTranscriptTimeline.spokenWordIndex(lines.getOrNull(activeLineIndex), displayTime) }
        }
        val style = remember(layout.fontSize) { TextStyle(fontSize = layout.fontSize.sp, fontWeight = FontWeight.Bold, lineHeight = layout.slotHeight.sp) }

        val scrollState = rememberScrollableState { delta ->
            onBrowse(TeleprompterBrowse.moved(currentLines, fractional, -delta.toDouble() / rowStridePx))
            delta
        }

        Column(
            Modifier
                .fillMaxSize()
                .scrollable(scrollState, Orientation.Vertical)
                .wrapContentHeight(Alignment.Top, unbounded = true)
                .graphicsLayer {
                    // Aktive Zeile (Mitte des Stacks) auf Viewport-Mitte, plus Anteil des laufenden Zeilenübergangs.
                    val activeLineCenterY = layout.linesBeforeCenter * rowStridePx + slotHeightPx / 2
                    val progress = fractional - floor(fractional)
                    translationY = heightPx / 2 - activeLineCenterY - (progress * rowStridePx).toFloat()
                }
                .padding(horizontal = padding.dp),
        ) {
            for (delta in -layout.linesBeforeCenter..layout.linesBeforeCenter) {
                val lineIndex = centerIdx + delta
                Box(Modifier.fillMaxWidth().height(layout.slotHeight.dp), contentAlignment = Alignment.CenterStart) {
                    val line = lines.getOrNull(lineIndex)
                    if (line != null) {
                        val isActiveLine = lineIndex == activeLineIndex
                        LineText(
                            line = line,
                            isActiveLine = isActiveLine,
                            isInActiveParagraph = paragraphs.getOrNull(lineIndex) == activeParagraph,
                            // Nur die aktive Zeile hängt am Wortfortschritt — die übrigen bleiben überspringbar.
                            spokenWordIndex = if (isActiveLine) spokenWordIndex else null,
                            selectedWord = selectedWord,
                            style = style,
                            textColor = palette.textPrimary,
                            accent = accent,
                            onLookUp = controller::selectWordForLookup,
                            onPlayFrom = if (browsePosition == null) null else {
                                {
                                    player.seek(line.globalStart)
                                    onBrowse(null)
                                }
                            },
                        )
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun LineText(
    line: PlayerTranscriptLine,
    isActiveLine: Boolean,
    isInActiveParagraph: Boolean,
    spokenWordIndex: Int?,
    selectedWord: PlayerTranscriptWord?,
    style: TextStyle,
    textColor: androidx.compose.ui.graphics.Color,
    accent: androidx.compose.ui.graphics.Color,
    onLookUp: (PlayerTranscriptWord) -> Unit,
    onPlayFrom: (() -> Unit)?,
) {
    // Nur die Farbe (Tinte, abgestufte Deckkraft) ändert sich — Gewicht und Breite bleiben, kein Umbruch.
    val rowModifier = if (onPlayFrom == null) Modifier else {
        Modifier.clickable(remember { MutableInteractionSource() }, indication = null, onClickLabel = tr("Play from here"), onClick = onPlayFrom)
    }
    Row(rowModifier.fillMaxWidth()) {
        for ((wordIndex, word) in line.words.withIndex()) {
            if (word.isWhitespaceOnly) {
                Text(word.text, style = style, color = androidx.compose.ui.graphics.Color.Transparent, maxLines = 1, softWrap = false)
                continue
            }
            // Nicht über die ID: sie wechselt, wenn der eBook-Text die Stelle übernimmt.
            val selected = selectedWord != null && word.globalStart == selectedWord.globalStart && word.text == selectedWord.text
            val spokenOpacity = PlayerTeleprompterMetrics.wordTextOpacity(isActiveLine, isInActiveParagraph, wordIndex, spokenWordIndex)
            val opacity = if (onPlayFrom == null) spokenOpacity else maxOf(spokenOpacity, BROWSE_OPACITY)
            val interactionSource = remember { MutableInteractionSource() }
            val lookUpLabel = tr("Look up or translate this word")
            Text(
                word.text,
                style = style,
                color = if (selected) accent else textColor.copy(alpha = opacity.toFloat()),
                textDecoration = if (selected) TextDecoration.Underline else null,
                maxLines = 1,
                softWrap = false,
                overflow = TextOverflow.Clip,
                modifier = if (onPlayFrom == null) {
                    Modifier.clickable(interactionSource, indication = null, onClickLabel = lookUpLabel) { onLookUp(word) }
                } else {
                    Modifier.combinedClickable(
                        interactionSource,
                        indication = null,
                        onClickLabel = tr("Play from here"),
                        onLongClickLabel = lookUpLabel,
                        onLongClick = { onLookUp(word) },
                        onClick = onPlayFrom,
                    )
                },
            )
        }
    }
}

/** Android: Sprachmodell fehlt — Download nur nach ausdrücklichem Tap (wie stashy/iOS-Sprachpakete). */
@Composable
private fun SpeechModelOfferCard(offer: SpeechModelOffer, onDownload: () -> Unit) {
    val palette = Theme.palette
    Column(
        Modifier.fillMaxSize().padding(horizontal = AppTheme.Layout.overlayPadding),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(AppTheme.Layout.screenPadding, Alignment.CenterVertically),
    ) {
        Icon(Icons.Outlined.GraphicEq, contentDescription = null, tint = Theme.accent, modifier = Modifier.size(OverlayIconSize))
        Text(tr("Speech model needed"), style = AppType.titleMedium, color = palette.textPrimary, textAlign = TextAlign.Center)
        Text(
            tr(
                "Read along transcribes the audiobook on this device. It needs the %1\$s speech model (%2\$s), downloaded once.",
                offer.languageName, offer.sizeText,
            ),
            style = AppType.bodyMedium,
            color = palette.textSecondary,
            textAlign = TextAlign.Center,
        )
        AbstandProminentButton(text = tr("Download %1\$s", offer.sizeText), onClick = onDownload, icon = SF.arrowDownCircle)
    }
}

private val OverlayIconSize = 36.dp

@Composable
private fun DownloadingOverlay(progress: Double) {
    val palette = Theme.palette
    Column(
        Modifier.fillMaxSize().padding(horizontal = AppTheme.Layout.overlayPadding),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(AppTheme.Layout.rowSpacing, Alignment.CenterVertically),
    ) {
        Text(tr("Downloading speech model…"), style = AppType.bodyMedium, color = palette.textSecondary)
        AbstandProgressBar(progress, trackColor = palette.card, contentDescription = tr("Speech model download"))
        Text("${(progress * 100).roundToInt()} %", style = AppType.bodySmall, color = palette.textSecondary)
    }
}

@Composable
private fun ErrorOverlay(message: String, onRetry: () -> Unit) {
    Column(
        Modifier.fillMaxSize().padding(horizontal = AppTheme.Layout.overlayPadding),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(AppTheme.Layout.screenPadding, Alignment.CenterVertically),
    ) {
        Text(message, style = AppType.bodyMedium, color = AppTheme.danger, textAlign = TextAlign.Center)
        AbstandProminentButton(text = tr("Try again"), onClick = onRetry)
    }
}

/** Aus (z. B. nach Medienwechsel) — iOS zeigt hier den Button im Player-Chrome. */
@Composable
private fun IdleOverlay(downloadReady: Boolean, hasBook: Boolean, onStart: () -> Unit) {
    val palette = Theme.palette
    Column(
        Modifier.fillMaxSize().padding(horizontal = AppTheme.Layout.overlayPadding),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(AppTheme.Layout.screenPadding, Alignment.CenterVertically),
    ) {
        Icon(SF.textQuote, contentDescription = null, tint = palette.textSecondary, modifier = Modifier.size(OverlayIconSize))
        Text(
            when {
                !hasBook -> tr("Nothing is playing.")
                !downloadReady -> tr("Download the audiobook to read along.")
                else -> tr("Read along with the narration.")
            },
            style = AppType.bodyMedium,
            color = palette.textSecondary,
            textAlign = TextAlign.Center,
        )
        if (hasBook && downloadReady) {
            Spacer(Modifier.height(AppTheme.Layout.hairlineSpacing))
            AbstandPrimaryButton(text = tr("Read along"), onClick = onStart)
        }
    }
}
