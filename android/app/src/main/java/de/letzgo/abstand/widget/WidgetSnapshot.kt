package de.letzgo.abstand.widget

import de.letzgo.abstand.data.AbsJson
import de.letzgo.abstand.data.CoverImageTier
import de.letzgo.abstand.data.Keys
import de.letzgo.abstand.data.Prefs
import de.letzgo.abstand.model.AppModel
import de.letzgo.abstand.model.NowPlayingState
import de.letzgo.abstand.store.CoverImageCache
import de.letzgo.abstand.store.CoverRequest
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import java.io.File

/** Was das Widget zeigt: zuletzt gehörter Titel, gespeichert, damit es auch ohne laufende App stimmt. */
@Serializable
data class WidgetSnapshot(
    val key: String,
    val title: String,
    val author: String,
    val position: Double,
    val duration: Double,
    val isPlaying: Boolean,
) {
    val permille: Int get() = if (duration > 0) (position / duration * 1000).toInt().coerceIn(0, 1000) else 0
    val remaining: Double get() = maxOf(0.0, duration - position)

    /** Nur sichtbare Änderungen zeichnen: neuer Titel, Play/Pause, sonst höchstens jede Minute Hörzeit. */
    fun needsRedraw(shown: WidgetSnapshot?): Boolean = shown == null || shown.copy(position = position) != this ||
        kotlin.math.abs(shown.position - position) >= REDRAW_SECONDS

    companion object {
        const val REDRAW_SECONDS = 60.0
    }
}

/** Hält [WidgetSnapshot] und das verkleinerte Cover auf Stand und stößt das Zeichnen an. */
object WidgetFeed {
    private const val COVER_PIXELS = 320
    private const val DIR = "widget"

    fun snapshot(): WidgetSnapshot? = Prefs.string(Keys.widgetSnapshot)?.let { raw ->
        runCatching { AbsJson.decoder.decodeFromString(WidgetSnapshot.serializer(), raw) }.getOrNull()
    }

    fun coverFile(context: android.content.Context): File = File(File(context.filesDir, DIR), "cover.png")

    fun install(model: AppModel) {
        val player = model.player.player
        model.scope.launch {
            var shown = snapshot()
            // Nach einem Absturz oder Neustart läuft nichts mehr.
            if (shown?.isPlaying == true) { shown = shown.copy(isPlaying = false); save(model, shown) }
            combine(player.activeBook, player.activePlaybackEpisodeId, player.isPlaying, player.globalPosition, player.totalDuration) { book, episodeId, playing, position, duration ->
                book?.let {
                    val episode = episodeId?.let { model.player.podcastEpisodeForActivePlayback() }
                    WidgetSnapshot(
                        key = NowPlayingState.progressKeyOf(it.id, episodeId),
                        title = episode?.episodeTitle ?: it.displayTitle, author = episode?.showTitle ?: it.displayAuthors,
                        position = position, duration = duration, isPlaying = playing,
                    )
                }
            }.collect { next ->
                // Leer heißt nur „gerade nichts geladen"; geleert wird beim Abmelden ([clear]).
                if (next == null) {
                    shown?.takeIf { it.isPlaying }?.let { save(model, it.copy(isPlaying = false)); shown = it.copy(isPlaying = false) }
                } else if (next.duration > 0 && next.needsRedraw(shown)) {
                    shown = next
                    save(model, next)
                }
            }
        }
        model.scope.launch {
            player.activeBook.collectLatest { book -> if (book != null) updateCover(model, book.id) }
        }
    }

    /** Abgemeldet oder Konto gewechselt: fremde Titel nicht weiter zeigen. */
    fun clear(model: AppModel) {
        Prefs.remove(Keys.widgetSnapshot)
        coverFile(model.appContext).delete()
        ContinueListeningWidget.redraw(model.appContext)
    }

    private fun save(model: AppModel, snapshot: WidgetSnapshot) {
        Prefs.setString(Keys.widgetSnapshot, AbsJson.encoder.encodeToString(WidgetSnapshot.serializer(), snapshot))
        ContinueListeningWidget.redraw(model.appContext)
    }

    private suspend fun updateCover(model: AppModel, itemId: String) {
        val url = model.player.coverUrl(itemId) ?: return
        val request = CoverRequest(CoverImageCache.scopeId(itemId, CoverImageTier.thumbnail), url, model.session.cacheAccountDir())
        val bitmap = CoverImageCache.loadHeroImage(model.appContext, request)
        withContext(Dispatchers.IO) {
            val file = coverFile(model.appContext)
            if (bitmap == null) { file.delete(); return@withContext }
            val scale = minOf(1f, COVER_PIXELS.toFloat() / maxOf(bitmap.width, bitmap.height))
            val small = android.graphics.Bitmap.createScaledBitmap(bitmap, maxOf(1, (bitmap.width * scale).toInt()), maxOf(1, (bitmap.height * scale).toInt()), true)
            file.parentFile?.mkdirs()
            file.outputStream().use { small.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, it) }
        }
        ContinueListeningWidget.redraw(model.appContext)
    }
}
