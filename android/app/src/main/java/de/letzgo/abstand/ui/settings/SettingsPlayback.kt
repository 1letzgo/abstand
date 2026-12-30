package de.letzgo.abstand.ui.settings

import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalContext
import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.model.AppSettings
import de.letzgo.abstand.model.TranslationTargetLanguage
import de.letzgo.abstand.player.PlaybackController
import de.letzgo.abstand.player.SleepNightWindow
import de.letzgo.abstand.player.SleepTimerMetrics
import de.letzgo.abstand.ui.SF
import de.letzgo.abstand.ui.components.AbstandGroupedCard
import de.letzgo.abstand.ui.components.ServerAdminSection
import de.letzgo.abstand.ui.components.SettingsCardDivider
import de.letzgo.abstand.ui.components.SettingsCardPickerRow
import de.letzgo.abstand.ui.components.SettingsCardToggleRow
import kotlinx.coroutines.flow.MutableStateFlow

/** iOS: `SettingsPlaybackView` — Sektionen „Playback“ und „Teleprompter“. */
fun LazyListScope.settingsPlaybackSections() {
    item(key = "playback") { SettingsPlaybackSection() }
    item(key = "sleepTimer") { SettingsSleepTimerSection() }
    item(key = "teleprompter") { SettingsTeleprompterSection() }
}

@Composable
private fun SettingsPlaybackSection() {
    val context = LocalContext.current
    val player = remember { PlaybackController.shared(context) }
    val back by player.skipBackwardSeconds.collectAsState()
    val forward by player.skipForwardSeconds.collectAsState()
    val openPlayer by AppSettings.openPlayerWhenStartPlaying.collectAsState()
    val rewind by AppSettings.rewindAfterPause.collectAsState()
    val nextInSeries by AppSettings.continueNextInSeries.flow.collectAsState()
    val nextEpisode by AppSettings.continueNextEpisode.flow.collectAsState()
    val evenOut by AppSettings.evenOutVolume.flow.collectAsState()
    ServerAdminSection(tr("Playback")) {
        AbstandGroupedCard {
            SettingsCardPickerRow(
                icon = SF.gobackward(back),
                title = tr("Skip back"),
                selection = back,
                options = PlaybackController.skipIntervalOptions,
                label = { "$it s" },
                onSelect = { player.setSkipBackwardSeconds(it) },
            )
        }
        AbstandGroupedCard {
            SettingsCardPickerRow(
                icon = SF.goforward(forward),
                title = tr("Skip forward"),
                selection = forward,
                options = PlaybackController.skipIntervalOptions,
                label = { "$it s" },
                onSelect = { player.setSkipForwardSeconds(it) },
            )
        }
        AbstandGroupedCard {
            SettingsCardToggleRow(
                icon = SF.playCircle,
                title = tr("Open player when start playing"),
                checked = openPlayer,
                onCheckedChange = { AppSettings.setOpenPlayerWhenStartPlaying(it) },
            )
        }
        AbstandGroupedCard {
            SettingsCardToggleRow(
                icon = SF.arrowCounterclockwise,
                title = tr("Rewind after pause"),
                subtitle = tr("Goes back 3 to 30 seconds, depending on how long you paused."),
                checked = rewind,
                onCheckedChange = { AppSettings.setRewindAfterPause(it) },
            )
        }
        AbstandGroupedCard {
            SettingsCardToggleRow(
                icon = SF.booksVertical,
                title = tr("Continue with next in series"),
                checked = nextInSeries,
                onCheckedChange = { AppSettings.continueNextInSeries.set(it) },
            )
        }
        AbstandGroupedCard {
            SettingsCardToggleRow(
                icon = SF.textInsert,
                title = tr("Continue with next episode"),
                checked = nextEpisode,
                onCheckedChange = { AppSettings.continueNextEpisode.set(it) },
            )
        }
        AbstandGroupedCard {
            SettingsCardToggleRow(
                icon = SF.waveform,
                title = tr("Even out volume"),
                subtitle = tr("Raises quiet passages and tames loud ones."),
                checked = evenOut,
                onCheckedChange = { AppSettings.evenOutVolume.set(it) },
            )
        }
    }
}

