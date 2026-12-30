package de.letzgo.abstand.transcript

import android.content.Context
import android.os.SystemClock
import android.util.Log
import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.logic.AlignmentInputWord
import de.letzgo.abstand.logic.EbookAlignmentBuilder
import de.letzgo.abstand.logic.EbookAlignmentStore
import de.letzgo.abstand.logic.EbookDisplayWords
import de.letzgo.abstand.logic.EbookReadAlongIndex
import de.letzgo.abstand.logic.EbookTextPassages
import de.letzgo.abstand.logic.PlayerTeleprompterLayout
import de.letzgo.abstand.logic.PlayerTeleprompterMetrics
import de.letzgo.abstand.logic.PlayerTranscriptLibrary
import de.letzgo.abstand.logic.PlayerTranscriptLine
import de.letzgo.abstand.logic.PlayerTranscriptLineAccumulator
import de.letzgo.abstand.logic.PlayerTranscriptTimeline
import de.letzgo.abstand.logic.PlayerTranscriptRunWindow
import de.letzgo.abstand.logic.PlayerTranscriptTrackCache
import de.letzgo.abstand.logic.PlayerTranscriptWord
import de.letzgo.abstand.logic.PlayerTranscriptWordLookup
import de.letzgo.abstand.logic.TranscriptReadinessPolicy
import de.letzgo.abstand.logic.TranscriptRetryGate
import de.letzgo.abstand.logic.speech.SpeechModelCatalog
import de.letzgo.abstand.logic.speech.SpeechModelStore
import de.letzgo.abstand.logic.speech.SpeechTranscriberAvailability
import de.letzgo.abstand.logic.speech.SpeechTranscriptionLocaleResolver
import de.letzgo.abstand.model.AppModel
import de.letzgo.abstand.player.PlaybackController
import de.letzgo.abstand.reader.EbookTextIndexProvider
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.launch
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.withContext
import java.util.Locale
import kotlin.math.abs
import kotlin.math.max

/** iOS: `PlayerLiveTranscriptionError` (Texte identisch, wo die Plattform gleich ist). */
object PlayerLiveTranscriptionError {
    val noActivePlayback: String get() = tr("Nothing is playing.")
    val localeNotSupported: String
        get() = tr("Speech recognition is not available for this language on this device. Try setting the book language in Audiobookshelf.")
    val modelDownloadFailed: String get() = tr("Could not download the speech model. Check your connection and try again.")
    val conversionFailed: String get() = tr("Audio could not be prepared for transcription.")
    val audioSourceUnavailable: String get() = tr("No audio source for transcription.")
    val streamingPlaybackUnavailable: String
        get() = tr("Read along needs a fully downloaded audiobook. Finish the download and try again.")
    val transcriptionProgressStalled: String get() = tr("Transcription stopped making progress. Try again.")
    val recognizerUnavailable: String get() = tr("Speech recognition is not available on this device.")
}

/** iOS: `PlayerTranscriptWordLookupSelection` — beim Tippen eingefroren. */
data class PlayerTranscriptWordLookupSelection(
    val word: PlayerTranscriptWord,
    val term: String,
    val sourceLocale: Locale?,
) {
    /** Zeitanker statt volatiler Wort-IDs. */
    val id: String get() = PlayerTranscriptWordLookup.selectionId(term, word.globalStart)
}

/**
 * Android: Vosk-Modelle werden nie ungefragt geladen (iOS lädt `SpeechTranscriber`-Assets über
 * `AssetInventory` automatisch). Solange dieses Angebot steht, wartet der Start auf
 * [PlayerLiveTranscriptionController.approveSpeechModelDownload].
 */
data class SpeechModelOffer(val languageName: String, val sizeText: String)

/**
 * iOS: `PlayerLiveTranscriptionController` — Read Along / Teleprompter. Kein Live-Feed: beim Start
 * wird das Transkript des aktuellen Tracks aus dem Cache geladen, nur die noch nicht abgedeckte
 * Strecke wird produziert (ungedrosselt, vor der Abspielposition). Sprünge und Track-Wechsel setzen
 * die Produktion an der neuen Stelle auf. Ein Prozess-Singleton, nur auf dem Main-Thread benutzen.
 */
