package de.letzgo.abstand.ui.playlists

import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import de.letzgo.abstand.data.TitleListEditTarget
import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.logic.BooksEntityDetailNav
import de.letzgo.abstand.model.AppModel
import de.letzgo.abstand.ui.SF
import de.letzgo.abstand.ui.Theme
import de.letzgo.abstand.ui.components.AbstandConfirmDialog
import de.letzgo.abstand.ui.components.AbstandMenuButton
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

/** iOS: Menü einer Reihe — laden und einreihen. */
@Composable
internal fun SeriesMenu(listMenu: TitleListMenuState, model: AppModel = AppModel.shared) {
    if (listMenu.titles.isEmpty()) return
    AbstandMenuButton(SF.ellipsisCircle, tr("More actions"), tint = Theme.palette.textSecondary) { TitleListMenuItems(listMenu, model) }
    TitleListDialogs(listMenu, model)
}

/** iOS: `BooksEntityDetailView.collectionMenu` — laden, einreihen; Bearbeiten und Löschen je nach Serverrecht des Accounts. */
@Composable
internal fun CollectionMenu(
    nav: BooksEntityDetailNav,
    listMenu: TitleListMenuState,
    onRenamed: (String) -> Unit,
    onDeleted: () -> Unit,
    model: AppModel = AppModel.shared,
) {
    val session = model.session
    val canUpdate by session.canUpdateLibrary.collectAsState()
    val canDelete by session.canDeleteLibrary.collectAsState()
    val reachable by session.isNetworkReachable.collectAsState()
    if (!canUpdate && !canDelete && listMenu.titles.isEmpty()) return

    val scope = rememberCoroutineScope()
    var editTarget by remember { mutableStateOf<TitleListEditTarget?>(null) }
    var confirmDelete by remember { mutableStateOf(false) }
    var isBusy by remember { mutableStateOf(false) }
    var errorText by remember { mutableStateOf<String?>(null) }

    fun run(action: suspend () -> Unit) {
        isBusy = true
        scope.launch {
            try {
                action()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                errorText = e.message
            } finally {
                isBusy = false
            }
        }
    }

    AbstandMenuButton(SF.ellipsisCircle, tr("More actions"), enabled = !isBusy, tint = Theme.palette.textSecondary) {
        TitleListMenuItems(listMenu, model)
        if (listMenu.titles.isNotEmpty() && (canUpdate || canDelete)) divider()
        if (canUpdate) {
            item(tr("Edit"), {
                (nav.libraryId ?: session.booksCatalogLibrary?.id)?.let { libraryId ->
                    run { editTarget = model.playlists.collectionEditTarget(nav.entityId, libraryId) }
                }
            }, icon = SF.pencil, enabled = reachable)
        }
        if (canDelete) item(tr("Delete collection"), { confirmDelete = true }, icon = SF.trash, destructive = true, enabled = reachable)
    }
    TitleListDialogs(listMenu, model)
    editTarget?.let { TitleListEditSheet(it, onDismiss = { editTarget = null }, onSaved = onRenamed) }
    if (confirmDelete) {
        AbstandConfirmDialog(
            title = tr("Delete collection?"),
            confirmLabel = tr("Delete collection"),
            onConfirm = {
                run {
                    model.playlists.deleteCollection(nav.entityId)
                    onDeleted()
                }
            },
            onDismiss = { confirmDelete = false },
            message = tr("The collection is removed for everyone on this server. The books stay."),
        )
    }
    TitleListErrorAlert(errorText) { errorText = null }
}
