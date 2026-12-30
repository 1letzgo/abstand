package de.letzgo.abstand.logic

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull

/**
 * Untertiteldateien neben den Audiodateien (.vtt, .srt, .lrc): lesen, den Tracks zuordnen und in das
 * Format der Texterkennung bringen. Reine Logik ohne Netz und Dateien (Laden: `SubtitleLibrary`).
 */
object SubtitleFiles {
    /** Unterstützte Endungen, bei gleichem Namen gewinnt die vordere. */
    val EXTENSIONS = listOf("vtt", "srt", "lrc")

    /** Letzte Zeile einer .lrc hat kein Ende, und Zeilen nach langer Pause sollen nicht stehen bleiben. */
    private const val LRC_MAX_LINE_SECONDS = 12.0
    private const val LRC_LAST_LINE_SECONDS = 5.0

    /** Ein Textstück mit seinen Zeiten in Sekunden ab Track-Anfang. */
    data class Cue(val start: Double, val end: Double, val text: String)

    // MARK: - Zuordnung

    /** Eine passende Untertiteldatei: [trackIndex] = `index` des Servers, [ino] = Kennung für den Abruf. */
    data class Match(val trackIndex: Int, val ino: String, val extension: String)

    private class Named(val ino: String, val path: String) {
        val name: String = path.substringAfterLast('/')
        val ext: String = name.substringAfterLast('.', "").lowercase()
        val pathStem: String = path.lowercase().removeSuffix(".$ext")
        val stem: String = name.lowercase().removeSuffix(".$ext")
    }

    /**
     * Untertitel je Track aus der Antwort von `api/items/:id?expanded=1`. Gleicher Pfad vor gleichem Namen
     * vor Namen mit Sprachzusatz (`Kapitel 1.de.srt`); gibt es nur eine Audiodatei, zählt jede Untertiteldatei.
     */
    fun matches(item: JsonObject, episodeId: String?, languageTag: String? = null): List<Match> {
        val subtitles = item.array("libraryFiles").mapNotNull { it.named() }.filter { it.ext in EXTENSIONS }
        if (subtitles.isEmpty()) return emptyList()
        val media = item["media"] as? JsonObject ?: return emptyList()
        val episode = episodeId?.takeIf { it.isNotBlank() }
        val tracks: List<Pair<Int, Named>> = if (episode != null) {
            val row = media.array("episodes").firstOrNull { it.text("id") == episode } ?: return emptyList()
            val file = (row["audioFile"] as? JsonObject)?.named() ?: return emptyList()
            listOf(((row["audioTrack"] as? JsonObject)?.number("index") ?: 1) to file)
        } else {
            val files = media.array("audioFiles").filterNot { it["exclude"]?.let { e -> (e as? JsonPrimitive)?.content == "true" } ?: false }
            val byIno = files.mapNotNull { it.named() }.associateBy { it.ino }
            val listed = media.array("tracks").mapNotNull { t ->
                val index = t.number("index") ?: return@mapNotNull null
                val file = t.named() ?: byIno[t.text("ino")] ?: files.firstOrNull { it.number("index") == index }?.named()
                file?.let { index to it }
            }
            listed.ifEmpty { files.mapNotNull { f -> f.named()?.let { (f.number("index") ?: return@mapNotNull null) to it } } }
        }
        val stemCount = tracks.groupingBy { it.second.stem }.eachCount()
        // Podcast: die Dateien aller Folgen liegen in einem Ordner, da zählt nur der Name.
        val single = tracks.size == 1 && episode == null
        val language = languageTag?.substringBefore('-')?.lowercase()?.take(2)?.takeIf { it.isNotEmpty() }
        return tracks.mapNotNull { (index, audio) ->
            val uniqueName = stemCount[audio.stem] == 1
            fun rank(s: Named): Int? = when {
                s.pathStem == audio.pathStem -> 0
                uniqueName && s.stem == audio.stem -> 1
                s.pathStem.startsWith(audio.pathStem + ".") || uniqueName && s.stem.startsWith(audio.stem + ".") ->
                    if (language != null && s.stem.substringAfterLast('.').startsWith(language)) 2 else 3
                single -> 4
                else -> null
            }
            subtitles.mapNotNull { s -> rank(s)?.let { it to s } }
                .minWithOrNull(compareBy({ it.first }, { EXTENSIONS.indexOf(it.second.ext) }, { it.second.path }))
                ?.let { Match(index, it.second.ino, it.second.ext) }
        }
    }

    private fun JsonObject.array(key: String): List<JsonObject> = (this[key] as? JsonArray)?.mapNotNull { it as? JsonObject }.orEmpty()
    private fun JsonObject.text(key: String): String? = (this[key] as? JsonPrimitive)?.contentOrNull
    private fun JsonObject.number(key: String): Int? = (this[key] as JsonElement? as? JsonPrimitive)?.doubleOrNull?.toInt()
    private fun JsonObject.named(): Named? {
        val ino = text("ino")?.takeIf { it.isNotEmpty() } ?: return null
        val meta = this["metadata"] as? JsonObject ?: return null
        val path = meta.text("relPath")?.takeIf { it.isNotBlank() } ?: meta.text("filename")?.takeIf { it.isNotBlank() } ?: return null
        return Named(ino, path)
    }

    // MARK: - Lesen

    fun parse(text: String, extension: String): List<Cue> {
        val lines = text.removePrefix("\uFEFF").replace("\r\n", "\n").replace('\r', '\n').split('\n')
        val cues = if (extension.lowercase() == "lrc") parseLrc(lines) else parseTimed(lines)
        return cues.filter { it.end > it.start && it.text.isNotBlank() }.sortedBy { it.start }
    }

