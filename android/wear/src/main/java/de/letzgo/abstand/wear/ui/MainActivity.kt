package de.letzgo.abstand.wear.ui

import android.media.AudioManager
import android.net.Uri
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import androidx.wear.compose.navigation.SwipeDismissableNavHost
import androidx.wear.compose.navigation.composable
import androidx.wear.compose.navigation.rememberSwipeDismissableNavController
import de.letzgo.abstand.watchlink.PhoneUpdate
import de.letzgo.abstand.wear.WearApplication
import de.letzgo.abstand.wear.tr
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val app = WearApplication.instance
        volumeControlStream = AudioManager.STREAM_MUSIC
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                app.downloads.resume()
                launch { app.phone.stayInTouch() }
                try { app.player.follow() } finally { app.player.release() }
            }
        }
        setContent { WatchTheme { WatchApp(app) } }
    }
}

@Composable
private fun WatchApp(app: WearApplication) {
    val navigation = rememberSwipeDismissableNavController()
    var notice by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(Unit) { app.phone.updates.collect { if (it is PhoneUpdate.PlayFailed) notice = tr("Your phone couldn’t start this title") } }
    LaunchedEffect(notice) { if (notice != null) { delay(4_000); notice = null } }

    Box(Modifier.fillMaxSize()) {
        SwipeDismissableNavHost(navigation, startDestination = "home") {
            composable("home") {
                HomeScreen(app, openTitle = { navigation.navigate("title/${Uri.encode(it)}") }, openPlayer = { navigation.navigate("player") })
            }
            composable("title/{key}") { entry ->
                TitleScreen(app, entry.arguments?.getString("key").orEmpty(), openPlayer = { navigation.navigate("player") { popUpTo("home") } })
            }
            composable("player") { PlayerScreen(app) }
        }
        notice?.let { Notice(it, Modifier.align(Alignment.BottomCenter).padding(horizontal = 24.dp, vertical = 20.dp)) }
    }
}
