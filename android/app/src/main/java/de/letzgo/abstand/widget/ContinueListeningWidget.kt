package de.letzgo.abstand.widget

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
import android.os.Build
import android.os.Bundle
import android.util.SizeF
import android.view.View
import android.widget.RemoteViews
import de.letzgo.abstand.MainActivity
import de.letzgo.abstand.R
import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.model.AppModel
import de.letzgo.abstand.ui.formatPlaybackDurationShortHuman
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/**
 * iOS: Widget „Continue listening“ (klein/mittel, Sperrbildschirm). Ein Widget, das sich nach seiner
 * Größe richtet; Inhalt aus [WidgetFeed]. Der Knopf spielt weiter, auch wenn die App beendet ist.
 */
class ContinueListeningWidget : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) = draw(context, manager, ids)

    override fun onAppWidgetOptionsChanged(context: Context, manager: AppWidgetManager, id: Int, options: Bundle) =
        draw(context, manager, intArrayOf(id))

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != ACTION_TOGGLE) return super.onReceive(context, intent)
        val wiring = AppModel.shared.player
        val player = wiring.player
        if (player.isPlaying.value) return player.pause()
        val result = goAsync()
        AppModel.shared.scope.launch {
            try {
                // Frisch gestartete App: erst den letzten Titel laden (nach 10 s samt App-Start meldet Android sonst „reagiert nicht“).
                val ready = player.activeBook.value != null || withTimeoutOrNull(RESTORE_TIMEOUT_MS) { loadLastTitle() } == true
                if (ready) player.play() else openApp(context)
            } finally {
                result.finish()
            }
        }
    }

    /** Der Start der App lädt den letzten Titel selbst; sonst nachhelfen, sobald die Anmeldung steht. */
    private suspend fun loadLastTitle(): Boolean {
        val model = AppModel.shared
        while (model.player.player.activeBook.value == null) {
            delay(RESTORE_POLL_MS)
            val ready = model.session.client != null || model.session.offlineHomeUIActive
            if (ready && !model.player.isRestoringLaunchPlayback.value) return model.player.restoreLastPlayback()
        }
        return true
    }

    /** Nichts zum Fortsetzen da (abgemeldet, Server weg): die App erklärt das besser als ein stummer Knopf. */
    private fun openApp(context: Context) {
        runCatching { context.startActivity(launchIntent(context).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
    }

    companion object {
        private const val ACTION_TOGGLE = "de.letzgo.abstand.widget.TOGGLE"
        private const val RESTORE_TIMEOUT_MS = 5_000L
        private const val RESTORE_POLL_MS = 100L
        private val SMALL = SizeF(110f, 64f)
        private val MEDIUM = SizeF(220f, 64f)

        fun redraw(context: Context) {
            val manager = AppWidgetManager.getInstance(context) ?: return
            val ids = manager.getAppWidgetIds(ComponentName(context, ContinueListeningWidget::class.java))
            if (ids.isNotEmpty()) draw(context, manager, ids)
        }

        private fun launchIntent(context: Context) = Intent(context, MainActivity::class.java)
            .setAction(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)

        private fun draw(context: Context, manager: AppWidgetManager, ids: IntArray) {
            val snapshot = WidgetFeed.snapshot()
            val cover = if (snapshot == null) null else runCatching { BitmapFactory.decodeFile(WidgetFeed.coverFile(context).path) }.getOrNull()
            fun views(layout: Int) = views(context, layout, snapshot, cover)
            for (id in ids) {
                val content = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    RemoteViews(mapOf(SMALL to views(R.layout.widget_continue_small), MEDIUM to views(R.layout.widget_continue_medium)))
                } else {
                    val width = manager.getAppWidgetOptions(id).getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH, MEDIUM.width.toInt())
                    views(if (width < MEDIUM.width) R.layout.widget_continue_small else R.layout.widget_continue_medium)
                }
                manager.updateAppWidget(id, content)
            }
        }

        private fun views(context: Context, layout: Int, snapshot: WidgetSnapshot?, cover: android.graphics.Bitmap?): RemoteViews {
            val views = RemoteViews(context.packageName, layout)
            views.setTextViewText(R.id.widget_title, snapshot?.title ?: tr("Nothing playing yet"))
            views.setImageViewBitmap(R.id.widget_cover, cover)
            views.setViewVisibility(R.id.widget_progress, if (snapshot == null) View.GONE else View.VISIBLE)
            views.setViewVisibility(R.id.widget_toggle, if (snapshot == null) View.GONE else View.VISIBLE)
            views.setProgressBar(R.id.widget_progress, 1000, snapshot?.permille ?: 0, false)
            if (layout == R.layout.widget_continue_medium) {
                val left = snapshot?.let { tr("%1\$s left", formatPlaybackDurationShortHuman(it.remaining)) }
                views.setTextViewText(R.id.widget_detail, listOfNotNull(snapshot?.author?.takeIf { it.isNotBlank() }, left).joinToString(" · ").ifEmpty { "abstand" })
                views.setViewVisibility(R.id.widget_cover, if (cover == null) View.GONE else View.VISIBLE)
            }
            val playing = snapshot?.isPlaying == true
            views.setImageViewResource(R.id.widget_toggle, if (playing) R.drawable.widget_pause else R.drawable.widget_play)
            views.setContentDescription(R.id.widget_toggle, tr(if (playing) tr("Pause") else tr("Play")))
            val flags = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            views.setOnClickPendingIntent(android.R.id.background, PendingIntent.getActivity(context, 1, launchIntent(context), flags))
            views.setOnClickPendingIntent(
                R.id.widget_toggle,
                PendingIntent.getBroadcast(context, 2, Intent(context, ContinueListeningWidget::class.java).setAction(ACTION_TOGGLE), flags),
            )
            return views
        }
    }
}
