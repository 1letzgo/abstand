package de.letzgo.abstand

import android.content.Intent
import android.os.Bundle
import androidx.activity.SystemBarStyle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.fragment.app.FragmentActivity
import de.letzgo.abstand.data.OidcCallbackHub
import de.letzgo.abstand.ui.AbstandTheme
import de.letzgo.abstand.ui.AppRoot
import de.letzgo.abstand.ui.reader.ReaderFragments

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
        ReaderFragments.removeRestored(supportFragmentManager)
        // SSO-Callback bei Kaltstart aus dem Custom-Tabs-Intent (sonst No-Op ohne wartenden Login).
        OidcCallbackHub.deliver(intent?.data)
        setContent { AbstandTheme { AppRoot() } }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        // SSO-Callback: `abstand://oauth?code=…&state=…` aus Custom Tabs (launchMode singleTask).
        OidcCallbackHub.deliver(intent.data)
    }
}
