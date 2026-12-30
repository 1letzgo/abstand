package de.letzgo.abstand.ui.player

import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.platform.LocalContext
import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.player.CastOutput
import de.letzgo.abstand.ui.AppType
import de.letzgo.abstand.ui.Theme
import de.letzgo.abstand.ui.SF
import de.letzgo.abstand.ui.components.AbstandGroupedCard
import de.letzgo.abstand.ui.components.AbstandSheet
import de.letzgo.abstand.ui.components.SettingsCardActionRow
import de.letzgo.abstand.ui.components.SettingsCardDivider
import de.letzgo.abstand.ui.components.SettingsCardInfoRow

/**
 * Ausgabe wählen: dieses Handy (mit dem System-Umschalter für Bluetooth) oder ein Chromecast im WLAN.
 * Nur Android — auf iOS erledigt das die AirPlay-Auswahl des Systems.
 */
@Composable
fun AudioOutputSheet(onDismiss: () -> Unit) {
    val context = LocalContext.current
    val devices by CastOutput.devices.collectAsState()
    val connectedName by CastOutput.connectedName.collectAsState()
    val connectingId by CastOutput.connectingId.collectAsState()
    val failed by CastOutput.connectionFailed.collectAsState()
    DisposableEffect(Unit) {
        CastOutput.startScan()
        onDispose { CastOutput.stopScan() }
    }
    AbstandSheet(title = tr("Audio output"), onDismiss = onDismiss) {
        AbstandGroupedCard {
            SettingsCardActionRow(
                icon = SF.phone,
                title = tr("This phone"),
                trailingIcon = SF.checkmark.takeIf { connectedName == null },
                onClick = {
                    if (connectedName != null) CastOutput.disconnect()
                    onDismiss()
                },
            )
            SettingsCardDivider()
            SettingsCardActionRow(
                icon = SF.speakerWave3,
                title = tr("Bluetooth and other speakers"),
                onClick = {
                    if (connectedName != null) CastOutput.disconnect()
                    onDismiss()
                    AudioOutputSwitcher.show(context)
                },
            )
        }
        AbstandGroupedCard {
            if (devices.isEmpty() && connectedName == null) {
                SettingsCardInfoRow(SF.cast, tr("Looking for Chromecast devices …"), tr("The device must be on the same Wi-Fi."))
            }
            val names = devices.map { it.name }
            // Verbundenes Gerät zeigen, auch wenn die Suche es (noch) nicht meldet.
            connectedName?.takeIf { it !in names }?.let { SettingsCardInfoRow(SF.cast, it, trailingIcon = SF.checkmark) }
            devices.forEachIndexed { i, device ->
                if (i > 0) SettingsCardDivider()
                SettingsCardActionRow(
                    icon = SF.cast,
                    title = device.name,
                    trailingIcon = SF.checkmark.takeIf { device.name == connectedName },
                    isBusy = device.id == connectingId,
                    onClick = { if (device.name != connectedName) CastOutput.connect(device) },
                )
            }
        }
        val note = when {
            failed -> tr("Couldn’t connect. Check that the device is on and in the same Wi-Fi.")
            else -> tr("A Chromecast plays directly from your server, at up to 2× speed. Equalizer and even volume don’t apply there.")
        }
        Text(note, style = AppType.bodySmall, color = Theme.palette.textSecondary)
    }
}
