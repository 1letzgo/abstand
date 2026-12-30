package de.letzgo.abstand.ui.playlists

import android.widget.Toast
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import de.letzgo.abstand.data.AbsPlaylist
import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.l10n.trCount
import de.letzgo.abstand.model.AppModel
import de.letzgo.abstand.model.TitleListLogic
import de.letzgo.abstand.ui.SF
import de.letzgo.abstand.ui.components.AbstandConfirmDialog
import de.letzgo.abstand.ui.components.AbstandMenuScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

/** iOS: Menüeinträge für die ganze Playlist, Sammlung oder Reihe samt Rückfragen. */
@Stable
internal class TitleListMenuState(
    private val model: AppModel,
    private val scope: CoroutineScope,
    /** Gerade sichtbare Titel. */
    private val shown: () -> List<AbsPlaylist.Item>,
    /** Es gibt weitere Seiten, die [loadAll] erst holt. */
    val isPartial: () -> Boolean,
    private val loadAll: suspend () -> List<AbsPlaylist.Item>,
) {
    var confirmDownload by mutableStateOf<List<AbsPlaylist.Item>?>(null)
    var confirmRemove by mutableStateOf<List<AbsPlaylist.Item>?>(null)
    var isBusy by mutableStateOf(false)
        private set

    val titles: List<AbsPlaylist.Item> get() = shown()

    fun withAll(action: (List<AbsPlaylist.Item>) -> Unit) {
        if (isBusy) return
        isBusy = true
        scope.launch {
            try {
                action(loadAll())
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                model.session.publishErrorUnlessBenignCancellation(e)
            } finally {
                isBusy = false
            }
        }
    }

    fun askDownload(all: List<AbsPlaylist.Item>) {
        val open = model.titleLists.toDownload(all)
        if (open.isEmpty()) show(tr("Nothing left to download")) else confirmDownload = open
    }

    fun showQueued(count: Int) =
        show(if (count > 0) trCount(count, "%d title added to the queue", "%d titles added to the queue") else tr("Nothing to add to the queue"))

    private fun show(text: String) = Toast.makeText(model.appContext, text, Toast.LENGTH_SHORT).show()
}

/** [loadAll] nur, wenn die Seite noch nicht alle Titel zeigt (seitenweise geladene Reihe). */
@Composable
internal fun rememberTitleListMenuState(
    titles: List<AbsPlaylist.Item>,
    isPartial: Boolean = false,
    model: AppModel = AppModel.shared,
    loadAll: (suspend () -> List<AbsPlaylist.Item>)? = null,
): TitleListMenuState {
    val scope = rememberCoroutineScope()
    val current by rememberUpdatedState(titles)
    val partial by rememberUpdatedState(isPartial)
    val load by rememberUpdatedState(loadAll)
    return remember(model, scope) { TitleListMenuState(model, scope, { current }, { partial }, { load?.invoke() ?: current }) }
}

@Composable
internal fun AbstandMenuScope.TitleListMenuItems(state: TitleListMenuState, model: AppModel = AppModel.shared) {
    val offlineManual by model.session.offlineHomeMode.collectAsState()
    val offlineAuto by model.session.offlineHomeModeAuto.collectAsState()
    val reachable by model.session.isNetworkReachable.collectAsState()
    val badges by model.player.downloads.states.collectAsState()
    val queueable = TitleListLogic.audible(state.titles).isNotEmpty()
    // [badges] als Schlüssel: der Download-Stand ändert sich bei offenem Menü.
    val hasDownloadable = remember(badges, state.titles) { model.titleLists.toDownload(state.titles).isNotEmpty() }
    val hasDownloads = remember(badges, state.titles) { model.titleLists.downloaded(state.titles).isNotEmpty() }

    if (queueable) {
        item(tr("Play next"), { state.withAll { state.showQueued(model.titleLists.playNext(it)) } }, icon = SF.textInsert, enabled = !state.isBusy)
        item(tr("Add to queue"), { state.withAll { state.showQueued(model.titleLists.append(it)) } }, icon = SF.plus, enabled = !state.isBusy)
    }
    if (hasDownloadable || state.isPartial()) {
        item(
            tr("Download all"),
            { state.withAll(state::askDownload) },
            icon = SF.arrowDownCircle, enabled = reachable && !offlineManual && !offlineAuto && !state.isBusy,
        )
    }
    if (hasDownloads) {
        item(
            tr("Remove downloads"),
            { state.withAll { all -> state.confirmRemove = model.titleLists.downloaded(all).ifEmpty { null } } },
            icon = SF.trash, destructive = true, enabled = !state.isBusy,
        )
    }
}

/** Rückfragen zu [TitleListMenuItems]; neben dem Menü ablegen, nicht darin (es schließt sich vorher). */
@Composable
internal fun TitleListDialogs(state: TitleListMenuState, model: AppModel = AppModel.shared) {
    state.confirmDownload?.let { titles ->
        AbstandConfirmDialog(
            title = trCount(titles.size, "Download %d title?", "Download %d titles?"),
            confirmLabel = tr("Download"),
            onConfirm = { model.titleLists.download(titles) },
            onDismiss = { state.confirmDownload = null },
            message = tr("They load one after the other."),
            destructive = false,
        )
    }
    state.confirmRemove?.let { titles ->
        AbstandConfirmDialog(
            title = trCount(titles.size, "Remove %d download?", "Remove %d downloads?"),
            confirmLabel = tr("Remove"),
            onConfirm = { model.titleLists.removeDownloads(titles) },
            onDismiss = { state.confirmRemove = null },
            message = tr("The files are removed from this device. They stay on your server."),
        )
    }
}