    private val ARROW = Regex("""((?:\d+:)?\d{1,2}:\d{1,2}[.,]\d{1,3})\s*-->\s*((?:\d+:)?\d{1,2}:\d{1,2}[.,]\d{1,3})""")

    /** .srt und .vtt: Zeitzeile, danach Text bis zur Leerzeile. Alles andere (Nummern, NOTE, STYLE) fällt weg. */
    private fun parseTimed(lines: List<String>): List<Cue> {
        val cues = ArrayList<Cue>()
        var i = 0
        while (i < lines.size) {
            val m = ARROW.find(lines[i])
            i += 1
            if (m == null) continue
            val body = ArrayList<String>()
            while (i < lines.size && lines[i].isNotBlank() && ARROW.find(lines[i]) == null) { body.add(lines[i]); i += 1 }
            cues.add(Cue(seconds(m.groupValues[1]) ?: continue, seconds(m.groupValues[2]) ?: continue, body.joinToString(" ")))
        }
        return cues
    }

    private val LRC_TIME = Regex("""^\s*\[(\d+:\d{1,2}(?:[.:]\d{1,3})?)]""")
    private val LRC_OFFSET = Regex("""^\s*\[offset:\s*([+-]?\d+)\s*]""", RegexOption.IGNORE_CASE)

    private fun parseLrc(lines: List<String>): List<Cue> {
        var offset = 0.0
        val starts = ArrayList<Pair<Double, String>>()
        for (line in lines) {
            LRC_OFFSET.find(line)?.let { offset = it.groupValues[1].toDouble() / 1000 }
            val times = ArrayList<Double>()
            var rest = line
            while (true) {
                val m = LRC_TIME.find(rest) ?: break
                seconds(m.groupValues[1])?.let(times::add)
                rest = rest.substring(m.range.last + 1)
            }
            // Positiver Versatz: Text erscheint früher.
            times.forEach { starts.add(maxOf(0.0, it - offset) to rest.trim()) }
        }
        val sorted = starts.sortedBy { it.first }
        return sorted.mapIndexed { i, (start, text) ->
            val next = sorted.getOrNull(i + 1)?.first ?: (start + LRC_LAST_LINE_SECONDS)
            Cue(start, minOf(next, start + LRC_MAX_LINE_SECONDS), text)
        }
    }

    /** `1:02:03,456`, `02:03.4` oder (nur .lrc) `02:03:45`. */
    private fun seconds(raw: String): Double? {
        val s = raw.replace(',', '.')
        val fraction = s.substringAfter('.', "")
        val parts = s.substringBefore('.').split(':').map { it.toIntOrNull() ?: return null }
        if (parts.size == 3 && fraction.isEmpty()) return parts[0] * 60 + parts[1] + parts[2] / 100.0
        val whole = parts.fold(0) { acc, p -> acc * 60 + p }
        return whole + (if (fraction.isEmpty()) 0.0 else "0.$fraction".toDouble())
    }

    // MARK: - Wörter

    private val INNER_TIME = Regex("""<((?:\d+:)?\d{1,2}:\d{1,2}[.,]\d{1,3})>""")
    private val TAG = Regex("""<[^>]*>|\{\\[^}]*\}""")

    /** Wörter mit Zeiten; steht im Text keine Zeit je Wort, wird die Dauer nach Wortlänge verteilt. */
    fun words(cues: List<Cue>): List<PlayerTranscriptTrackCache.Word> = cues.flatMap { cue ->
        val pieces = ArrayList<Cue>()
        var start = cue.start
        var from = 0
        for (m in INNER_TIME.findAll(cue.text)) {
            val at = seconds(m.groupValues[1]) ?: continue
            if (at < start || at > cue.end) continue
            pieces.add(Cue(start, at, cue.text.substring(from, m.range.first)))
            start = at
            from = m.range.last + 1
        }
        pieces.add(Cue(start, cue.end, cue.text.substring(from)))
        pieces.flatMap(::spread)
    }

    private fun spread(cue: Cue): List<PlayerTranscriptTrackCache.Word> {
        val words = plain(cue.text).split(' ').filter { it.isNotEmpty() }
        if (words.isEmpty()) return emptyList()
        val total = words.sumOf { it.length + 1 }.toDouble()
        var at = cue.start
        return words.map { word ->
            val end = at + (cue.end - cue.start) * (word.length + 1) / total
            PlayerTranscriptTrackCache.Word(word, at, end).also { at = end }
        }
    }

    private fun plain(text: String): String = text.replace(TAG, "")
        .replace("&nbsp;", " ").replace("&lt;", "<").replace("&gt;", ">").replace("&quot;", "\"").replace("&#39;", "'").replace("&amp;", "&")
        .replace(Regex("""\s+"""), " ").trim()

    /** Fertiges Transkript, das den ganzen Track abdeckt: die eigene Texterkennung hat dann nichts zu tun. */
    fun transcript(cues: List<Cue>, trackIndex: Int, localeIdentifier: String, duration: Double): PlayerTranscriptTrackCache? {
        val words = words(cues)
        if (words.isEmpty()) return null
        return PlayerTranscriptTrackCache(
            localeIdentifier = localeIdentifier, trackIndex = trackIndex,
            segments = listOf(PlayerTranscriptTrackCache.Segment(0.0, maxOf(duration, words.last().e), words)),
        )
    }
}
