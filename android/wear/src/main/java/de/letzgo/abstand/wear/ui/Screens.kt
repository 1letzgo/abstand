package de.letzgo.abstand.wear.ui

import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.Delete
import androidx.compose.material.icons.rounded.Download
import androidx.compose.material.icons.rounded.GraphicEq
import androidx.compose.material.icons.rounded.PhoneAndroid
import androidx.compose.material.icons.rounded.Watch
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.wear.compose.foundation.lazy.ScalingLazyListScope
import de.letzgo.abstand.watchlink.WatchTitle
import de.letzgo.abstand.wear.WatchDownload
import de.letzgo.abstand.wear.WearApplication
import de.letzgo.abstand.wear.tr

@Composable
fun HomeScreen(app: WearApplication, openTitle: (String) -> Unit, openPlayer: () -> Unit) {
    val phone by app.phone.phone.collectAsStateWithLifecycle()
    val isReachable by app.phone.isReachable.collectAsStateWithLifecycle()
    val stored by app.library.titles.collectAsStateWithLifecycle()
    val downloads by app.downloads.states.collectAsStateWithLifecycle()
    val local by app.player.playback.collectAsStateWithLifecycle()

    val state = phone?.state
    val remote = state?.nowPlaying?.takeIf { isReachable == true }
    // Titel eines anderen Kontos bleiben liegen, tauchen aber erst nach dem Zurückwechseln wieder auf.
    val here = stored.filter { state?.account == null || it.account == state.account }
    val hereKeys = here.mapTo(HashSet()) { it.key }
    val continued = state?.continueListening.orEmpty()
    val onPhone = state?.downloads.orEmpty().filter { title -> title.key !in hereKeys && continued.none { it.key == title.key } }

    // Ohne Handy lässt sich nur das Geladene abspielen, also steht es oben.
    val watchFirst = isReachable == false
    fun ScalingLazyListScope.onWatch() {
        if (here.isEmpty()) return
        item { SectionTitle(tr("On this watch")) }
        items(here.size) { index -> TitleRow(app, here[index].title, downloads[here[index].key], openTitle) }
    }

    ListPage {
        when {
            isReachable == false -> item { Hint(tr("Phone not reachable") + if (here.any { it.isComplete }) "\n" + tr("Titles on this watch still play.") else "") }
            isReachable == true && state != null && state.account == null -> item { Hint(tr("Open abstand on your phone and sign in.")) }
            state == null && here.isEmpty() -> item { Hint(tr("Connecting to your phone…")) }
            state != null && continued.isEmpty() && onPhone.isEmpty() && here.isEmpty() && remote == null -> item { Hint(tr("Nothing here yet. Start a title on your phone.")) }
        }
        val playing = local?.title ?: remote?.title
        if (playing != null) item {
            ActionChip(playing.title, Icons.Rounded.GraphicEq, isPrimary = true, detail = tr("Now playing"), onClick = openPlayer)
        }
        if (watchFirst) onWatch()
        if (continued.isNotEmpty()) {
            item { SectionTitle(tr("Continue listening")) }
            items(continued.size) { index -> continued[index].let { title -> TitleRow(app, here.firstOrNull { it.key == title.key }?.title ?: title, downloads[title.key], openTitle) } }
        }
        if (!watchFirst) onWatch()
        if (onPhone.isNotEmpty()) {
            item { SectionTitle(tr("Downloaded on your phone")) }
            items(onPhone.size) { index -> TitleRow(app, onPhone[index], downloads[onPhone[index].key], openTitle) }
        }
    }
}

@Composable
private fun TitleRow(app: WearApplication, title: WatchTitle, download: WatchDownload?, open: (String) -> Unit) =
    TitleChip(app.phone, title.itemId, title.title, download?.let(::label) ?: timeLeft(title.position, title.duration)) { open(title.key) }

private fun label(download: WatchDownload): String = when (download) {
    WatchDownload.Waiting -> tr("Waiting")
    WatchDownload.LoadingOnPhone -> tr("Loading on your phone first")
    is WatchDownload.Copying -> tr("Copying: %1\$d %%", download.percent)
    is WatchDownload.Failed -> download.message
}

@Composable
fun TitleScreen(app: WearApplication, key: String, openPlayer: () -> Unit) {
    val phone by app.phone.phone.collectAsStateWithLifecycle()
    val isReachable by app.phone.isReachable.collectAsStateWithLifecycle()
    val stored by app.library.titles.collectAsStateWithLifecycle()
    val downloads by app.downloads.states.collectAsStateWithLifecycle()
    var confirmsRemoval by remember { mutableStateOf(false) }

    val here = stored.firstOrNull { it.key == key }
    val state = phone?.state
    val known = here?.title ?: (state?.continueListening.orEmpty() + state?.downloads.orEmpty()).firstOrNull { it.key == key }
    // Verschwindet der Titel aus der Liste, während er offen ist, bleibt die Seite stehen.
    var last by remember { mutableStateOf(known) }
    if (known != null && known != last) last = known
    val title = last ?: return
    val download = downloads[key]
    val canUsePhone = isReachable == true && state?.account != null

    ListPage {
        item { SectionTitle(title.title) }
        item { Hint(listOf(title.author, timeLeft(title.position, title.duration)).filter { it.isNotEmpty() }.joinToString("\n")) }
        if (here?.isComplete == true) item {
            ActionChip(tr("Play on watch"), Icons.Rounded.Watch, isPrimary = true) { app.player.play(key); openPlayer() }
        }
        if (canUsePhone) item {
            ActionChip(tr("Play on phone"), Icons.Rounded.PhoneAndroid, isPrimary = here?.isComplete != true) { app.player.pause(); app.phone.play(title); openPlayer() }
        }
        when {
            download?.isActive == true -> item { ActionChip(tr("Cancel download"), Icons.Rounded.Close, detail = label(download)) { app.downloads.cancel(key) } }
            here?.isComplete == true -> item {
                ActionChip(if (confirmsRemoval) tr("Tap again to remove") else tr("Remove from watch"), Icons.Rounded.Delete) {
                    if (confirmsRemoval) { app.player.stop(key); app.downloads.remove(key) }
                    confirmsRemoval = !confirmsRemoval
                }
            }
            canUsePhone -> item { ActionChip(tr("Download to watch"), Icons.Rounded.Download, detail = download?.let(::label)) { app.downloads.start(title) } }
        }
        if (isReachable == false) item { Hint(tr("Phone not reachable")) }
    }
}