/** iOS: Sektion „Sleep timer“ — Nachtautomatik und Schütteln. */
@Composable
private fun SettingsSleepTimerSection() {
    val auto by AppSettings.sleepNightAuto.flow.collectAsState()
    val from by AppSettings.sleepNightFrom.flow.collectAsState()
    val until by AppSettings.sleepNightUntil.flow.collectAsState()
    val duration by AppSettings.sleepNightDuration.flow.collectAsState()
    val shake by AppSettings.sleepShakeExtend.flow.collectAsState()
    val hours = remember { (0 until 24).map { it * 60 } }
    ServerAdminSection(tr("Sleep timer")) {
        AbstandGroupedCard {
            SettingsCardToggleRow(
                icon = SF.moon,
                title = tr("Start automatically at night"),
                subtitle = if (auto) {
                    tr("Starts with playback between %1\$s and %2\$s.", SleepNightWindow.clockLabel(from), SleepNightWindow.clockLabel(until))
                } else {
                    null
                },
                checked = auto,
                onCheckedChange = { AppSettings.sleepNightAuto.set(it) },
            )
        }
        if (auto) {
            AbstandGroupedCard {
                SettingsCardPickerRow(
                    icon = SF.clock,
                    title = tr("From"),
                    selection = from,
                    options = (hours + from).distinct().sorted(),
                    label = { SleepNightWindow.clockLabel(it) },
                    onSelect = { AppSettings.sleepNightFrom.set(it) },
                )
                SettingsCardDivider()
                SettingsCardPickerRow(
                    icon = SF.clock,
                    title = tr("Until"),
                    selection = until,
                    options = (hours + until).distinct().sorted(),
                    label = { SleepNightWindow.clockLabel(it) },
                    onSelect = { AppSettings.sleepNightUntil.set(it) },
                )
                SettingsCardDivider()
                SettingsCardPickerRow(
                    icon = SF.hourglass,
                    title = tr("Duration"),
                    selection = duration,
                    options = (NIGHT_DURATIONS + duration).distinct().sorted(),
                    label = { SleepTimerMetrics.minutesLabel(it) },
                    onSelect = { AppSettings.sleepNightDuration.set(it) },
                )
            }
        }
        AbstandGroupedCard {
            SettingsCardToggleRow(
                icon = SF.iphoneRadiowavesLeftAndRight,
                title = tr("Shake to extend"),
                subtitle = tr("In the last minute and up to one minute after the timer ended."),
                checked = shake,
                onCheckedChange = { AppSettings.sleepShakeExtend.set(it) },
            )
        }
    }
}

private val NIGHT_DURATIONS = listOf(10, 15, 20, 30, 45, 60, 90)

@Composable
private fun SettingsTeleprompterSection() {
    val language by AppSettings.translationTargetLanguageCode.collectAsState()
    val prefetch by AppSettings.readAlongPrefetchEnabled.collectAsState()
    val statusFlow = remember { SettingsIntegration.transcriptPrefetchStatus ?: MutableStateFlow(null) }
    val status by statusFlow.collectAsState()
    val options = remember(language) { TranslationTargetLanguage.pickerOptions(language) }
    ServerAdminSection(tr("Teleprompter")) {
        AbstandGroupedCard {
            SettingsCardPickerRow(
                icon = SF.translate,
                title = tr("Translation language"),
                selection = options.firstOrNull { it.first == language } ?: (language to TranslationTargetLanguage.displayName(language)),
                options = options,
                label = { it.second },
                onSelect = { AppSettings.setTranslationTargetLanguageCode(it.first) },
            )
        }
        AbstandGroupedCard {
            SettingsCardToggleRow(
                icon = SF.textBubble,
                title = tr("Prepare transcripts in background"),
                // iOS: nur bei eingeschaltetem Schalter ein Statustext.
                subtitle = if (prefetch) status ?: PREFETCH_IDLE_TEXT else null,
                checked = prefetch,
                onCheckedChange = { AppSettings.setReadAlongPrefetchEnabled(it) },
            )
        }
    }
}

/** iOS: Ruhetext der Transkript-Vorproduktion. */
private val PREFETCH_IDLE_TEXT: String get() = tr("Downloaded titles are up to date. More is prepared overnight while charging.")
