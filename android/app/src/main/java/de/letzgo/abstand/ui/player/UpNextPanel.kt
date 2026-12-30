package de.letzgo.abstand.ui.player

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.model.AppModel
import de.letzgo.abstand.model.UpNextItem
import de.letzgo.abstand.ui.AppTheme
import de.letzgo.abstand.ui.AppType
import de.letzgo.abstand.ui.SF
import de.letzgo.abstand.ui.Theme
import de.letzgo.abstand.ui.components.AbstandCardEmptyState
import de.letzgo.abstand.ui.components.AbstandIconButton
import de.letzgo.abstand.ui.components.AbstandListRow
import de.letzgo.abstand.ui.components.AbstandMenu
import de.letzgo.abstand.ui.components.AbstandMenuScope
import de.letzgo.abstand.ui.components.AbstandTextButton
import de.letzgo.abstand.ui.components.LocalCardLongClick
import kotlinx.coroutines.launch

/**
 * iOS: `UpNextPanel` — Warteschlange im Cover-Kasten, darunter, was ohne sie als Nächstes käme.
 * Android: Pfeile statt Ziehgriff (wie beim Bearbeiten einer Playlist).
 */
@Composable
fun UpNextPanel(model: AppModel = AppModel.shared) = PlayerPanelScaffold(tr("Up next")) { UpNextList(model) }

/** Inhalt von Panel und eigener Seite ([UpNextDestination]). */
@Composable
internal fun ColumnScope.UpNextList(model: AppModel = AppModel.shared) {
    val store = model.upNext
    val scope = rememberCoroutineScope()
    val queue by store.queue.collectAsState()
    val automatic by store.automatic.collectAsState()
    val following = automatic.firstOrNull { row -> queue.none { it.key == row.key } }
    val inset = Modifier.padding(start = AppTheme.Layout.cardPadding)

    if (queue.isEmpty() && following == null) {
        Box(Modifier.weight(1f).fillMaxWidth()) {
            AbstandCardEmptyState(
                tr("Nothing up next"), Modifier.padding(AppTheme.Layout.cardPadding),
                message = tr("Add titles with “Play next” or “Add to queue” in their menu."),
            )
        }
        return
    }
    LazyColumn(Modifier.weight(1f).fillMaxWidth()) {
        itemsIndexed(queue, key = { _, row -> row.key }) { index, row ->
            AbstandListRow(
                title = row.title,
                subtitle = row.author.ifBlank { null },
                onClick = { scope.launch { store.playNow(row) } },
                titleMaxLines = 2,
                modifier = inset,
            ) {
                AbstandIconButton(SF.chevronUp, tr("Move %1\$s up", row.title), { store.move(row.key, -1) }, enabled = index > 0)
                AbstandIconButton(SF.chevronDown, tr("Move %1\$s down", row.title), { store.move(row.key, 1) }, enabled = index < queue.lastIndex)
                AbstandIconButton(SF.minusCircle, tr("Remove %1\$s", row.title), { store.remove(row.key) }, tint = AppTheme.danger)
            }
        }
        if (following != null) {
            item(key = "automatic-label") {
                Text(
                    if (queue.isEmpty()) tr("Plays automatically") else tr("After that"),
                    style = AppType.labelLarge,
                    color = Theme.palette.textSecondary,
                    modifier = inset.padding(top = AppTheme.Layout.withinSectionSpacing),
                )
            }
            item(key = "automatic-${following.key}") {
                AbstandListRow(
                    title = following.title,
                    subtitle = following.author.ifBlank { null },
                    onClick = { scope.launch { store.playNow(following) } },
                    titleMaxLines = 2,
                    modifier = inset,
                )
            }
        }
    }
    if (queue.isNotEmpty()) {
        Row(Modifier.fillMaxWidth().padding(horizontal = AppTheme.Layout.cardPadding), horizontalArrangement = Arrangement.End) {
            AbstandTextButton(tr("Clear"), onClick = { store.clear() })
        }
    }
}

/**
 * iOS: `upNextContextMenu` — langes Drücken auf die Karte [card] öffnet die Warteschlangen-Einträge.
 * [entry] `null` (reines eBook) und der laufende Titel haben kein Menü.
 */
@Composable
fun UpNextLongPress(entry: UpNextItem?, modifier: Modifier = Modifier, model: AppModel = AppModel.shared, card: @Composable () -> Unit) {
    val playing by model.player.nowPlaying.collectAsState()
    var open by remember { mutableStateOf(false) }
    val onLongClick: (() -> Unit)? = if (entry == null || playing.progressKey == entry.key) null else ({ open = true })
    Box(modifier, propagateMinConstraints = true) {
        CompositionLocalProvider(LocalCardLongClick provides onLongClick, content = card)
        if (entry != null) AbstandMenu(open, { open = false }) { UpNextMenuItems(entry, model) }
    }
}

/** iOS: `UpNextMenuItems` — „Play next“ und „Add to queue“ im Menü von Büchern und Folgen. */
@Composable
fun AbstandMenuScope.UpNextMenuItems(entry: UpNextItem, model: AppModel = AppModel.shared) {
    val store = model.upNext
    val queue by store.queue.collectAsState()
    val playing by model.player.nowPlaying.collectAsState()
    if (playing.progressKey == entry.key) return
    if (queue.firstOrNull()?.key != entry.key) item(tr("Play next"), { store.playNext(entry) }, icon = SF.textInsert)
    if (queue.any { it.key == entry.key }) {
        item(tr("Remove from queue"), { store.remove(entry.key) }, icon = SF.minusCircle)
    } else {
        item(tr("Add to queue"), { store.append(entry) }, icon = SF.plus)
    }
}