class PlayerLiveTranscriptionController private constructor(private val appContext: Context) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val player: PlaybackController get() = PlaybackController.shared(appContext)

    // MARK: - Veröffentlichter Zustand

    private val _isTeleprompterModeActive = MutableStateFlow(false)
    /** Nutzer hat Read Along eingeschaltet — steuert UI und Lebenszyklus. */
    val isTeleprompterModeActive: StateFlow<Boolean> = _isTeleprompterModeActive.asStateFlow()
    private val _isEnabled = MutableStateFlow(false)
    val isEnabled: StateFlow<Boolean> = _isEnabled.asStateFlow()
    private val _isPreparing = MutableStateFlow(false)
    val isPreparing: StateFlow<Boolean> = _isPreparing.asStateFlow()
    private val _isSessionBusy = MutableStateFlow(false)
    val isSessionBusy: StateFlow<Boolean> = _isSessionBusy.asStateFlow()
    private val _isTeleprompterReady = MutableStateFlow(false)
    val isTeleprompterReady: StateFlow<Boolean> = _isTeleprompterReady.asStateFlow()
    private val _isTranscriptionStalled = MutableStateFlow(false)
    /** Erkennung an der Hörstelle gescheitert, der nächste Versuch wartet noch ([TranscriptRetryGate]). */
    val isTranscriptionStalled: StateFlow<Boolean> = _isTranscriptionStalled.asStateFlow()
    private val _errorMessage = MutableStateFlow<String?>(null)
    val errorMessage: StateFlow<String?> = _errorMessage.asStateFlow()
    private val _transcriptLines = MutableStateFlow<List<PlayerTranscriptLine>>(emptyList())
    val transcriptLines: StateFlow<List<PlayerTranscriptLine>> = _transcriptLines.asStateFlow()
    private val _modelDownloadProgress = MutableStateFlow<Double?>(null)
    val modelDownloadProgress: StateFlow<Double?> = _modelDownloadProgress.asStateFlow()
    private val _speechModelOffer = MutableStateFlow<SpeechModelOffer?>(null)
    val speechModelOffer: StateFlow<SpeechModelOffer?> = _speechModelOffer.asStateFlow()
    private val _localeFallbackNotice = MutableStateFlow<String?>(null)
    val localeFallbackNotice: StateFlow<String?> = _localeFallbackNotice.asStateFlow()
    private val _wordLookupSelection = MutableStateFlow<PlayerTranscriptWordLookupSelection?>(null)
    /** Wort-Lookup-Sheet (am stabilen Player-Root präsentiert, nicht an der Teleprompter-View). */
    val wordLookupSelection: StateFlow<PlayerTranscriptWordLookupSelection?> = _wordLookupSelection.asStateFlow()
    private val _teleprompterSyncGeneration = MutableStateFlow(0L)
    val teleprompterSyncGeneration: StateFlow<Long> = _teleprompterSyncGeneration.asStateFlow()
    private val _teleprompterSyncedPlaybackTime = MutableStateFlow(0.0)
    val teleprompterSyncedPlaybackTime: StateFlow<Double> = _teleprompterSyncedPlaybackTime.asStateFlow()

    /** iOS: `isReadAlongAvailable` — Vosk läuft auf jedem Gerät. */
    val isReadAlongAvailable: Boolean get() = SpeechTranscriberAvailability.isSupported()

    /** Sprache der laufenden Transkription (Wort-Übersetzung). */
    val transcriptionLocale: Locale? get() = activeContext?.localeIdentifier?.let(Locale::forLanguageTag)

    // MARK: - Interner Zustand

    /** Erkennungswörter des aktiven Tracks. Angezeigt werden [displayWords]. */
    private var finalizedWords: List<PlayerTranscriptWord> = emptyList()
    private var lineAccumulator = PlayerTranscriptLineAccumulator()

    /** Text des geladenen EPUBs; ohne eBook, bei Folgen und bei Untertiteln bleibt es beim Transkript. */
    private var ebookIndex: EbookReadAlongIndex? = null
    private var ebookJob: Job? = null
    /** Sicher ausgerichtete eBook-Sätze des aktiven Tracks. */
    private var ebookDisplay: EbookDisplayWords? = null
    /** Wortzahl beim letzten Abgleich. */
    private var ebookAlignedWordCount = 0
    private var ebookNotBefore = 0L
    /** Steigt, sobald sich [finalizedWords] anders als durch Anhängen ändert. */
    private var wordsEpoch = 0
    private var showsSubtitles = false
    private var reflowFontSize = 0.0
    private var reflowWidth = 0.0
    private var activeContext: PlayerTranscriptionAudioContext? = null
    /** `null`, solange nur Untertitel gezeigt werden. */
    private var activeModel: SpeechModelCatalog.Entry? = null
    private var recognitionLocale = ""

    private var trackCache: PlayerTranscriptTrackCache? = null
    private var activeTrackKey: String? = null
    private var activeTrackDuration = 0.0
    private var productionRunId = 0
    private var productionJob: Job? = null
    private var isActivatingTrack = false
    private var trackActivationGeneration = 0
    private var productionStartLocalTime = 0.0
    private var productionThroughLocalTime = 0.0
    private var isProducingTranscript = false
    private var readyRunId = -1
    private val retryGate = TranscriptRetryGate()
    private var lastTickPosition = 0.0

    private var pendingStartupSyncTicks = 0
    private var enableJob: Job? = null
    private var stopJob: Job? = null
    private var sessionGeneration = 0
    private var activeTranscriptionBookId: String? = null
    private var modelApproval: CompletableDeferred<Unit>? = null

    init {
        // iOS: `handlePlaybackTick` aus dem Player-Tick (Position ändert sich nur bei Wiedergabe/Sprung).
        scope.launch {
            player.globalPosition.collect { if (_isTeleprompterModeActive.value && _isEnabled.value) handlePlaybackTick() }
        }
        // iOS: `playBook` → `disable()`, `tearDownPlayer` → `playbackDidStop()` — anderes Medium beendet die Session.
        scope.launch {
            combine(player.activeBook, player.activePlaybackEpisodeId) { book, ep ->
                book?.let { PlaybackTranscription.storageId(it.id, ep) }
            }.distinctUntilChanged().collect { storageId ->
                if (!_isTeleprompterModeActive.value) return@collect
                val active = activeTranscriptionBookId
                if (storageId == null || (active != null && active != storageId)) disable()
            }
        }
    }

    // MARK: - Öffentliche Steuerung

    /** iOS: `isReadAlongDownloadReady` — Button nur bei vollständig geladenem Titel aktiv. */
    fun isReadAlongDownloadReady(): Boolean = PlaybackTranscription.isReadAlongDownloadReady(player)

    /** iOS: `notifyPlaybackTrackAdvanced` — schneller Handoff bei Track-Wechsel. */
    fun notifyPlaybackTrackAdvanced() {
        if (_isTeleprompterModeActive.value && _isEnabled.value) followPlaybackPosition()
    }

    /** iOS: `toggle(player:)` — ein laufender Start zählt als „an" (Tap bricht ihn ab). */
    fun toggle() {
        if (!isReadAlongAvailable) return
        if (_isTeleprompterModeActive.value || _isEnabled.value || _isSessionBusy.value) {
            _errorMessage.value = null
            disable()
            return
        }
        startTeleprompterMode()
    }

    /**
     * iOS: `startTeleprompterMode(player:)` — UI sofort an, Session asynchron. Jedes Einschalten
     * beginnt eine neue Session (vorherige wird vorher abgeräumt).
     */
    fun startTeleprompterMode() {
        if (!isReadAlongAvailable) return
        _errorMessage.value = null
        if (player.activeBook.value == null) {
            _errorMessage.value = PlayerLiveTranscriptionError.noActivePlayback
            return
        }
        if (!isReadAlongDownloadReady()) {
            _errorMessage.value = PlayerLiveTranscriptionError.streamingPlaybackUnavailable
            return
        }
        sessionGeneration += 1
        val generation = sessionGeneration
        _isTeleprompterModeActive.value = true
        _isSessionBusy.value = true
        _isPreparing.value = true
        val previousEnable = enableJob
        val previousStop = stopJob
        enableJob = scope.launch {
            previousEnable?.cancel()
            previousEnable?.join()
            previousStop?.join()
            stopSession()
            resetTranscriptContent()
            if (sessionGeneration != generation) return@launch
            runEnableSession(generation)
        }
    }

    /** iOS: `disable()` — Modus beenden, Produktion stoppen und sichern (idempotent). */
    fun disable(resetError: Boolean = true) {
        if (resetError) _errorMessage.value = null
        sessionGeneration += 1
        enableJob?.cancel()
        enableJob = null
        modelApproval?.cancel()
        modelApproval = null
        finishTeleprompterMode(resetContent = true)
        val previous = stopJob
        stopJob = scope.launch {
            previous?.join()
            stopSession()
        }
    }

    /** Android: Download des angebotenen Sprachmodells nach ausdrücklichem Tap. */
    fun approveSpeechModelDownload() {
        modelApproval?.complete(Unit)
    }

    /** Fehlerkarte verworfen. */
    fun dismissError() {
        _errorMessage.value = null
    }

    fun selectWordForLookup(word: PlayerTranscriptWord) {
        if (word.isWhitespaceOnly) return
        val term = PlayerTranscriptWordLookup.normalizedTerm(word.text)
        if (term.isEmpty()) return
        _wordLookupSelection.value = PlayerTranscriptWordLookupSelection(word, term, transcriptionLocale)
    }

    fun clearWordLookupSelection() {
        _wordLookupSelection.value = null
    }

    // MARK: - Session-Lebenszyklus

    private suspend fun runEnableSession(generation: Int) {
        _isPreparing.value = true
        _isSessionBusy.value = true
        try {
            if (!sessionIsCurrent(generation)) return
            startSession(generation)
            if (!sessionIsCurrent(generation)) {
                stopSession()
                return
            }
            setSessionRunning(true)
            pendingStartupSyncTicks = 15
            syncTeleprompterToPlayback(PlaybackTranscription.livePosition(player))
        } catch (c: CancellationException) {
            if (sessionGeneration == generation && !_isEnabled.value && _isTeleprompterModeActive.value) {
                sessionGeneration += 1
                finishTeleprompterMode(resetContent = true)
                withContext(NonCancellable) { stopSession() }
            }
            throw c
        } catch (t: Throwable) {
            if (sessionGeneration != generation) return
            Log.w(TAG, "read along start failed", t)
            _errorMessage.value = userMessage(t)
            sessionGeneration += 1
            finishTeleprompterMode(resetContent = true)
            stopSession()
        } finally {
            // Ein neuerer Start hat die Flags schon für sich gesetzt — nicht zurücksetzen.
            if (sessionGeneration == generation) {
                _isPreparing.value = false
                _isSessionBusy.value = false
            }
        }
    }

    private fun userMessage(t: Throwable): String = when (t) {
        is SessionFailure -> t.message ?: PlayerLiveTranscriptionError.audioSourceUnavailable
        is SpeechTranscriptionLocaleResolver.LocaleNotSupportedException -> PlayerLiveTranscriptionError.localeNotSupported
        is UnsatisfiedLinkError -> PlayerLiveTranscriptionError.recognizerUnavailable
        is PlayerTranscriptProducerException -> t.message ?: PlayerLiveTranscriptionError.conversionFailed
        else -> t.localizedMessage ?: PlayerLiveTranscriptionError.audioSourceUnavailable
    }

    private class SessionFailure(message: String) : Exception(message)

    /** iOS: `startSession` — Cache laden, fehlende Strecke produzieren. */
    private suspend fun startSession(generation: Int) {
        if (!sessionIsCurrent(generation)) return
        resetTranscriptContent()
        activeTranscriptionBookId = PlaybackTranscription.transcriptionStorageId(player)
        if (player.activeBook.value == null) throw SessionFailure(PlayerLiveTranscriptionError.noActivePlayback)
        loadEbookText(generation)
        val context = withContext(Dispatchers.IO) {
            // `isUsingLocalTrackFiles` liest das Manifest — nicht auf dem Main-Thread.
            PlaybackTranscription.isReadAlongDownloadReady(player)
        }.let { ready ->
            if (!ready) throw SessionFailure(PlayerLiveTranscriptionError.streamingPlaybackUnavailable)
            PlaybackTranscription.makeTranscriptionAudioContext(player)
                ?: throw SessionFailure(PlayerLiveTranscriptionError.audioSourceUnavailable)
        }
        if (!sessionIsCurrent(generation)) return

        val languageTag = PlaybackTranscription.resolvedTranscriptionLanguageTag(player)
        activeModel = null
        fetchSubtitles(languageTag)
        if (!sessionIsCurrent(generation)) return
        // Untertitel zu diesem Track: kein Sprachmodell nötig.
        if (withContext(Dispatchers.IO) { SubtitleLibrary.localFileFor(context.assetFile) } != null &&
            activateTrack(context.copy(localeIdentifier = languageTag.orEmpty()), generation, subtitlesOnly = true)
        ) return
        startRecognition(context, languageTag, generation)
    }

    /** Sprachmodell wählen (und anbieten), dann den Track mit eigener Erkennung mitlesen. */
    private suspend fun startRecognition(context: PlayerTranscriptionAudioContext, languageTag: String?, generation: Int) {
        val selection = TranscriptionModelSelection.selectForReadAlong(languageTag)
        _localeFallbackNotice.value = if (selection.usedFallback) {
            tr("Using %1\$s speech recognition (book language not installed).", languageName(selection.locale))
        } else null

        ensureSpeechModel(selection.entry, generation)
        if (!sessionIsCurrent(generation)) return
        activeModel = selection.entry
        recognitionLocale = selection.localeIdentifier
        activateTrack(context.copy(localeIdentifier = selection.localeIdentifier), generation)
    }

    /** Nach dem Download hinzugefügte Untertitel nachholen. */
    private suspend fun fetchSubtitles(languageTag: String?) {
        val book = player.activeBook.value ?: return
        val root = player.transcriptionLocalRoot ?: return
        val session = AppModel.shared.session
        val client = session.client?.takeIf { session.mayUseServerNetwork && session.isNetworkReachable.value } ?: return
        SubtitleLibrary.fetchIfNeeded(client, book.id, player.activePlaybackEpisodeId.value, root, languageTag)
    }

    /**
     * iOS: `ensureSpeechModel(locale:)` — Android lädt nur nach ausdrücklicher Zustimmung
     * ([approveSpeechModelDownload]); bis dahin steht [speechModelOffer].
     */
    private suspend fun ensureSpeechModel(entry: SpeechModelCatalog.Entry, generation: Int) {
        if (SpeechModelStore.isInstalled(appContext, entry)) return
        val approval = CompletableDeferred<Unit>()
        modelApproval = approval
        _speechModelOffer.value = SpeechModelOffer(entry.displayName, entry.sizeText)
        _isPreparing.value = false
        try {
            approval.await()
        } finally {
            _speechModelOffer.value = null
            if (modelApproval === approval) modelApproval = null
        }
        if (!sessionIsCurrent(generation)) return
        _isPreparing.value = true
        _modelDownloadProgress.value = 0.0
        try {
            SpeechModelStore.download(appContext, entry) { p ->
                scope.launch { if (_modelDownloadProgress.value != null) _modelDownloadProgress.value = p }
            }
        } catch (c: CancellationException) {
            throw c
        } catch (t: Throwable) {
            Log.w(TAG, "speech model download failed", t)
            throw SessionFailure(PlayerLiveTranscriptionError.modelDownloadFailed)
        } finally {
            _modelDownloadProgress.value = null
        }
    }

    /**
     * iOS: `activateTrack` — Untertitel oder Cache laden, anzeigen, Produktion anstoßen.
     * `false` nur mit [subtitlesOnly]: die Untertiteldatei war nicht lesbar.
     */
    private suspend fun activateTrack(context: PlayerTranscriptionAudioContext, generation: Int, subtitlesOnly: Boolean = false): Boolean {
        // Alten Lauf erst abwarten: sein Abbruchpfad persistiert noch für den alten Track.
        productionJob?.let { running ->
            productionJob = null
            running.cancel()
            running.join()
        }
        trackActivationGeneration += 1
        val activation = trackActivationGeneration
        val bookId = activeTranscriptionBookId ?: ""
        val trackKey = PlaybackTranscription.transcriptionTrackKey(player)
        val trackDuration = PlaybackTranscription.currentTranscriptionTrackDuration(player)
        PlayerTranscriptLibrary.activeAccount = TranscriptAccount.current()
        val subtitles = SubtitleLibrary.transcript(context.assetFile, context.trackIndex, trackDuration)
        if (subtitles == null && subtitlesOnly) return false
        val loaded = subtitles ?: PlayerTranscriptLibrary.cache(bookId, context.trackIndex, context.localeIdentifier)
        if (!sessionIsCurrent(generation) || trackActivationGeneration != activation) return true
        activeContext = context
        activeTrackKey = trackKey
        activeTrackDuration = trackDuration
        showsSubtitles = subtitles != null
        // Stand des alten Laufs gilt nicht für diesen Track.
        isProducingTranscript = false
        productionStartLocalTime = 0.0
        productionThroughLocalTime = 0.0
        retryGate.recordProgress()
        _isTranscriptionStalled.value = false
        // iOS gleich: alter Stand (unverfeinerte Wortanfänge) nur, wenn er den Track ganz abdeckt — mit Lücken
        // würde die Produktion ihn beim ersten Zwischenspeichern ersetzen; dann gleich frisch beginnen.
        val usable = loaded?.takeIf { it.isOnsetRefined || it.firstUncoveredTime(0.0, trackDuration) == null }
        trackCache = usable ?: PlayerTranscriptTrackCache(localeIdentifier = context.localeIdentifier, trackIndex = context.trackIndex)

        rebuildDisplayFromCache()
        val playbackLocal = PlaybackTranscription.localPlaybackSeconds(player, context.trackGlobalOffset)
        // Ein Untertitel-Track deckt sich selbst ganz ab — `startProduction` hat dann nichts zu tun.
        startProduction(playbackLocal - PRE_ROLL_SECONDS, generation)
        syncTeleprompterToPlayback(PlaybackTranscription.livePosition(player))
        return true
    }

    private fun rebuildDisplayFromCache() {
        val cache = trackCache
        val context = activeContext
        resetEbookDisplay()
        if (cache == null || context == null) {
            finalizedWords = emptyList()
            lineAccumulator.reset()
            publishWords()
            return
        }
        finalizedWords = PlayerTranscriptTimeline.recognizedWords(cache, context.trackIndex, context.trackGlobalOffset)
        lineAccumulator.rebuildLines(finalizedWords, lineAccumulator.maxCharactersPerLine)
        publishWords()
        updateEbookDisplay()
    }

    /** Erkannter Text, an sicheren Stellen durch den eBook-Text ersetzt. */
    private fun displayWords(): List<PlayerTranscriptWord> =
        ebookDisplay?.let { PlayerTranscriptTimeline.merged(it, finalizedWords) } ?: finalizedWords

    // MARK: - eBook-Text

    /** Text des lokal geladenen EPUBs nebenbei einlesen; der Start wartet nicht darauf. */
    private fun loadEbookText(generation: Int) {
        ebookIndex = null
        if (player.activePlaybackEpisodeId.value != null) return
        val bookId = player.activeBook.value?.id ?: return
        // Nicht abbrechen: der Reader-Sprung wartet womöglich auf denselben Index.
        scope.launch {
            val index = EbookTextIndexProvider.index(bookId)?.index ?: return@launch
            if (!sessionIsCurrent(generation)) return@launch
            ebookIndex = index
            updateEbookDisplay()
        }
    }

    private fun resetEbookDisplay() {
        ebookJob?.cancel()
        ebookJob = null
        ebookDisplay = null
        ebookAlignedWordCount = 0
        wordsEpoch += 1
    }

    /**
     * Abgleich mit dem eBook im Hintergrund auffrischen. Während der Erkennung erst ab
     * [EBOOK_MIN_NEW_WORDS] neuen Wörtern und mit Pausen, die höchstens ein Zehntel der Zeit rechnen lassen.
     */
    private fun updateEbookDisplay() {
        val index = ebookIndex ?: return
        if (showsSubtitles || ebookJob?.isActive == true || !needsEbookUpdate()) return
        ebookJob = scope.launch {
            while (needsEbookUpdate()) {
                val wait = ebookNotBefore - SystemClock.elapsedRealtime()
                if (wait > 0) delay(wait)
                val context = activeContext ?: return@launch
                val words = finalizedWords
                val epoch = wordsEpoch
                val cache = trackCache
                val limit = lineAccumulator.maxCharactersPerLine
                val fullyCovered = !isProducingTranscript && cache?.firstUncoveredTime(0.0, activeTrackDuration) == null
                val bookId = activeTranscriptionBookId ?: return@launch
                val startedAt = SystemClock.elapsedRealtime()
                val (display, lines) = withContext(Dispatchers.Default) {
                    val offset = context.trackGlobalOffset
                    val input = words.map { AlignmentInputWord(it.text.trimEnd(), it.globalStart - offset, it.globalEnd - offset) }
                    val alignment = if (fullyCovered && cache != null) {
                        // Vollständiges Transkript: gespeicherten Abgleich nutzen (derselbe wie für die Sprünge).
                        val stored = cache.allWords.map { AlignmentInputWord(it.t, it.s, it.e) }
                        EbookAlignmentStore.loadOrBuild(TranscriptAccount.current(), bookId, context.trackIndex, context.localeIdentifier, stored, index)
                    } else {
                        EbookAlignmentBuilder.build(input, index)
                    }
                    val display = EbookTextPassages.displayWords(alignment, index, input, offset)
                    display to PlayerTranscriptLineAccumulator().apply {
                        rebuildLines(PlayerTranscriptTimeline.merged(display, words), limit)
                    }
                }
                val finishedAt = SystemClock.elapsedRealtime()
                ebookNotBefore = finishedAt + max(EBOOK_MIN_PAUSE_MS, (finishedAt - startedAt) * 10)
                // Inzwischen umsortiert: Ergebnis passt nicht mehr, nach der Pause neu.
                if (epoch != wordsEpoch) continue
                ebookAlignedWordCount = words.size
                if (display.words.isEmpty() && ebookDisplay == null) continue
                ebookDisplay = display.takeIf { it.words.isNotEmpty() }
                if (lineAccumulator.maxCharactersPerLine == limit) {
                    lineAccumulator = lines
                    if (finalizedWords.size > words.size) lineAccumulator.appendFinalizedWords(finalizedWords.subList(words.size, finalizedWords.size))
                } else {
                    lineAccumulator.rebuildLines(displayWords(), lineAccumulator.maxCharactersPerLine)
                }
                publishWords()
            }
        }
    }

    private fun needsEbookUpdate(): Boolean {
        val change = abs(finalizedWords.size - ebookAlignedWordCount)
        return finalizedWords.isNotEmpty() && change >= if (isProducingTranscript) EBOOK_MIN_NEW_WORDS else 1
    }

    // MARK: - Produktion

    /** iOS: `startProduction(fromLocalTime:generation:)` — Lücke für Lücke bis zum Track-Ende. */
    private fun startProduction(fromLocalTime: Double, generation: Int) {
        val context = activeContext ?: return
        val cache = trackCache ?: return
        val model = activeModel ?: return
        val start: Double = cache.firstUncoveredTime(max(0.0, fromLocalTime), activeTrackDuration) ?: run {
            isProducingTranscript = false
            return
        }
        // Nur bis zum nächsten transkribierten Segment, danach an der nächsten Lücke weiter (iOS gleich).
        val end = cache.nextCoveredStart(start)
        // iOS gleich: mit Vor-/Nachlauf füttern, übernommen wird nur, was in der Lücke beginnt.
        val window = PlayerTranscriptRunWindow(start, end)
        val trackDuration = activeTrackDuration
        productionJob?.cancel()
        productionRunId += 1
        val runId = productionRunId
        val trackIndex = context.trackIndex
        val localeId = context.localeIdentifier
        val bookId = activeTranscriptionBookId ?: ""
        productionStartLocalTime = start
        productionThroughLocalTime = start
        isProducingTranscript = true
        _isTranscriptionStalled.value = false

        productionJob = scope.launch {
            // Hintergrund-Vorproduktion pausiert, solange der Teleprompter selbst produziert.
            PlayerTranscriptLibrary.beginPriorityWork()
            val pending = ArrayList<PlayerTranscriptTrackCache.Word>()
            var through = start
            var segmentStart = start
            var sawWords = false
            // iOS gleich: nur ein Lauf mit finalem Batch hat den Bereich ganz gesehen.
            var sawFinalBatch = false
            try {
                PlayerTranscriptProducer.transcribe(appContext, context.assetFile, window.runStart, window.runEnd, model).collect { batch ->
                    if (!sessionIsCurrent(generation) || activeContext?.trackIndex != trackIndex) throw CancellationException()
                    val kept = batch.words.filter { window.keeps(it.start) }
                    if (kept.isNotEmpty()) {
                        sawWords = true
                        pending.addAll(kept.map { PlayerTranscriptTrackCache.Word(it.text, it.start, it.end) })
                        appendProducedWords(kept, trackIndex)
                    }
                    through = max(through, batch.processedThrough)
                    if (batch.isFinalBatch) sawFinalBatch = true
                    productionThroughLocalTime = through
                    if (through - start >= TranscriptRetryGate.PROGRESS_SECONDS) retryGate.recordProgress()
                    refreshTeleprompterReadiness()
                    if (through - segmentStart >= PlayerTranscriptLibrary.TRANSCRIPT_PERSIST_INTERVAL_SECONDS) {
                        persistProducedSegment(segmentStart, through, pending.toList(), bookId, trackIndex, localeId)
                        pending.clear()
                        segmentStart = through
                    }
                }
                persistProducedSegment(segmentStart, through, pending.toList(), bookId, trackIndex, localeId)
                currentCoroutineContext().ensureActive()
                val completed = sawFinalBatch && productionRunId == runId && sessionIsCurrent(generation) &&
                    activeContext?.trackIndex == trackIndex
                // iOS gleich: Datei endet vor der Server-Dauer (belegt durch den finalen Batch) — Rest ohne Wörter
                // als abgedeckt eintragen, sonst setzte die Positionsverfolgung am Track-Ende immer neu an.
                if (completed && end == null && trackDuration > through + 1) {
                    persistProducedSegment(through, trackDuration, emptyList(), bookId, trackIndex, localeId)
                }
                // Lauf durch, aber kein einziges Wort — sonst bliebe die Karte dauerhaft im Ladezustand.
                if (completed && !sawWords && _transcriptLines.value.isEmpty()) {
                    scope.launch { failTeleprompterSession(PlayerLiveTranscriptionError.transcriptionProgressStalled, generation) }
                }
                if (completed && (end == null || through >= end - 1)) {
                    retryGate.recordProgress()
                } else {
                    productionDidFail(runId, generation)
                }
                if (end != null && completed) {
                    scope.launch { if (productionRunId == runId) startProduction(end, generation) }
                }
            } catch (c: CancellationException) {
                withContext(NonCancellable) {
                    persistProducedSegment(segmentStart, through, pending.toList(), bookId, trackIndex, localeId)
                }
                throw c
            } catch (t: Throwable) {
                withContext(NonCancellable) {
                    persistProducedSegment(segmentStart, through, pending.toList(), bookId, trackIndex, localeId)
                }
                Log.w(TAG, "read along production failed", t)
                productionDidFail(runId, generation)
                // Nur melden, wenn nichts angezeigt werden kann — sonst läuft der Cache-Teil weiter.
                if (_transcriptLines.value.isEmpty() && sessionIsCurrent(generation)) {
                    val message = userMessage(t)
                    scope.launch { failTeleprompterSession(message, generation) }
                }
            } finally {
                PlayerTranscriptLibrary.endPriorityWork()
                if (productionRunId == runId && sessionIsCurrent(generation) && activeContext?.trackIndex == trackIndex) {
                    isProducingTranscript = false
                    refreshTeleprompterReadiness()
                    updateEbookDisplay()
                }
            }
        }
    }

    private fun productionDidFail(runId: Int, generation: Int) {
        if (productionRunId != runId || !sessionIsCurrent(generation)) return
        retryGate.recordFailure(now())
    }

    private fun now(): Double = SystemClock.elapsedRealtime() / 1000.0

    /** Hörstelle abgedeckt? Die letzte Sekunde des Tracks zählt mit (wie `firstUncoveredTime`). */
    private fun isCovered(local: Double): Boolean {
        val cache = trackCache ?: return false
        return cache.covers(local) || cache.firstUncoveredTime(local, activeTrackDuration) == null
    }

    /** iOS: `appendProducedWords` — Normalfall anhängen, sonst einsortieren und neu umbrechen. */
    private fun appendProducedWords(words: List<PlayerTranscriptProducedWord>, trackIndex: Int) {
        val context = activeContext ?: return
        if (context.trackIndex != trackIndex || words.isEmpty()) return
        val offset = context.trackGlobalOffset
        val tail = finalizedWords.lastOrNull()?.globalStart ?: -1.0
        // Frisch produzierte Wörter sind verfeinert (`SpeechOnsetRefiner`) — keine Anzeige-Heuristik.
        val mapped = words.mapIndexed { index, word ->
            PlayerTranscriptWord(
                id = "p-$trackIndex-${Math.round(word.start * 1000)}-$index",
                text = word.text + " ",
                globalStart = offset + word.start,
                globalEnd = max(offset + word.start, offset + word.end),
            )
        }
        val firstStart = mapped.first().globalStart
        if (firstStart > tail) {
            finalizedWords = finalizedWords + mapped
            lineAccumulator.appendFinalizedWords(mapped)
        } else {
            finalizedWords = TranscriptWordMerge.mergedByTime(finalizedWords + mapped)
            wordsEpoch += 1
            lineAccumulator.rebuildLines(displayWords(), lineAccumulator.maxCharactersPerLine)
        }
        publishWords()
        updateEbookDisplay()
    }

    /** iOS: `persistProducedSegment` — mit den beim Produktionsstart eingefangenen Werten. */
    private suspend fun persistProducedSegment(
        start: Double,
        end: Double,
        words: List<PlayerTranscriptTrackCache.Word>,
        bookId: String,
        trackIndex: Int,
        localeIdentifier: String,
    ) {
        if (!(end > start) || bookId.isEmpty()) return
        val merged = PlayerTranscriptLibrary.mergeAndSave(
            PlayerTranscriptTrackCache.Segment(start, end, words), bookId, trackIndex, localeIdentifier,
        )
        if (activeContext?.trackIndex == trackIndex) {
            if (!merged.isOnsetRefined) {
                // iOS gleich: Merge abgelehnt (alter Stand hätte mehr Wörter verloren als dazukamen) — Datei bleibt,
                // der Lauf führt seine Abdeckung im Speicher weiter, damit er nicht dieselbe Lücke erneut ansetzt.
                trackCache?.insert(PlayerTranscriptTrackCache.Segment(start, end, words))
                return
            }
            val replacedLegacy = trackCache?.isOnsetRefined == false && merged.isOnsetRefined
            trackCache = merged
            // Der Merge hat einen alten Stand verworfen: dessen Wörter auch aus der Anzeige nehmen.
            if (replacedLegacy) rebuildDisplayFromCache()
        }
    }

    /** iOS: `followPlaybackPosition` — Track-Wechsel und Sprünge. */
    private fun followPlaybackPosition() {
        if (!_isTeleprompterModeActive.value || !_isEnabled.value) return
        val context = activeContext ?: return
        val generation = sessionGeneration
        if (PlaybackTranscription.transcriptionTrackKey(player) != activeTrackKey) {
            if (isActivatingTrack) return
            isActivatingTrack = true
            scope.launch {
                try {
                    if (!sessionIsCurrent(generation)) return@launch
                    val fresh = PlaybackTranscription.makeTranscriptionAudioContext(player) ?: return@launch
                    if (!sessionIsCurrent(generation)) return@launch
                    // Bisher nur Untertitel, dieser Track hat keine: jetzt doch mit eigener Erkennung.
                    val hasSubtitles = withContext(Dispatchers.IO) { SubtitleLibrary.localFileFor(fresh.assetFile) } != null
                    if (hasSubtitles && activateTrack(fresh.copy(localeIdentifier = context.localeIdentifier), generation, subtitlesOnly = true)) return@launch
                    val model = activeModel
                    if (model == null) {
                        activeTrackKey = PlaybackTranscription.transcriptionTrackKey(player)
                        resetTranscriptContent()
                        try {
                            startRecognition(fresh, PlaybackTranscription.resolvedTranscriptionLanguageTag(player), generation)
                        } catch (c: CancellationException) {
                            throw c
                        } catch (t: Throwable) {
                            failTeleprompterSession(userMessage(t), generation)
                        } finally {
                            if (sessionIsCurrent(generation)) _isPreparing.value = false
                        }
                    } else {
                        activateTrack(fresh.copy(localeIdentifier = recognitionLocale), generation)
                    }
                } finally {
                    isActivatingTrack = false
                }
            }
            return
        }
        val playbackLocal = PlaybackTranscription.localPlaybackSeconds(player, context.trackGlobalOffset)
        if (trackCache == null) return
        if (!TranscriptFollowPolicy.shouldRestartProduction(
                playbackLocal = playbackLocal,
                covered = isCovered(playbackLocal),
                isProducing = isProducingTranscript,
                productionStart = productionStartLocalTime,
                productionThrough = productionThroughLocalTime,
            )
        ) return
        // Gescheiterte Erkennung nicht mit jedem Tick neu ansetzen.
        if (activeModel == null || !retryGate.mayStart(now())) {
            _isTranscriptionStalled.value = activeModel != null
            return
        }
        startProduction(playbackLocal - PRE_ROLL_SECONDS, generation)
    }

    /** iOS: `stopSession()` — Produktion stoppen, bisherigen Stand sichern. */
    private suspend fun stopSession() {
        val job = productionJob
        productionJob = null
        job?.cancel()
        job?.join()
        isProducingTranscript = false
        trackCache = null
        activeContext = null
        activeTrackKey = null
        ebookIndex = null
        resetEbookDisplay()
        productionStartLocalTime = 0.0
        productionThroughLocalTime = 0.0
    }

    private fun failTeleprompterSession(message: String, generation: Int) {
        if (sessionGeneration != generation || !_isTeleprompterModeActive.value) return
        _errorMessage.value = message
        disable(resetError = false)
    }

    private fun sessionIsCurrent(generation: Int): Boolean = _isTeleprompterModeActive.value && sessionGeneration == generation

    private fun setSessionRunning(running: Boolean) {
        if (_isEnabled.value != running) _isEnabled.value = running
    }

    private fun finishTeleprompterMode(resetContent: Boolean) {
        pendingStartupSyncTicks = 0
        _isTeleprompterModeActive.value = false
        setSessionRunning(false)
        _isPreparing.value = false
        _isSessionBusy.value = false
        if (resetContent) resetTranscriptContent()
        _isTeleprompterReady.value = false
        _teleprompterSyncGeneration.value = 0
        _teleprompterSyncedPlaybackTime.value = 0.0
        _modelDownloadProgress.value = null
        _speechModelOffer.value = null
        _localeFallbackNotice.value = null
        activeTranscriptionBookId = null
    }

    private fun handlePlaybackTick() {
        val position = player.globalPosition.value
        if (abs(position - lastTickPosition) > TranscriptRetryGate.JUMP_SECONDS) retryGate.allowOneAttempt()
        lastTickPosition = position
        followPlaybackPosition()
        refreshTeleprompterReadiness()
        if (pendingStartupSyncTicks > 0) {
            pendingStartupSyncTicks -= 1
            syncTeleprompterToPlayback(PlaybackTranscription.livePosition(player))
        }
    }

    private fun resetTranscriptContent() {
        resetEbookDisplay()
        finalizedWords = emptyList()
        lineAccumulator.reset()
        _isTranscriptionStalled.value = false
        _transcriptLines.value = emptyList()
        _isTeleprompterReady.value = false
        reflowFontSize = 0.0
        reflowWidth = 0.0
    }

    private fun publishWords() {
        _transcriptLines.value = if (finalizedWords.isEmpty()) emptyList() else lineAccumulator.publishedLines()
        refreshTeleprompterReadiness()
    }

    /** iOS: `refreshTeleprompterReadiness` — bereit, sobald Text für die aktuelle Stelle vorliegt. */
    private fun refreshTeleprompterReadiness() {
        if (!_isTeleprompterModeActive.value) {
            if (_isTeleprompterReady.value) _isTeleprompterReady.value = false
            return
        }
        val playback = PlaybackTranscription.livePosition(player)
        val local = playback - (activeContext?.trackGlobalOffset ?: 0.0)
        val ready = _transcriptLines.value.isNotEmpty() && TranscriptReadinessPolicy.isReady(
            playback = local,
            covered = isCovered(local),
            isProducing = isProducingTranscript,
            runStart = productionStartLocalTime,
            runThrough = productionThroughLocalTime,
            wasReady = _isTeleprompterReady.value && readyRunId == productionRunId,
        )
        if (ready) readyRunId = productionRunId
        if (ready == _isTeleprompterReady.value) return
        _isTeleprompterReady.value = ready
        if (ready) syncTeleprompterToPlayback(playback)
    }

    /** iOS: `updateTeleprompterContentWidth` — Umbruch an Breite (dp) und Schriftgröße anpassen. */
    fun updateTeleprompterContentWidth(width: Double, layout: PlayerTeleprompterLayout = PlayerTeleprompterMetrics.defaultLayout) {
        val limit = PlayerTeleprompterMetrics.characterLimit(width, layout)
        val layoutChanged = abs(reflowFontSize - layout.fontSize) > 0.01 || abs(reflowWidth - width) > 0.01
        val limitChanged = lineAccumulator.maxCharactersPerLine != limit
        if (!layoutChanged && !limitChanged) return
        reflowFontSize = layout.fontSize
        reflowWidth = width
        if (finalizedWords.isEmpty()) {
            lineAccumulator.maxCharactersPerLine = limit
            return
        }
        lineAccumulator.rebuildLines(displayWords(), limit)
        publishWords()
    }

    /** iOS: `syncTeleprompterToPlayback(at:)` — Anzeige-Uhr der View zurücksetzen. */
    fun syncTeleprompterToPlayback(playbackGlobalTime: Double) {
        _teleprompterSyncedPlaybackTime.value = max(0.0, playbackGlobalTime)
        _teleprompterSyncGeneration.value += 1
        refreshTeleprompterReadiness()
    }

    fun activeWordHit(globalTime: Double): PlayerTranscriptTimeline.WordHit? =
        PlayerTranscriptTimeline.activeWordHit(_transcriptLines.value, globalTime)

    fun fractionalActiveLinePosition(globalTime: Double): Double =
        PlayerTranscriptTimeline.fractionalActiveLinePosition(_transcriptLines.value, globalTime)

    private fun languageName(locale: Locale): String =
        locale.getDisplayLanguage(Locale.getDefault()).takeIf { it.isNotEmpty() }
            ?.replaceFirstChar { it.titlecase(Locale.getDefault()) } ?: locale.toLanguageTag()

    companion object {
        private const val TAG = "ReadAlong"
        const val PRE_ROLL_SECONDS = 4.0
        private const val EBOOK_MIN_NEW_WORDS = 40
        private const val EBOOK_MIN_PAUSE_MS = 2_000L

        @Volatile private var instance: PlayerLiveTranscriptionController? = null

        fun shared(context: Context): PlayerLiveTranscriptionController =
            instance ?: synchronized(this) {
                instance ?: PlayerLiveTranscriptionController(context.applicationContext).also { instance = it }
            }

        fun sharedOrNull(): PlayerLiveTranscriptionController? = instance
    }
}

