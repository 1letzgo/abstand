package de.letzgo.abstand

import android.app.LocaleManager
import android.os.Build
import android.os.Bundle
import android.os.LocaleList
import androidx.activity.SystemBarStyle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.fragment.app.FragmentActivity
import de.letzgo.abstand.ui.AbstandTheme
import de.letzgo.abstand.ui.AppRoot
import de.letzgo.abstand.ui.reader.ReaderFragments
import java.util.Locale

/** `FragmentActivity` (statt `ComponentActivity`): der Readium-EPUB-Navigator ist ein Fragment. */
class MainActivity : FragmentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge(
            statusBarStyle = SystemBarStyle.auto(android.graphics.Color.TRANSPARENT, android.graphics.Color.TRANSPARENT),
            navigationBarStyle = SystemBarStyle.auto(android.graphics.Color.TRANSPARENT, android.graphics.Color.TRANSPARENT),
        )
        // Vor `super.onCreate`: wiederhergestellte Reader-Fragmente brauchen die Readium-Fabrik.
        supportFragmentManager.fragmentFactory = ReaderFragments.fragmentFactory
        super.onCreate(savedInstanceState)
        applyChosenLanguage()
        ReaderFragments.removeRestored(supportFragmentManager)
        setContent { AbstandTheme { AppRoot() } }
    }

    /**
     * Läuft der Prozess schon ohne Oberfläche (Widget, Wiedergabe), startet das System die Oberfläche nach
     * einem Sprachwechsel mitunter noch mit der alten Sprache; die Einstellung selbst ist dann schon aktuell.
     */
    private fun applyChosenLanguage() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        val manager = getSystemService(LocaleManager::class.java) ?: return
        val chosen = manager.applicationLocales
        if (chosen.isEmpty) {
            val system = manager.systemLocales
            if (LocaleList.getDefault() != system) LocaleList.setDefault(system)
        } else if (Locale.getDefault() != chosen[0]) {
            LocaleList.setDefault(chosen)
        }
    }
}
