package de.letzgo.abstand.ui.playlists

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import de.letzgo.abstand.data.AbsLibraryCollectionListItem
import de.letzgo.abstand.data.TitleListEditTarget
import de.letzgo.abstand.data.TitleListTarget
import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.model.AppModel
import de.letzgo.abstand.ui.AppTheme
import de.letzgo.abstand.ui.AppType
import de.letzgo.abstand.ui.SF
import de.letzgo.abstand.ui.Theme
import de.letzgo.abstand.ui.components.AbstandDialog
import de.letzgo.abstand.ui.components.AbstandIconButton
import de.letzgo.abstand.ui.components.AbstandInlineSpinner
import de.letzgo.abstand.ui.components.AbstandListRow
import de.letzgo.abstand.ui.components.AbstandLoadingSpinner
import de.letzgo.abstand.ui.components.MetadataSheetCard
import de.letzgo.abstand.ui.components.MetadataSheetCardDivider
import de.letzgo.abstand.ui.components.MetadataSheetScaffold
import de.letzgo.abstand.ui.components.MetadataSheetSection
import de.letzgo.abstand.ui.components.MetadataSheetTextField
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

/**
 * iOS: `TitleListEditSheet` — Name, Reihenfolge und Entfernen für Playlists und Sammlungen.
 * Android: Pfeile statt Ziehgriff (auch mit TalkBack bedienbar).
 */
@Composable
internal fun TitleListEditSheet(
    target: TitleListEditTarget,
    onDismiss: () -> Unit,
    onSaved: (String) -> Unit = {},
    model: AppModel = AppModel.shared,
) {
    val scope = rememberCoroutineScope()
    var name by remember { mutableStateOf(target.name) }
    var rows by remember { mutableStateOf(target.rows) }
    var isSaving by remember { mutableStateOf(false) }
    var errorText by remember { mutableStateOf<String?>(null) }
    val trimmedName = name.trim()
    val hasChanges = trimmedName != target.name || rows != target.rows
    val isPlaylist = target.kind == TitleListEditTarget.Kind.playlist

    fun move(index: Int, by: Int) {
        rows = rows.toMutableList().apply { add(index + by, removeAt(index)) }
    }

    MetadataSheetScaffold(
        title = if (isPlaylist) tr("Edit playlist") else tr("Edit collection"),
        onCancel = { if (!isSaving) onDismiss() },
        onConfirm = {
            isSaving = true
            scope.launch {
                try {
                    model.playlists.applyEdit(target, trimmedName, rows)
                    onSaved(trimmedName)
                    onDismiss()
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    errorText = e.message
                    isSaving = false
                }
            }
        },
        confirmEnabled = !isSaving && trimmedName.isNotEmpty() && hasChanges,
        isBusy = isSaving,
    ) {
        MetadataSheetTextField(tr("Name"), name, { name = it })
        MetadataSheetSection(tr("Titles")) {
            if (rows.isNotEmpty()) {
                MetadataSheetCard {
                    rows.forEachIndexed { index, row ->
                        key(row.id) {
                            AbstandListRow(row.title, subtitle = row.subtitle, titleMaxLines = 2) {
                                AbstandIconButton(SF.chevronUp, tr("Move %1\$s up", row.title), { move(index, -1) }, enabled = !isSaving && index > 0)
                                AbstandIconButton(SF.chevronDown, tr("Move %1\$s down", row.title), { move(index, 1) }, enabled = !isSaving && index < rows.lastIndex)
                                AbstandIconButton(
                                    SF.minusCircle, tr("Remove %1\$s", row.title), { rows = rows.filter { it.id != row.id } },
                                    enabled = !isSaving, tint = AppTheme.danger,
                                )
                            }
                            if (index < rows.lastIndex) MetadataSheetCardDivider()
                        }
                    }
                }
            } else if (isPlaylist) {
                Text(tr("A playlist without titles is deleted."), style = AppType.bodyMedium, color = Theme.palette.textSecondary)
            }
        }
        TitleListErrorAlert(errorText) { errorText = null }
    }
}

