package de.letzgo.abstand.wear.ui

import android.graphics.Bitmap
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.wear.compose.foundation.lazy.ScalingLazyColumn
import androidx.wear.compose.foundation.lazy.ScalingLazyListScope
import androidx.wear.compose.foundation.lazy.rememberScalingLazyListState
import androidx.wear.compose.material.Chip
import androidx.wear.compose.material.ChipDefaults
import androidx.wear.compose.material.Colors
import androidx.wear.compose.material.Icon
import androidx.wear.compose.material.ListHeader
import androidx.wear.compose.material.MaterialTheme
import androidx.wear.compose.material.PositionIndicator
import androidx.wear.compose.material.Scaffold
import androidx.wear.compose.material.Text
import androidx.wear.compose.material.TimeText
import androidx.wear.compose.material.scrollAway
import de.letzgo.abstand.watchlink.PhoneUpdate
import de.letzgo.abstand.wear.PhoneLink
import de.letzgo.abstand.wear.tr
import kotlinx.coroutines.flow.first

/** Akzent wie in der Handy-App, auf Schwarz (spart Akku auf OLED). */
@Composable
fun WatchTheme(content: @Composable () -> Unit) = MaterialTheme(
    colors = Colors(primary = Color(224, 99, 79), primaryVariant = Color(170, 70, 55), onPrimary = Color.White, secondary = Color(224, 99, 79), onSecondary = Color.White),
    content = content,
)

/** Liste mit Uhrzeit und Bildlaufanzeige; Krone und Lünette blättern. */
@Composable
fun ListPage(content: ScalingLazyListScope.() -> Unit) {
    val list = rememberScalingLazyListState()
    Scaffold(timeText = { TimeText(Modifier.scrollAway(list)) }, positionIndicator = { PositionIndicator(list) }) {
        ScalingLazyColumn(
            Modifier.fillMaxWidth(), state = list, content = content,
            // Beginnt unter der Uhrzeit; mit automatischem Zentrieren läge der erste Eintrag auf kleinen Uhren darunter.
            autoCentering = null, contentPadding = PaddingValues(start = 12.dp, top = 36.dp, end = 12.dp, bottom = 60.dp),
        )
    }
}

@Composable
fun SectionTitle(text: String) = ListHeader { Text(text, textAlign = TextAlign.Center, maxLines = 2) }

@Composable
fun Hint(text: String) = Text(
    text, Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 6.dp),
    style = MaterialTheme.typography.body2, color = MaterialTheme.colors.onSurfaceVariant, textAlign = TextAlign.Center,
)

@Composable
fun Notice(text: String, modifier: Modifier = Modifier) = Text(
    text, modifier.clip(RoundedCornerShape(16.dp)).background(MaterialTheme.colors.surface).padding(horizontal = 14.dp, vertical = 8.dp),
    style = MaterialTheme.typography.caption1, textAlign = TextAlign.Center,
)

@Composable
fun ActionChip(text: String, icon: ImageVector, isPrimary: Boolean = false, detail: String? = null, onClick: () -> Unit) = Chip(
    onClick = onClick, modifier = Modifier.fillMaxWidth(),
    colors = if (isPrimary) ChipDefaults.primaryChipColors() else ChipDefaults.secondaryChipColors(),
    icon = { Icon(icon, contentDescription = null, Modifier.size(ChipDefaults.IconSize)) },
    label = { Text(text, maxLines = 2, overflow = TextOverflow.Ellipsis) },
    secondaryLabel = detail?.let { { Text(it, maxLines = 2, overflow = TextOverflow.Ellipsis) } },
)

@Composable
fun TitleChip(phone: PhoneLink, itemId: String, title: String, detail: String, onClick: () -> Unit) = Chip(
    onClick = onClick, modifier = Modifier.fillMaxWidth(), colors = ChipDefaults.secondaryChipColors(),
    icon = { Cover(phone, itemId, 32.dp) },
    label = { Text(title, maxLines = 2, overflow = TextOverflow.Ellipsis) },
    secondaryLabel = if (detail.isEmpty()) null else { { Text(detail, maxLines = 1, overflow = TextOverflow.Ellipsis) } },
)

/** Fragt das Handy erst, wenn das Cover wirklich zu sehen ist. */
@Composable
fun rememberCover(phone: PhoneLink, itemId: String): Bitmap? {
    var bitmap by remember(itemId) { mutableStateOf<Bitmap?>(null) }
    LaunchedEffect(itemId) {
        while (bitmap == null) {
            bitmap = phone.cover(itemId) ?: run {
                phone.updates.first { it is PhoneUpdate.State || (it is PhoneUpdate.Cover && it.itemId == itemId) }
                null
            }
        }
    }
    return bitmap
}

@Composable
fun Cover(phone: PhoneLink, itemId: String, size: Dp) {
    val shape = Modifier.size(size).clip(RoundedCornerShape(6.dp))
    val bitmap = rememberCover(phone, itemId)
    if (bitmap != null) Image(bitmap.asImageBitmap(), contentDescription = null, shape, Alignment.Center, ContentScale.Crop)
    else androidx.compose.foundation.layout.Box(shape.background(MaterialTheme.colors.onSurface.copy(alpha = 0.12f)))
}

fun timeLeft(position: Double, duration: Double): String {
    if (duration <= 0) return ""
    val minutes = (maxOf(0.0, duration - position) / 60).toInt()
    val time = if (minutes >= 60) tr("%1\$d h %2\$d min", minutes / 60, minutes % 60) else tr("%1\$d min", minutes)
    return if (position > 0) tr("%1\$s left", time) else time
}
