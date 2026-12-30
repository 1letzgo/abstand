package de.letzgo.abstand.wear

import de.letzgo.abstand.watchlink.PhoneUpdate
import de.letzgo.abstand.watchlink.WatchCodec
import de.letzgo.abstand.watchlink.WatchProgressRules
import de.letzgo.abstand.watchlink.WatchReport
import de.letzgo.abstand.watchlink.WatchTitle
import de.letzgo.abstand.watchlink.WatchTrack
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import java.io.File
import java.util.UUID

/** Ein Titel auf der Uhr; [position] und [updatedAt] sind der Stand hier, nicht der des Handys. */
@Serializable
data class StoredTitle(val contents: PhoneUpdate.Contents, val position: Double, val updatedAt: Long, val isComplete: Boolean = false) {
    val title: WatchTitle get() = contents.title.copy(position = position, updatedAt = updatedAt)
    val key: String get() = contents.title.key
    val account: String get() = contents.account
}

/**
 * Dateien und Fortschritt auf der Uhr: `titles/<Titel>/title.json` neben den Audiodateien,
 * `reports.json` = noch nicht vom Handy bestätigter Fortschritt. Aufruf nur vom Main-Thread.
 */
class WatchLibrary(private val root: File) {
    private val titlesDir = File(root, "titles")
    private val reportsFile = File(root, "reports.json")

    private val _titles = MutableStateFlow(load())
    val titles: StateFlow<List<StoredTitle>> = _titles.asStateFlow()

    private var reports: List<WatchReport> = read(reportsFile, ListSerializer(WatchReport.serializer())).orEmpty()

    /** Noch nie verschickte Meldungen dürfen wachsen; verschickte nicht, sonst zählte Hörzeit doppelt. */
    private val growing = HashSet<String>()
    private var wereGrowing: Set<String> = emptySet()

    fun title(key: String): StoredTitle? = _titles.value.firstOrNull { it.key == key }

    // MARK: - Dateien

    /** Neue Dateiliste vom Handy; schon Geladenes bleibt, wenn sich die Dateien nicht geändert haben. */
    fun save(contents: PhoneUpdate.Contents): StoredTitle {
        val old = title(contents.title.key)
        if (old != null && (old.contents.tracks != contents.tracks || old.account != contents.account)) remove(old.key)
        val kept = title(contents.title.key)
        val phone = contents.title
        val usePhone = kept == null || WatchProgressRules.adoptsPhonePosition(phone.updatedAt, kept.updatedAt, isPlayingOnWatch = false)
        val stored = StoredTitle(contents, if (usePhone) phone.position else kept!!.position, if (usePhone) phone.updatedAt else kept!!.updatedAt)
        return put(stored.copy(isComplete = missingTracks(stored).isEmpty()))
    }

    fun remove(key: String) {
        folder(key).deleteRecursively()
        _titles.value = _titles.value.filterNot { it.key == key }
    }

    fun file(stored: StoredTitle, track: WatchTrack) = File(folder(stored.key), "track_${track.index}.${safe(track.extension)}")

    fun partFile(stored: StoredTitle, track: WatchTrack) = File(folder(stored.key), "track_${track.index}.part")

    fun missingTracks(stored: StoredTitle): List<WatchTrack> = stored.contents.tracks.filter { file(stored, it).length() != it.size }

    /** Wie viel von allen Dateien schon da ist, samt der gerade laufenden. */
    fun loadedBytes(stored: StoredTitle): Long = stored.contents.tracks.sumOf { track ->
        file(stored, track).length().takeIf { it > 0 } ?: minOf(partFile(stored, track).length(), track.size)
    }

    /** Datei vollständig: umbenennen und merken, ob damit der ganze Titel da ist. */
    fun finishTrack(stored: StoredTitle, track: WatchTrack): Boolean {
        val part = partFile(stored, track)
        if (part.length() != track.size || !part.renameTo(file(stored, track))) return false
        title(stored.key)?.let { put(it.copy(isComplete = missingTracks(it).isEmpty())) }
        return true
    }

    // MARK: - Fortschritt