/** iOS: `AddToListSheet` — Buch oder Folge in Playlists und (mit Schreibrecht) in Sammlungen legen. */
@Composable
internal fun AddToListSheet(target: TitleListTarget, onDismiss: () -> Unit, model: AppModel = AppModel.shared) {
    val store = model.playlists
    val session = model.session
    val byLibrary by store.playlistsByLibraryId.collectAsState()
    val loading by store.loadingLibraryIds.collectAsState()
    val canUpdate by session.canUpdateLibrary.collectAsState()
    val showsCollections = target.episodeId == null && canUpdate
    val playlists = byLibrary[target.libraryId].orEmpty()

    var collections by remember { mutableStateOf<List<AbsLibraryCollectionListItem>>(emptyList()) }
    var isLoadingCollections by remember { mutableStateOf(false) }
    var busyId by remember { mutableStateOf<String?>(null) }
    var newList by remember { mutableStateOf<TitleListEditTarget.Kind?>(null) }
    var newName by remember { mutableStateOf("") }
    var errorText by remember { mutableStateOf<String?>(null) }

    suspend fun loadCollections() {
        val client = session.client ?: return
        if (!session.isNetworkReachable.value) return
        isLoadingCollections = true
        try {
            collections = client.libraryCollectionsAll(target.libraryId).first.sortedWith(compareBy(String.CASE_INSENSITIVE_ORDER) { it.name })
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            errorText = e.message
        } finally {
            isLoadingCollections = false
        }
    }

    // App-Scope: Eine begonnene Änderung läuft zu Ende, auch wenn das Sheet geschlossen wird.
    fun run(id: String, action: suspend () -> Unit) {
        if (busyId != null) return
        busyId = id
        model.scope.launch {
            try {
                action()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                errorText = e.message
            } finally {
                busyId = null
            }
        }
    }

    LaunchedEffect(target.id) { store.load(target.libraryId, force = true) }
    LaunchedEffect(target.id, showsCollections) { if (showsCollections) loadCollections() }

    MetadataSheetScaffold(title = tr("Add to…"), onCancel = onDismiss, onConfirm = onDismiss, confirmLabel = tr("Done")) {
        Text(target.title, style = AppType.titleMedium, color = Theme.palette.textPrimary, maxLines = 2, overflow = TextOverflow.Ellipsis)
        MetadataSheetSection(tr("Playlists")) {
            MetadataSheetCard {
                if (playlists.isEmpty() && target.libraryId in loading) AbstandLoadingSpinner(verticalPadding = AppTheme.Layout.tightSpacing)
                playlists.forEach { playlist ->
                    key(playlist.id) {
                        val isMember = playlist.items.any { it.id == target.id }
                        ListMembershipRow(playlist.name, isMember, isBusy = busyId == playlist.id, enabled = busyId == null) {
                            run(playlist.id) { store.setMembership(target, playlist, !isMember) }
                        }
                        MetadataSheetCardDivider()
                    }
                }
                NewListRow(tr("New playlist"), enabled = busyId == null) {
                    newName = ""
                    newList = TitleListEditTarget.Kind.playlist
                }
            }
        }
        if (showsCollections) {
            MetadataSheetSection(tr("Collections")) {
                MetadataSheetCard {
                    if (collections.isEmpty() && isLoadingCollections) AbstandLoadingSpinner(verticalPadding = AppTheme.Layout.tightSpacing)
                    collections.forEach { collection ->
                        key(collection.id) {
                            val isMember = collection.books?.any { it.id == target.libraryItemId } == true
                            ListMembershipRow(collection.name, isMember, isBusy = busyId == collection.id, enabled = busyId == null) {
                                run(collection.id) {
                                    store.setCollectionMembership(target, collection.id, !isMember)
                                    loadCollections()
                                }
                            }
                            MetadataSheetCardDivider()
                        }
                    }
                    NewListRow(tr("New collection"), enabled = busyId == null) {
                        newName = ""
                        newList = TitleListEditTarget.Kind.collection
                    }
                }
            }
        }

        newList?.let { kind ->
            AbstandDialog(
                title = if (kind == TitleListEditTarget.Kind.collection) tr("New collection") else tr("New playlist"),
                onDismiss = { newList = null },
                confirmLabel = tr("Create"),
                onConfirm = {
                    val name = newName.trim()
                    run(kind.name) {
                        if (kind == TitleListEditTarget.Kind.playlist) {
                            store.createPlaylist(name, target)
                        } else {
                            store.createCollection(name, target)
                            loadCollections()
                        }
                    }
                },
                confirmEnabled = newName.isNotBlank(),
            ) {
                MetadataSheetTextField(tr("Name"), newName, { newName = it })
            }
        }
        TitleListErrorAlert(errorText) { errorText = null }
    }
}

@Composable
private fun ListMembershipRow(title: String, isMember: Boolean, isBusy: Boolean, enabled: Boolean, onToggle: () -> Unit) {
    val palette = Theme.palette
    Row(
        Modifier.fillMaxWidth().heightIn(min = AppTheme.Layout.iconButtonSize)
            .toggleable(value = isMember, enabled = enabled, role = Role.Checkbox) { onToggle() },
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(AppTheme.Layout.withinSectionSpacing),
    ) {
        Text(title, style = AppType.bodyLarge, color = palette.textPrimary, maxLines = 2, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
        if (isBusy) {
            AbstandInlineSpinner()
        } else {
            Icon(if (isMember) SF.checkmarkCircleFill else SF.circle, null, tint = if (isMember) Theme.accent else palette.textSecondary)
        }
    }
}

@Composable
private fun NewListRow(title: String, enabled: Boolean, onClick: () -> Unit) {
    Row(
        Modifier.fillMaxWidth().heightIn(min = AppTheme.Layout.iconButtonSize).clickable(enabled = enabled, role = Role.Button, onClick = onClick),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(AppTheme.Layout.withinSectionSpacing),
    ) {
        Icon(SF.plus, null, tint = Theme.accent)
        Text(title, style = AppType.bodyLarge, color = Theme.accent)
    }
}
