package de.letzgo.abstand.watchlink

/** Rechnen über mehrere Audiodateien hinweg. */
object WatchTracks {
    /** Datei (Listenplatz) und Sekunde darin für eine Stelle im ganzen Titel. */
    fun locate(tracks: List<WatchTrack>, position: Double): Pair<Int, Double> {
        if (tracks.isEmpty()) return 0 to 0.0
        val index = tracks.indexOfLast { it.start <= position + 0.001 }.coerceAtLeast(0)
        val track = tracks[index]
        return index to (position - track.start).coerceIn(0.0, maxOf(0.0, track.duration))
    }

    fun position(tracks: List<WatchTrack>, index: Int, seconds: Double): Double = (tracks.getOrNull(index)?.start ?: 0.0) + maxOf(0.0, seconds)

    fun chapter(chapters: List<WatchChapter>, position: Double): String = chapters.lastOrNull { it.start <= position + 0.25 }?.title.orEmpty()
}

/** Wer recht hat, wenn Uhr und Handy denselben Titel kennen. */
object WatchProgressRules {
    /**
     * Fortschritt der Uhr auf dem Handy übernehmen? Nie gegen eine laufende Wiedergabe und nie gegen
     * einen neueren Stand (anderes Gerät, Handy selbst).
     */
    fun accepts(report: WatchReport, knownUpdatedAt: Long?, isPlayingOnPhone: Boolean): Boolean =
        !isPlayingOnPhone && report.updatedAt > (knownUpdatedAt ?: 0L)

    /** Neueren Stand des Handys auf der Uhr übernehmen, solange dort nichts läuft und nichts offen ist. */
    fun adoptsPhonePosition(phoneUpdatedAt: Long, watchUpdatedAt: Long, isPlayingOnWatch: Boolean): Boolean =
        !isPlayingOnWatch && phoneUpdatedAt > watchUpdatedAt
}
