package de.letzgo.abstand.ui.player

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.ui.AppTheme
import de.letzgo.abstand.ui.TabDestination
import de.letzgo.abstand.ui.TabNavigator
import de.letzgo.abstand.ui.Theme
import de.letzgo.abstand.ui.components.DetailScaffold

/** Warteschlange als eigene Seite (Knopf auf der Startseite), auch ohne laufenden Titel. */
data object UpNextDestination : TabDestination {
    override val key: String get() = "up-next"

    @Composable
    override fun Content(navigator: TabNavigator) {
        DetailScaffold(onBack = { navigator.pop() }, coverTint = Theme.palette.background, title = tr("Up next")) { padding ->
            // Gleicher Rand wie die Karten der übrigen Seiten; die Zeilen bringen selbst `cardPadding` mit.
            Column(Modifier.fillMaxSize().padding(padding).padding(end = AppTheme.Layout.compactSpacing)) { UpNextList() }
        }
    }
}