    /** Fortschritt aus der Wiedergabe auf der Uhr; bleibt als Meldung liegen, bis das Handy sie bestätigt. */
    fun record(key: String, position: Double, listenedSeconds: Int, isFinished: Boolean, now: Long) {
        val stored = title(key) ?: return
        val at = maxOf(now, stored.updatedAt + 1)
        put(stored.copy(position = if (isFinished) 0.0 else position, updatedAt = at))
        val title = stored.contents.title
        val open = reports.lastOrNull { it.id in growing && it.itemId == title.itemId && it.episodeId == title.episodeId && !it.isFinished }
        val report = WatchReport(
            id = open?.id ?: UUID.randomUUID().toString().also { growing += it },
            account = stored.account, itemId = title.itemId, episodeId = title.episodeId,
            position = position, duration = title.duration, isFinished = isFinished, updatedAt = at,
            listenedSeconds = (open?.listenedSeconds ?: 0) + listenedSeconds,
        )
        saveReports(reports.filterNot { it.id == report.id } + report)
    }

    /** Offenes für [account] (`null` = noch unbekannt); ab jetzt wächst keine dieser Meldungen mehr. */
    fun reportsToSend(account: String?): List<WatchReport> =
        reports.filter { account == null || it.account == account }.take(MAX_REPORTS).also { sending ->
            wereGrowing = sending.map { it.id }.filterTo(HashSet()) { it in growing }
            growing -= wereGrowing
        }

    /** Sicher nicht verschickt: ohne Handy soll nicht jede Minute eine neue Meldung dazukommen. */
    fun notSent() {
        growing += wereGrowing
    }

    fun confirmReports(ids: Collection<String>) {
        if (reports.any { it.id in ids }) saveReports(reports.filterNot { it.id in ids })
    }

    /** Auf dem Handy oder einem anderen Gerät weitergehört: von dort weitermachen. */
    fun adoptPhonePosition(phone: WatchTitle, isPlayingHere: Boolean) {
        val stored = title(phone.key) ?: return
        if (reports.any { it.itemId == phone.itemId && it.episodeId == phone.episodeId }) return
        if (WatchProgressRules.adoptsPhonePosition(phone.updatedAt, stored.updatedAt, isPlayingHere)) {
            put(stored.copy(position = phone.position, updatedAt = phone.updatedAt))
        }
    }

    /** Das Handy spielt genau hier: gilt immer, auch gegen offene Meldungen. */
    fun moveTo(key: String, position: Double, now: Long) {
        title(key)?.let { put(it.copy(position = position, updatedAt = maxOf(now, it.updatedAt + 1))) }
    }

    // MARK: - Ablage

    private fun put(stored: StoredTitle): StoredTitle {
        write(File(folder(stored.key).apply { mkdirs() }, "title.json"), StoredTitle.serializer(), stored)
        val others = _titles.value
        _titles.value = if (others.any { it.key == stored.key }) others.map { if (it.key == stored.key) stored else it } else others + stored
        return stored
    }

    private fun load(): List<StoredTitle> = titlesDir.listFiles().orEmpty().sortedBy { it.name }
        .mapNotNull { read(File(it, "title.json"), StoredTitle.serializer()) }
        .map { it.copy(isComplete = missingTracks(it).isEmpty()) }

    private fun saveReports(next: List<WatchReport>) {
        reports = next
        write(reportsFile, ListSerializer(WatchReport.serializer()), next)
    }

    private fun folder(key: String) = File(titlesDir, safe(key))

    private fun safe(name: String) = name.replace(Regex("[^A-Za-z0-9_-]"), "_")

    private fun <T> read(file: File, serializer: KSerializer<T>): T? =
        runCatching { WatchCodec.json.decodeFromString(serializer, file.readText()) }.getOrNull()

    /** Erst daneben schreiben: ein leerer Akku mitten im Speichern darf den alten Stand nicht zerstören. */
    private fun <T> write(file: File, serializer: KSerializer<T>, value: T) {
        val next = File(file.parentFile, "${file.name}.new")
        runCatching {
            next.writeText(WatchCodec.json.encodeToString(serializer, value))
            next.renameTo(file)
        }
    }

    private companion object {
        /** Passt gepackt sicher in eine Nachricht (100 KB); der Rest folgt beim nächsten Mal. */
        const val MAX_REPORTS = 200
    }
}