/**
 * Reine Entscheidungen des Controllers (JUnit-testbar).
 * iOS: `followPlaybackPosition` — Produktion nur neu aufsetzen, wenn die Wiedergabe nicht abgedeckt
 * ist und der laufende Lauf nicht ohnehin auf diese Stelle zuläuft.
 */
object TranscriptFollowPolicy {
    /** So weit darf die Wiedergabe vor dem Produktionsstand liegen, bevor neu aufgesetzt wird. */
    const val PRODUCTION_FOLLOW_TOLERANCE_SECONDS = 30.0

    fun shouldRestartProduction(
        playbackLocal: Double,
        covered: Boolean,
        isProducing: Boolean,
        productionStart: Double,
        productionThrough: Double,
    ): Boolean {
        if (covered) return false
        if (isProducing && playbackLocal >= productionStart - 1 &&
            playbackLocal <= productionThrough + PRODUCTION_FOLLOW_TOLERANCE_SECONDS
        ) return false
        return true
    }
}

/** iOS: `PlayerLiveTranscriptionController.mergedByTime`. */
object TranscriptWordMerge {
    /** Nach Startzeit sortieren (stabil) und Wörter im selben Zeitfenster nur einmal behalten. */
    fun mergedByTime(words: List<PlayerTranscriptWord>): List<PlayerTranscriptWord> {
        val sorted = words.sortedBy { it.globalStart }
        val out = ArrayList<PlayerTranscriptWord>(sorted.size)
        for (word in sorted) {
            val last = out.lastOrNull()
            if (last != null && abs(last.globalStart - word.globalStart) < 0.05 && last.text == word.text) continue
            out.add(word)
        }
        return out
    }
}
