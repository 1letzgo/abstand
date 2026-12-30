@file:OptIn(UnstableApi::class)

package de.letzgo.abstand.player

import android.app.PendingIntent
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.session.CommandButton
import androidx.media3.session.LibraryResult
import androidx.media3.session.MediaConstants
import androidx.media3.session.MediaLibraryService
import androidx.media3.session.MediaSession
import androidx.media3.session.SessionCommand
import androidx.media3.session.SessionError
import androidx.media3.session.SessionResult
import com.google.common.collect.ImmutableList
import com.google.common.util.concurrent.Futures
import com.google.common.util.concurrent.ListenableFuture
import com.google.common.util.concurrent.SettableFuture
import de.letzgo.abstand.data.AbsAudioBookmark
import de.letzgo.abstand.data.AbsStartShelfMergedRow
import de.letzgo.abstand.l10n.tr
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.launch
import java.util.concurrent.ConcurrentHashMap

/**
 * Hintergrund-Wiedergabe + Medienbenachrichtigung + Android Auto (iOS: `audio`-Background-Mode,
 * `MPNowPlayingInfoCenter`/`MPRemoteCommandCenter`, `CarPlaySceneDelegate` + `CarPlayCoordinator`).
 *
 * Hostet die `MediaLibrarySession` um [PlaybackController.sessionPlayer]. Media3 hält den Dienst
 * beim Abspielen im Vordergrund (Standard-Benachrichtigung mit Cover über [CoverBitmapLoader]).
 * Browse-Baum für Android Auto wie die CarPlay-Tabs: „Continue“, „Library“ und „Downloads“, dazu
 * „Bookmarks“, solange ein Hörbuch geladen ist.
 */
class AbstandPlaybackService : MediaLibraryService() {
    private var session: MediaLibrarySession? = null
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    /** Zuletzt gelieferte Zeilen je Media-ID — Abspielwünsche aus dem Auto ohne zweiten Netz-Roundtrip. */
    private val rowsByMediaId = ConcurrentHashMap<String, AbsStartShelfMergedRow>()
    /** Zuletzt gelieferte Lesezeichen je Media-ID (Ordner „Bookmarks“). */
    private val bookmarksByMediaId = ConcurrentHashMap<String, AbsAudioBookmark>()
    /** iOS: `updateNowPlayingBookmarkControls(confirmed: true)` — gefülltes Lesezeichen für [BOOKMARK_CONFIRM_MS]. */
    private val bookmarkConfirmed = MutableStateFlow(false)
    private var bookmarkConfirmJob: Job? = null

