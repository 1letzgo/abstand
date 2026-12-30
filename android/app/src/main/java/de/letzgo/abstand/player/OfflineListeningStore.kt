package de.letzgo.abstand.player

import de.letzgo.abstand.data.AbsApiClient
import de.letzgo.abstand.data.AbsJson
import de.letzgo.abstand.data.AbsLocalSession
import de.letzgo.abstand.data.AbsUserMediaProgress
import de.letzgo.abstand.data.Keys
import de.letzgo.abstand.data.Prefs
import de.letzgo.abstand.logic.OfflineListeningEntry
import de.letzgo.abstand.logic.OfflineListeningLog
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer

/**
 * iOS: `AppModelOffline.swift` (`mutateOfflineListeningLog`, `flushPendingOfflineListeningTime`) — dauerhaft
 * gespeicherte Hörzeit, die nicht über eine Play-Session beim Server ankam. Je Server **und** Benutzer.
 *
 * Jede Änderung liest frisch und schreibt sofort auf die Platte: Player, Uhr und Übertragung greifen parallel zu.
 */
object OfflineListeningStore {
    private const val BATCH_SIZE = 50

    private val _revision = MutableStateFlow(0)
    /** Zählt bei jeder Änderung hoch, die in der Hörstatistik sichtbar ist. */
    val revision: StateFlow<Int> = _revision.asStateFlow()

    fun storageKey(normalizedServerURL: String?, userId: String?): String = scoped(Keys.offlineListeningLog, normalizedServerURL, userId)

    /** iOS: `progressGuardStorageKey(base:)`. */
    private fun scoped(base: String, normalizedServerURL: String?, userId: String?): String {
        val u = normalizedServerURL.orEmpty()
        if (u.isEmpty()) return base
        val uid = userId?.trim().orEmpty()
        return if (uid.isEmpty()) "$base.$u" else "$base.$u.$uid"
    }

    fun encode(log: OfflineListeningLog): String = AbsJson.encoder.encodeToString(OfflineListeningLog.serializer(), log)

    fun decode(text: String?): OfflineListeningLog =
        text?.let { runCatching { AbsJson.decoder.decodeFromString(OfflineListeningLog.serializer(), it) }.getOrNull() } ?: OfflineListeningLog()

    fun load(storageKey: String): OfflineListeningLog = decode(Prefs.string(storageKey))

    /** @param refreshesDisplay `false`, wenn der Aufrufer die Statistik gleich selbst neu setzt. */
    @Synchronized
    fun mutate(storageKey: String, refreshesDisplay: Boolean = true, change: (OfflineListeningLog) -> OfflineListeningLog): OfflineListeningLog {
        val before = load(storageKey)
        val after = change(before)
        if (after != before) {
            if (after.isEmpty) Prefs.commitString(storageKey, null) else Prefs.commitString(storageKey, encode(after))
            if (refreshesDisplay) _revision.value++
        }
        return after
    }

    /**
     * iOS: `logOfflineListening` — [storageKey] hält der Aufrufer vor dem ersten Suspend fest, damit ein
     * Account-Wechsel die Zeit nicht dem nächsten Benutzer gutschreibt.
     */
    fun add(snapshot: PlaybackController.LocalPlaybackSyncSnapshot, storageKey: String, at: Long = System.currentTimeMillis()) {
        if (snapshot.timeListened <= 0) return
        mutate(storageKey) { log ->
            log.adding(
                seconds = snapshot.timeListened, libraryItemId = snapshot.libraryItemId.trim(), episodeId = snapshot.episodeId?.trim(),
                position = maxOf(0.0, snapshot.position), duration = maxOf(0.0, snapshot.duration),
                title = snapshot.title, author = snapshot.author, at = at,
            ).pruned(System.currentTimeMillis())
        }
    }

    /** Fortschritt zurückgesetzt: noch nicht übertragene Zeit dieses Titels verwerfen. */
    fun remove(progressKey: String, storageKey: String) {
        mutate(storageKey) { it.removingProgressKey(progressKey) }
    }

    /**
     * Frühere Fassung: nur Sekunden je Titel ohne Datum. Tag und Stelle kommen aus der lokalen Fortschrittszeile;
     * erst aufrufen, wenn diese geladen ist. Der globale Key gehört zum damals aktiven Account.
     */
    @Synchronized
    fun migrateLegacy(normalizedServerURL: String?, userId: String?, now: Long = System.currentTimeMillis(), progress: (String) -> AbsUserMediaProgress?) {
        if (normalizedServerURL.isNullOrEmpty() || userId.isNullOrBlank()) return
        val target = storageKey(normalizedServerURL, userId)
        val base = Keys.pendingOfflineListeningSeconds
        for (key in setOf(scoped(base, normalizedServerURL, userId), base)) {
            val text = Prefs.string(key) ?: continue
            mutate(target) { log -> addingLegacy(log, text, now, progress) }
            Prefs.commitString(key, null)
        }
    }

    internal fun addingLegacy(log: OfflineListeningLog, text: String, now: Long, progress: (String) -> AbsUserMediaProgress?): OfflineListeningLog {
        val rows = runCatching { AbsJson.decoder.decodeFromString(MapSerializer(String.serializer(), Int.serializer()), text) }.getOrNull().orEmpty()
        return rows.entries.fold(log) { acc, (key, seconds) ->
            val p = progress(key) ?: return@fold acc
            acc.adding(
                seconds = seconds, libraryItemId = p.libraryItemId, episodeId = p.episodeId, position = p.currentTime,
                duration = p.duration, at = minOf(p.lastUpdate?.takeIf { it > 0 } ?: now, now),
            )
        }
    }

    private val flushing = Mutex()

    /**
     * Alles Offene senden. Bei Fehlern bleibt der Rest liegen; erneutes Senden zählt nie doppelt, weil jeder
     * Eintrag seine `id` behält. [isCurrent] bricht nach einem Account- oder Client-Wechsel ab.
     */
    suspend fun flush(client: AbsApiClient, storageKey: String, isCurrent: () -> Boolean) {
        if (load(storageKey).unsent.isEmpty() || !flushing.tryLock()) return
        try {
            for (batch in load(storageKey).unsent.chunked(BATCH_SIZE)) {
                if (!isCurrent()) return
                val results = client.syncLocalSessions(batch.map(::session), PlaybackController.stableDeviceId(), PlaybackController.appVersion())
                    .associateBy { it.id }
                mutate(storageKey) { log ->
                    batch.fold(log) { acc, entry ->
                        val r = results[entry.id]
                        when {
                            r == null -> acc
                            r.success -> acc.markingSent(entry)
                            r.isGone -> acc.removingId(entry.id)
                            else -> acc
                        }
                    }.pruned(System.currentTimeMillis())
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            // Bleibt gespeichert und geht beim nächsten Kontakt raus.
        } finally {
            flushing.unlock()
        }
    }

    internal fun session(e: OfflineListeningEntry) = AbsLocalSession(
        id = e.id, libraryItemId = e.libraryItemId, episodeId = e.episodeId,
        mediaType = if (e.episodeId == null) "book" else "podcast",
        displayTitle = e.title, displayAuthor = e.author, duration = e.duration, currentTime = e.position,
        timeListening = e.seconds, startedAt = e.startedAt, updatedAt = e.updatedAt,
        date = e.day, dayOfWeek = OfflineListeningLog.weekday(e.day),
        playMethod = 3, mediaPlayer = "ios",
    )
}
