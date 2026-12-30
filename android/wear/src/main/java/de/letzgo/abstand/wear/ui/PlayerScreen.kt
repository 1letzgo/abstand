package de.letzgo.abstand.wear.ui

import android.media.AudioManager
import androidx.compose.foundation.Image
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.FastForward
import androidx.compose.material.icons.rounded.FastRewind
import androidx.compose.material.icons.rounded.Pause
import androidx.compose.material.icons.rounded.PlayArrow
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.rotary.onRotaryScrollEvent
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.wear.compose.material.Button
import androidx.wear.compose.material.ButtonDefaults
import androidx.wear.compose.material.CircularProgressIndicator
import androidx.wear.compose.material.CompactChip
import androidx.wear.compose.material.ChipDefaults
import androidx.wear.compose.material.Icon
import androidx.wear.compose.material.MaterialTheme
import androidx.wear.compose.material.Text
import de.letzgo.abstand.watchlink.WatchControl
import de.letzgo.abstand.watchlink.WatchTitle
import de.letzgo.abstand.wear.WearApplication
import de.letzgo.abstand.wear.tr
import kotlinx.coroutines.delay
import java.text.NumberFormat

/** Ein Player für beides: was auf der Uhr läuft, geht vor; sonst Fernbedienung fürs Handy. */
@Composable
fun PlayerScreen(app: WearApplication) {
    val phone by app.phone.phone.collectAsStateWithLifecycle()
    val isReachable by app.phone.isReachable.collectAsStateWithLifecycle()
    val local by app.player.playback.collectAsStateWithLifecycle()
    val remote = phone?.state?.nowPlaying?.takeIf { isReachable == true }
    val here = local?.takeIf { it.isPlaying || remote?.isPlaying != true }

    var now by remember { mutableLongStateOf(android.os.SystemClock.elapsedRealtime()) }
    LaunchedEffect(Unit) { while (true) { delay(1_000); now = android.os.SystemClock.elapsedRealtime() } }

    val back = phone?.state?.backSeconds ?: 15
    val forward = phone?.state?.forwardSeconds ?: 30
    when {
        here != null -> Player(
            app, here.title, here.chapter, here.title.position, here.isPlaying, here.rate, tr("Watch"), back, forward,
            onToggle = app.player::toggle, onBack = app.player::back, onForward = app.player::forward, onRate = app.player::nextRate,
            onVolume = { up -> app.getSystemService(AudioManager::class.java).adjustStreamVolume(AudioManager.STREAM_MUSIC, if (up) AudioManager.ADJUST_RAISE else AudioManager.ADJUST_LOWER, AudioManager.FLAG_SHOW_UI) },
        )
        remote != null -> Player(
            app, remote.title, remote.chapter, remote.positionAfter(now - (phone?.receivedAt ?: now)), remote.isPlaying, remote.rate, tr("Phone"), back, forward,
            onToggle = { app.phone.control(WatchControl.Toggle) }, onBack = { app.phone.control(WatchControl.Back) },
            onForward = { app.phone.control(WatchControl.Forward) }, onRate = { app.phone.control(WatchControl.NextRate) },
            onVolume = { up -> app.phone.control(if (up) WatchControl.VolumeUp else WatchControl.VolumeDown) },
        )
        else -> Box(Modifier.fillMaxSize(), Alignment.Center) {
            if (isReachable == false) Hint(tr("Phone not reachable")) else CircularProgressIndicator()
        }
    }
}

@Composable
private fun Player(
    app: WearApplication, title: WatchTitle, chapter: String, position: Double, isPlaying: Boolean, rate: Float, device: String, back: Int, forward: Int,
    onToggle: () -> Unit, onBack: () -> Unit, onForward: () -> Unit, onRate: () -> Unit, onVolume: (Boolean) -> Unit,
) {
    val focus = remember { FocusRequester() }
    var turned by remember { mutableFloatStateOf(0f) }
    LaunchedEffect(Unit) { focus.requestFocus() }
    Box(
        Modifier.fillMaxSize()
            // Krone/Lünette = Lautstärke, wie in anderen Playern auf der Uhr.
            .onRotaryScrollEvent { event ->
                turned += event.verticalScrollPixels
                if (kotlin.math.abs(turned) >= VOLUME_STEP) { onVolume(turned > 0); turned = 0f }
                true
            }.focusRequester(focus).focusable(),
        Alignment.Center,
    ) {
        rememberCover(app.phone, title.itemId)?.let { Image(it.asImageBitmap(), contentDescription = null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop, alpha = 0.25f) }
        CircularProgressIndicator(
            progress = if (title.duration > 0) (position / title.duration).toFloat().coerceIn(0f, 1f) else 0f,
            Modifier.fillMaxSize().padding(3.dp), strokeWidth = 4.dp,
        )
        Column(Modifier.fillMaxWidth().padding(horizontal = 22.dp), Arrangement.spacedBy(6.dp), Alignment.CenterHorizontally) {
            Text(device, style = MaterialTheme.typography.caption2, color = MaterialTheme.colors.primary)
            Text(title.title, style = MaterialTheme.typography.title3, maxLines = 1, overflow = TextOverflow.Ellipsis, textAlign = TextAlign.Center)
            Text(chapter.ifEmpty { title.author }, style = MaterialTheme.typography.caption1, color = MaterialTheme.colors.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                RoundButton(Icons.Rounded.FastRewind, tr("Back %1\$d seconds", back), isLarge = false, onBack)
                RoundButton(if (isPlaying) Icons.Rounded.Pause else Icons.Rounded.PlayArrow, if (isPlaying) tr("Pause") else tr("Play"), isLarge = true, onToggle)
                RoundButton(Icons.Rounded.FastForward, tr("Forward %1\$d seconds", forward), isLarge = false, onForward)
            }
            Text(timeLeft(position, title.duration), style = MaterialTheme.typography.caption2)
            val speed = tr("Speed")
            val factor = NumberFormat.getInstance().format(rate) + "×"
            CompactChip(onClick = onRate, label = { Text(factor) }, colors = ChipDefaults.secondaryChipColors(), modifier = Modifier.semantics { contentDescription = "$speed $factor" })
        }
    }
}

@Composable
private fun RoundButton(icon: ImageVector, label: String, isLarge: Boolean, onClick: () -> Unit) = Button(
    onClick, Modifier.size(if (isLarge) ButtonDefaults.LargeButtonSize else ButtonDefaults.DefaultButtonSize),
    colors = if (isLarge) ButtonDefaults.primaryButtonColors() else ButtonDefaults.secondaryButtonColors(),
) { Icon(icon, contentDescription = label, Modifier.size(if (isLarge) 32.dp else 24.dp)) }

private const val VOLUME_STEP = 48f