    override fun onCreate() {
        super.onCreate()
        val controller = PlaybackController.shared(this)
        val launch = packageManager.getLaunchIntentForPackage(packageName)?.let {
            PendingIntent.getActivity(this, 0, it, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        }
        val builder = MediaLibrarySession.Builder(this, controller.sessionPlayer, LibraryCallback(controller))
            .setBitmapLoader(CoverBitmapLoader(this))
            .setMediaButtonPreferences(mediaButtons(controller))
        launch?.let { builder.setSessionActivity(it) }
        session = builder.build()
        // Chromecast an/aus: Benachrichtigung und Sperrbildschirm bedienen den neuen Player.
        scope.launch { controller.outputChanges.collect { session?.player = controller.sessionPlayer } }
        // Übergang vorbei: die zurückgehaltene Aktualisierung nachholen (nächster Titel oder Ende).
        scope.launch {
            controller.isHandingOver.drop(1).collect { active ->
                val current = session
                if (!active && current != null) onUpdateNotification(current, current.player.playWhenReady && current.player.mediaItemCount > 0)
            }
        }
        // Wieder online: Ordner, die im Auto nur einen Hinweis zeigen, neu laden lassen.
        scope.launch {
            browseSource?.canLoadLibrary?.collect { online ->
                if (!online) return@collect
                val waiting = foldersWithMessage.toList()
                foldersWithMessage.clear()
                waiting.forEach { session?.notifyChildrenChanged(it, AutoBrowseTree.MAX_ITEMS, null) }
            }
        }
        // Skip-Intervalle / Tempo / Sleep-Timer / Lesezeichen-Knopf im Knopf-Layout aktuell halten.
        scope.launch {
            combine(
                combine(
                    controller.skipBackwardSeconds, controller.skipForwardSeconds, controller.playbackRate, controller.sleepTimerMode,
                ) { back, forward, rate, sleep -> listOf(back, forward, rate, sleep) },
                combine(controller.activeBook, controller.activePlaybackEpisodeId) { _, _ -> activeAudiobookId(controller) },
                bookmarkConfirmed,
            ) { layout, audiobook, confirmed -> listOf(layout, audiobook, confirmed) }
                .distinctUntilChanged()
                .collect { session?.setMediaButtonPreferences(mediaButtons(controller)) }
        }
        // Ordner „Bookmarks“ erscheint/verschwindet mit dem laufenden Hörbuch (iOS: `isUpNextButtonEnabled`).
        scope.launch {
            combine(controller.activeBook, controller.activePlaybackEpisodeId) { _, _ -> activeAudiobookId(controller) }
                .distinctUntilChanged()
                .collect {
                    session?.notifyChildrenChanged(AutoBrowseTree.ROOT_ID, Int.MAX_VALUE, null)
                    session?.notifyChildrenChanged(AutoBrowseTree.BOOKMARKS_ID, Int.MAX_VALUE, null)
                }
        }
    }

    /**
     * Beim Wechsel zum nächsten Playlist-Titel ist der Player kurz leer. Media3 würde den Vordergrunddienst dann
     * beenden und ihn bei ausgeschaltetem Display nicht wieder starten dürfen — letzte Benachrichtigung stehen lassen.
     */
    override fun onUpdateNotification(session: MediaSession, startInForegroundRequired: Boolean) {
        if (PlaybackController.shared(this).isHandingOver.value) return
        super.onUpdateNotification(session, startInForegroundRequired)
    }

    /** Ordner, die zuletzt nur einen Hinweis (offline, nicht geladen) gezeigt haben. Nur auf dem Main-Thread. */
    private val foldersWithMessage = mutableSetOf<String>()

    private fun noteMessage(folderId: String, page: AutoFolderPage) {
        if (page.message != null) foldersWithMessage += folderId else foldersWithMessage -= folderId
    }

    override fun onGetSession(controllerInfo: MediaSession.ControllerInfo): MediaLibrarySession? = session

    override fun onTaskRemoved(rootIntent: Intent?) {
        // App weggewischt ohne laufende Wiedergabe: Dienst beenden (wie iOS ohne aktive Audio-Session).
        val player = session?.player
        if (player == null || !player.playWhenReady || player.mediaItemCount == 0) stopSelf()
    }

    override fun onDestroy() {
        scope.cancel()
        session?.release()
        session = null
        super.onDestroy()
    }

    private inner class LibraryCallback(private val controller: PlaybackController) : MediaLibrarySession.Callback {

        override fun onConnect(session: MediaSession, controllerInfo: MediaSession.ControllerInfo): MediaSession.ConnectionResult {
            val sessionCommands = MediaSession.ConnectionResult.DEFAULT_SESSION_AND_LIBRARY_COMMANDS.buildUpon()
                .add(SessionCommand(COMMAND_PLAYBACK_RATE, Bundle.EMPTY))
                .add(SessionCommand(COMMAND_ADD_BOOKMARK, Bundle.EMPTY))
                .add(SessionCommand(COMMAND_SLEEP_EXTEND, Bundle.EMPTY))
                .add(SessionCommand(COMMAND_SLEEP_CANCEL, Bundle.EMPTY))
                .build()
            return MediaSession.ConnectionResult.AcceptedResultBuilder(session)
                .setAvailableSessionCommands(sessionCommands)
                .build()
        }

        override fun onCustomCommand(
            session: MediaSession,
            controllerInfo: MediaSession.ControllerInfo,
            customCommand: SessionCommand,
            args: Bundle,
        ): ListenableFuture<SessionResult> {
            when (customCommand.customAction) {
                // iOS: `CPNowPlayingPlaybackRateButton` → nächstes Tempo-Preset.
                COMMAND_PLAYBACK_RATE -> controller.advancePlaybackRate()
                COMMAND_ADD_BOOKMARK -> return future { addBookmark() }
                COMMAND_SLEEP_EXTEND -> controller.extendSleepTimer(SLEEP_EXTEND_MINUTES)
                COMMAND_SLEEP_CANCEL -> controller.applySleepTimer(minutes = 0)
                else -> return Futures.immediateFuture(SessionResult(SessionError.ERROR_NOT_SUPPORTED))
            }
            return Futures.immediateFuture(SessionResult(SessionResult.RESULT_SUCCESS))
        }

        override fun onGetLibraryRoot(
            session: MediaLibrarySession,
            browser: MediaSession.ControllerInfo,
            params: LibraryParams?,
        ): ListenableFuture<LibraryResult<MediaItem>> {
            val extras = Bundle().apply {
                putInt(MediaConstants.EXTRAS_KEY_CONTENT_STYLE_PLAYABLE, MediaConstants.EXTRAS_VALUE_CONTENT_STYLE_LIST_ITEM)
                putInt(MediaConstants.EXTRAS_KEY_CONTENT_STYLE_BROWSABLE, MediaConstants.EXTRAS_VALUE_CONTENT_STYLE_LIST_ITEM)
            }
            val root = folderItem(AutoBrowseTree.ROOT_ID, "abstand", extras)
            return Futures.immediateFuture(LibraryResult.ofItem(root, LibraryParams.Builder().setExtras(extras).build()))
        }

        override fun onGetItem(
            session: MediaLibrarySession,
            browser: MediaSession.ControllerInfo,
            mediaId: String,
        ): ListenableFuture<LibraryResult<MediaItem>> = future {
            bookmarksByMediaId[mediaId]?.let { return@future LibraryResult.ofItem(bookmarkItem(it), null) }
            AutoFolder.parse(mediaId)?.let { return@future LibraryResult.ofItem(folderItem(it.id, it.title, null), null) }
            AutoBrowseTree.tabTitle(mediaId).takeIf { it.isNotEmpty() }?.let { return@future LibraryResult.ofItem(folderItem(mediaId, it, null), null) }
            val (playlist, rowId) = AutoPlaylistRef.unwrap(mediaId)
            resolveRow(rowId)?.let { LibraryResult.ofItem(playableItem(it, playlist = playlist), null) }
                ?: LibraryResult.ofError(SessionError.ERROR_BAD_VALUE)
        }

        override fun onSearch(
            session: MediaLibrarySession,
            browser: MediaSession.ControllerInfo,
            query: String,
            params: LibraryParams?,
        ): ListenableFuture<LibraryResult<Void>> {
            scope.launch {
                val count = try {
                    searchResults(query, refresh = true).size
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    0
                }
                session.notifySearchResultChanged(browser, query, count, params)
            }
            return Futures.immediateFuture(LibraryResult.ofVoid())
        }

        override fun onGetSearchResult(
            session: MediaLibrarySession,
            browser: MediaSession.ControllerInfo,
            query: String,
            page: Int,
            pageSize: Int,
            params: LibraryParams?,
        ): ListenableFuture<LibraryResult<ImmutableList<MediaItem>>> = future {
            val rows = AutoBrowseTree.page(searchResults(query), page, pageSize)
            LibraryResult.ofItemList(ImmutableList.copyOf(rows.map { playableItem(it) }), params)
        }

        override fun onGetChildren(
            session: MediaLibrarySession,
            browser: MediaSession.ControllerInfo,
            parentId: String,
            page: Int,
            pageSize: Int,
            params: LibraryParams?,
        ): ListenableFuture<LibraryResult<ImmutableList<MediaItem>>> = future {
            val source = browseSource
            val items: List<MediaItem> = when {
                source == null || !source.isLoggedIn -> listOf(messageItem(AutoBrowseTree.MESSAGE_SIGN_IN))
                parentId == AutoBrowseTree.ROOT_ID ->
                    AutoBrowseTree.rootChildIds(hasActiveAudiobook = activeAudiobookId(controller) != null)
                        .map { folderItem(it, AutoBrowseTree.tabTitle(it), null) }
                parentId == AutoBrowseTree.CONTINUE_ID ->
                    rowItems(source.continueListeningRows(), AutoBrowseTree.CONTINUE_SECTION_TITLE, AutoBrowseTree.MESSAGE_NOTHING_IN_PROGRESS)
                parentId == AutoBrowseTree.DOWNLOADS_ID ->
                    rowItems(source.downloadedRows(), AutoBrowseTree.DOWNLOADS_SECTION_TITLE, AutoBrowseTree.MESSAGE_NO_DOWNLOADS)
                parentId == AutoBrowseTree.BOOKMARKS_ID -> bookmarkItems(source)
                parentId == AutoBrowseTree.LIBRARY_ID -> libraryItems(source.libraryRoot().also { noteMessage(parentId, it) }, null)
                else -> AutoFolder.parse(parentId)?.let { f -> libraryItems(source.libraryFolder(f).also { noteMessage(parentId, it) }, f) }.orEmpty()
            }
            LibraryResult.ofItemList(ImmutableList.copyOf(AutoBrowseTree.page(items, page, pageSize)), params)
        }

        override fun onSetMediaItems(
            mediaSession: MediaSession,
            controller: MediaSession.ControllerInfo,
            mediaItems: MutableList<MediaItem>,
            startIndex: Int,
            startPositionMs: Long,
        ): ListenableFuture<MediaSession.MediaItemsWithStartPosition> = future {
            val requested = mediaItems.getOrNull(startIndex.coerceAtLeast(0)) ?: mediaItems.firstOrNull()
            startRequested(requested)
            val player = mediaSession.player
            MediaSession.MediaItemsWithStartPosition(
                listOfNotNull(player.currentMediaItem ?: requested), 0, C.TIME_UNSET,
            )
        }

        override fun onAddMediaItems(
            mediaSession: MediaSession,
            controller: MediaSession.ControllerInfo,
            mediaItems: MutableList<MediaItem>,
        ): ListenableFuture<MutableList<MediaItem>> = future {
            startRequested(mediaItems.firstOrNull())
            listOfNotNull(mediaSession.player.currentMediaItem ?: mediaItems.firstOrNull()).toMutableList()
        }

        override fun onPlaybackResumption(
            mediaSession: MediaSession,
            controller: MediaSession.ControllerInfo,
        ): ListenableFuture<MediaSession.MediaItemsWithStartPosition> = future {
            val source = browseSource
            if (mediaSession.player.currentMediaItem == null && source != null) source.restoreLastPlayback()
            val item = mediaSession.player.currentMediaItem ?: throw UnsupportedOperationException(tr("Nothing to resume"))
            MediaSession.MediaItemsWithStartPosition(listOf(item), 0, mediaSession.player.currentPosition)
        }

        /** iOS: `item.handler` → `model.play(book:)` / `playPodcastEpisode`. */
        private suspend fun startRequested(item: MediaItem?) {
            if (item == null) return
            // Sprachwunsch („Spiele … in abstand“): bester Treffer; ohne Suchtext zuletzt Gehörtes.
            item.requestMetadata.searchQuery?.let { query ->
                if (query.isBlank()) {
                    if (controller.sessionPlayer.currentMediaItem == null) browseSource?.restoreLastPlayback()
                } else {
                    searchResults(query).firstOrNull()?.let { browseSource?.play(it) }
                }
                return
            }
            val mediaId = item.mediaId
            if (AutoBrowseTree.isMessageId(mediaId)) return
            val bookmarkRef = AutoBrowseTree.parse(mediaId) as? AutoBrowseTree.MediaRef.Bookmark
            if (bookmarkRef != null) {
                val mark = bookmarksByMediaId[mediaId]
                    ?: AbsAudioBookmark(libraryItemId = bookmarkRef.libraryItemId, title = "", time = bookmarkRef.time)
                browseSource?.jumpToBookmark(mark)
                return
            }
            // Bereits laufender Titel: nur fortsetzen (Session ruft danach `play()`).
            if (mediaId == controller.sessionPlayer.currentMediaItem?.mediaId) return
            val (playlist, rowId) = AutoPlaylistRef.unwrap(mediaId)
            val row = resolveRow(rowId) ?: return
            if (playlist != null && browseSource?.playInPlaylist(playlist, row) == true) return
            if (rowId != controller.sessionPlayer.currentMediaItem?.mediaId) browseSource?.play(row)
        }
    }

    // MARK: - Lesezeichen (iOS: `CarPlayCoordinator` Now Playing)

    /** iOS: `activeAudiobookId` — laufendes Hörbuch (keine Podcast-Folge), sonst `null`. */
    private fun activeAudiobookId(controller: PlaybackController): String? {
        val id = controller.activeBook.value?.id ?: return null
        return id.takeIf { controller.activePlaybackEpisodeId.value.isNullOrBlank() }
    }

    /** iOS: `addBookmarkFromCarPlay` + `flashBookmarkConfirmation`. */
    private suspend fun addBookmark(): SessionResult {
        val source = browseSource ?: return SessionResult(SessionError.ERROR_SESSION_DISCONNECTED)
        if (!source.addBookmarkFromCar()) return SessionResult(SessionError.ERROR_UNKNOWN)
        bookmarkConfirmJob?.cancel()
        bookmarkConfirmed.value = true
        bookmarkConfirmJob = scope.launch {
            delay(BOOKMARK_CONFIRM_MS)
            bookmarkConfirmed.value = false
        }
        session?.notifyChildrenChanged(AutoBrowseTree.BOOKMARKS_ID, Int.MAX_VALUE, null)
        return SessionResult(SessionResult.RESULT_SUCCESS)
    }

    /** iOS: `showBookmarks` — Lesezeichen des laufenden Hörbuchs; Antippen springt hin und spielt. */
    private fun bookmarkItems(source: BrowseSource): List<MediaItem> {
        val itemId = activeAudiobookId(PlaybackController.shared(this)) ?: return listOf(messageItem(AutoBrowseTree.MESSAGE_NO_BOOKMARKS))
        val marks = AutoBrowseTree.clamped(AutoBrowseTree.bookmarks(source.allBookmarks(), itemId))
        if (marks.isEmpty()) return listOf(messageItem(AutoBrowseTree.MESSAGE_NO_BOOKMARKS))
        return marks.map { mark ->
            bookmarksByMediaId[AutoBrowseTree.bookmarkMediaId(mark)] = mark
            bookmarkItem(mark)
        }
    }

    private fun bookmarkItem(mark: AbsAudioBookmark): MediaItem {
        val timeLabel = browseSource?.bookmarkTimeLabel(mark.time) ?: mark.time.toString()
        val metadata = MediaMetadata.Builder()
            .setTitle(AutoBrowseTree.bookmarkTitle(mark, timeLabel))
            .setArtist(AutoBrowseTree.bookmarkSubtitle(mark, timeLabel))
            .setArtworkUri(browseSource?.coverUrl(mark.libraryItemId)?.let(Uri::parse))
            .setIsPlayable(true)
            .setIsBrowsable(false)
            .setMediaType(MediaMetadata.MEDIA_TYPE_AUDIO_BOOK_CHAPTER)
            .build()
        return MediaItem.Builder().setMediaId(AutoBrowseTree.bookmarkMediaId(mark)).setMediaMetadata(metadata).build()
    }

    // MARK: - Suche und Zuordnung

    /** Letztes Suchergebnis: Auto fragt nach [LibraryCallback.onSearch] seitenweise nach. */
    private var lastSearch: Pair<String, List<AbsStartShelfMergedRow>>? = null

    private suspend fun knownRows(source: BrowseSource): List<AbsStartShelfMergedRow> =
        source.continueListeningRows() + source.downloadedRows() + source.libraryBookRows().orEmpty() + source.podcastEpisodeRows().orEmpty()

    /** Zeile aus dem Speicher; nach einem Kaltstart aus den Quellen nachladen. */
    private suspend fun resolveRow(mediaId: String): AbsStartShelfMergedRow? {
        rowsByMediaId[mediaId]?.let { return it }
        val ref = AutoBrowseTree.parse(mediaId) ?: return null
        val source = browseSource?.takeIf { it.isLoggedIn } ?: return null
        return (AutoBrowseTree.findRow(mediaId, knownRows(source)) ?: source.row(ref))?.also { rowsByMediaId[mediaId] = it }
    }

    private suspend fun searchResults(query: String, refresh: Boolean = false): List<AbsStartShelfMergedRow> {
        if (!refresh) lastSearch?.takeIf { it.first == query }?.let { return it.second }
        val source = browseSource?.takeIf { it.isLoggedIn } ?: return emptyList()
        val local = AutoBrowseTree.search(query, knownRows(source))
        val rows = AutoBrowseTree.clamped(AutoBrowseTree.deduped(local + source.searchRows(query)))
        rows.forEach { rowsByMediaId[AutoBrowseTree.mediaId(it)] = it }
        lastSearch = query to rows
        return rows
    }

    // MARK: - Items

    private fun rowItems(rows: List<AbsStartShelfMergedRow>, groupTitle: String?, emptyMessage: String): List<MediaItem> {
        val clamped = AutoBrowseTree.clamped(rows)
        if (clamped.isEmpty()) return listOf(messageItem(emptyMessage))
        return clamped.map { row ->
            rowsByMediaId[AutoBrowseTree.mediaId(row)] = row
            playableItem(row, groupTitle)
        }
    }

    private fun libraryItems(page: AutoFolderPage, folder: AutoFolder?): List<MediaItem> {
        page.message?.let { return listOf(messageItem(it)) }
        val items = page.entries.map { entry ->
            when (entry) {
                is AutoEntry.Title -> {
                    rowsByMediaId[AutoBrowseTree.mediaId(entry.row)] = entry.row
                    playableItem(entry.row, playlist = entry.playlist)
                }
                is AutoEntry.Folder -> folderItem(
                    entry.folder.id, entry.folder.title,
                    entry.group?.let { Bundle().apply { putString(MediaConstants.EXTRAS_KEY_CONTENT_STYLE_GROUP_TITLE, it) } },
                    entry.subtitle, entry.coverUrl,
                )
            }
        }
        val more = folder?.takeIf { page.hasMore }?.let { folderItem(it.copy(page = it.page + 1).id, tr("Show more"), null) }
        return (items + listOfNotNull(more)).ifEmpty { listOf(messageItem(AutoBrowseTree.MESSAGE_EMPTY)) }
    }

    private fun playableItem(row: AbsStartShelfMergedRow, groupTitle: String? = null, playlist: AutoPlaylistRef? = null): MediaItem {
        val source = browseSource
        val progress = source?.progress(AutoBrowseTree.progressKey(row))
        val extras = Bundle().apply {
            putInt(MediaConstants.EXTRAS_KEY_COMPLETION_STATUS, AutoBrowseTree.completionStatus(progress))
            AutoBrowseTree.completionFraction(progress)?.let { putDouble(MediaConstants.EXTRAS_KEY_COMPLETION_PERCENTAGE, it) }
            groupTitle?.let { putString(MediaConstants.EXTRAS_KEY_CONTENT_STYLE_GROUP_TITLE, it) }
        }
        val isEpisode = row is AbsStartShelfMergedRow.PodcastEpisode
        val metadata = MediaMetadata.Builder()
            .setTitle(AutoBrowseTree.title(row))
            .setArtist(AutoBrowseTree.subtitle(row))
            .setArtworkUri(source?.coverUrl(AutoBrowseTree.coverItemId(row))?.let(Uri::parse))
            .setIsPlayable(true)
            .setIsBrowsable(false)
            .setMediaType(if (isEpisode) MediaMetadata.MEDIA_TYPE_PODCAST_EPISODE else MediaMetadata.MEDIA_TYPE_AUDIO_BOOK)
            .setExtras(extras)
            .build()
        val id = AutoBrowseTree.mediaId(row)
        return MediaItem.Builder().setMediaId(playlist?.mediaId(id) ?: id).setMediaMetadata(metadata).build()
    }

    private fun folderItem(id: String, title: String, extras: Bundle?, subtitle: String? = null, coverUrl: String? = null): MediaItem =
        MediaItem.Builder()
            .setMediaId(id)
            .setMediaMetadata(
                MediaMetadata.Builder()
                    .setTitle(title)
                    // Als `artist`: `subtitle` allein reicht Media3 nicht an Android Auto weiter.
                    .setArtist(subtitle)
                    .setArtworkUri(coverUrl?.let(Uri::parse))
                    .setIsBrowsable(true)
                    .setIsPlayable(false)
                    .setMediaType(MediaMetadata.MEDIA_TYPE_FOLDER_MIXED)
                    .apply { extras?.let { setExtras(it) } }
                    .build(),
            )
            .build()

    /** iOS: `messageSection` — deaktivierte Zeile mit Hinweistext. */
    private fun messageItem(text: String): MediaItem =
        MediaItem.Builder()
            .setMediaId(AutoBrowseTree.messageId(text))
            .setMediaMetadata(MediaMetadata.Builder().setTitle(text).setIsBrowsable(false).setIsPlayable(false).build())
            .build()

    private fun mediaButtons(controller: PlaybackController): List<CommandButton> {
        val back = controller.skipBackwardSeconds.value
        val forward = controller.skipForwardSeconds.value
        val sleep = controller.sleepTimerMode.value
        return listOfNotNull(
            CommandButton.Builder(skipBackIcon(back))
                .setPlayerCommand(Player.COMMAND_SEEK_BACK)
                .setDisplayName(PlaybackSkipDefaults.accessibilityLabel(backward = true, seconds = back))
                .setSlots(CommandButton.SLOT_BACK)
                .build(),
            CommandButton.Builder(skipForwardIcon(forward))
                .setPlayerCommand(Player.COMMAND_SEEK_FORWARD)
                .setDisplayName(PlaybackSkipDefaults.accessibilityLabel(backward = false, seconds = forward))
                .setSlots(CommandButton.SLOT_FORWARD)
                .build(),
            CommandButton.Builder(CommandButton.ICON_PLAYBACK_SPEED)
                .setSessionCommand(SessionCommand(COMMAND_PLAYBACK_RATE, Bundle.EMPTY))
                .setDisplayName(tr("Speed %1\$s×", formatRate(controller.playbackRate.value)))
                .setSlots(CommandButton.SLOT_OVERFLOW)
                .build(),
            // iOS: `CPNowPlayingImageButton(bookmark/bookmark.fill)` — nur bei laufendem Hörbuch.
            activeAudiobookId(controller)?.let {
                val confirmed = bookmarkConfirmed.value
                CommandButton.Builder(if (confirmed) CommandButton.ICON_BOOKMARK_FILLED else CommandButton.ICON_BOOKMARK_UNFILLED)
                    .setSessionCommand(SessionCommand(COMMAND_ADD_BOOKMARK, Bundle.EMPTY))
                    .setDisplayName(if (confirmed) tr("Bookmark added") else tr("Add bookmark"))
                    .setSlots(CommandButton.SLOT_OVERFLOW)
                    .build()
            },
            // Sleep-Timer nur, solange er läuft; ein Kapitel-Timer lässt sich nur beenden.
            if (sleep is SleepTimerMode.Minutes) sleepButton(CommandButton.ICON_PLUS_CIRCLE_FILLED, COMMAND_SLEEP_EXTEND, tr("Sleep timer +%1\$s min", SLEEP_EXTEND_MINUTES)) else null,
            if (sleep != SleepTimerMode.Off) sleepButton(CommandButton.ICON_MINUS_CIRCLE_FILLED, COMMAND_SLEEP_CANCEL, tr("Turn off sleep timer")) else null,
        )
    }

    private fun sleepButton(icon: Int, command: String, name: String): CommandButton =
        CommandButton.Builder(icon)
            .setSessionCommand(SessionCommand(command, Bundle.EMPTY))
            .setDisplayName(name)
            .setSlots(CommandButton.SLOT_OVERFLOW)
            .build()

    private fun <T> future(block: suspend () -> T): ListenableFuture<T> {
        val f = SettableFuture.create<T>()
        scope.launch {
            try {
                f.set(block())
            } catch (e: Throwable) {
                f.setException(e)
            }
        }
        return f
    }

    companion object {
        /** Datenquelle für Android Auto — vom Integrator in `Application.onCreate` gesetzt. */
        @Volatile var browseSource: BrowseSource? = null

        const val COMMAND_PLAYBACK_RATE = "de.letzgo.abstand.PLAYBACK_RATE"
        const val COMMAND_ADD_BOOKMARK = "de.letzgo.abstand.ADD_BOOKMARK"

        /** iOS: `bookmarkConfirmSeconds` (2 s). */
        private const val BOOKMARK_CONFIRM_MS = 2_000L
        const val COMMAND_SLEEP_EXTEND = "de.letzgo.abstand.SLEEP_EXTEND"
        const val COMMAND_SLEEP_CANCEL = "de.letzgo.abstand.SLEEP_CANCEL"
        private const val SLEEP_EXTEND_MINUTES = 5

        private fun skipBackIcon(seconds: Int): Int = when (seconds) {
            5 -> CommandButton.ICON_SKIP_BACK_5
            10 -> CommandButton.ICON_SKIP_BACK_10
            15 -> CommandButton.ICON_SKIP_BACK_15
            30 -> CommandButton.ICON_SKIP_BACK_30
            else -> CommandButton.ICON_SKIP_BACK
        }

        private fun skipForwardIcon(seconds: Int): Int = when (seconds) {
            5 -> CommandButton.ICON_SKIP_FORWARD_5
            10 -> CommandButton.ICON_SKIP_FORWARD_10
            15 -> CommandButton.ICON_SKIP_FORWARD_15
            30 -> CommandButton.ICON_SKIP_FORWARD_30
            else -> CommandButton.ICON_SKIP_FORWARD
        }

        private fun formatRate(rate: Float): String =
            if (rate == rate.toInt().toFloat()) rate.toInt().toString() else rate.toString()
    }
}
