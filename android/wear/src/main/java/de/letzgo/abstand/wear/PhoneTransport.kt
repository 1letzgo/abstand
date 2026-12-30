package de.letzgo.abstand.wear

import android.content.Context
import android.net.Uri
import com.google.android.gms.wearable.CapabilityClient
import com.google.android.gms.wearable.CapabilityInfo
import com.google.android.gms.wearable.ChannelClient
import com.google.android.gms.wearable.MessageEvent
import com.google.android.gms.wearable.Wearable
import com.google.android.gms.wearable.WearableListenerService
import de.letzgo.abstand.watchlink.WatchPaths
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.launch
import kotlinx.coroutines.tasks.await
import kotlinx.coroutines.withContext
import java.io.File

/** Weg zum Handy. Eigene Schnittstelle, damit sich alles Übrige ohne gekoppeltes Handy prüfen lässt. */
interface PhoneTransport {
    /** `false`, wenn kein Handy mit abstand erreichbar ist und deshalb sicher nichts verschickt wurde. */
    suspend fun send(data: ByteArray): Boolean
}

/** Über die Play-Dienste (Bluetooth oder WLAN, das entscheidet das System). */
class DataLayerTransport(private val context: Context) : PhoneTransport {
    override suspend fun send(data: ByteArray): Boolean {
        val nodes = Wearable.getCapabilityClient(context).getCapability(WatchPaths.PHONE_CAPABILITY, CapabilityClient.FILTER_REACHABLE).await().nodes
        val node = nodes.firstOrNull { it.isNearby } ?: nodes.firstOrNull() ?: return false
        Wearable.getMessageClient(context).sendMessage(node.id, WatchPaths.REQUEST, data).await()
        return true
    }
}

/** Antworten und Dateien vom Handy, auch wenn die Uhr-App gerade nicht sichtbar ist. */
class PhoneListenerService : WearableListenerService() {
    private val app get() = WearApplication.instance

    override fun onMessageReceived(event: MessageEvent) {
        if (event.path == WatchPaths.UPDATE) app.scope.launch { app.phone.receive(event.data) }
    }

    override fun onChannelOpened(channel: ChannelClient.Channel) {
        val transferId = WatchPaths.transferId(channel.path) ?: return
        val client = Wearable.getChannelClient(app)
        app.scope.launch {
            val isWanted = app.downloads.offerFile(transferId) { target -> receive(client, channel, target) }
            if (!isWanted) client.close(channel)
        }
    }

    /** Hängt an [target] an und kehrt zurück, wenn das Handy fertig ist oder die Verbindung abreißt. */
    private suspend fun receive(client: ChannelClient, channel: ChannelClient.Channel, target: File) {
        val closed = CompletableDeferred<Unit>()
        val callback = object : ChannelClient.ChannelCallback() {
            override fun onInputClosed(channel: ChannelClient.Channel, reason: Int, errorCode: Int) { closed.complete(Unit) }
            override fun onChannelClosed(channel: ChannelClient.Channel, reason: Int, errorCode: Int) { closed.complete(Unit) }
        }
        try {
            client.registerChannelCallback(channel, callback).await()
            client.receiveFile(channel, Uri.fromFile(target), true).await()
            closed.await()
        } finally {
            withContext(NonCancellable) {
                runCatching { client.unregisterChannelCallback(channel, callback).await() }
                runCatching { client.close(channel).await() }
            }
        }
    }

    /** Handy wieder da: liegen gebliebenen Fortschritt nachreichen. */
    override fun onCapabilityChanged(info: CapabilityInfo) {
        if (info.nodes.isNotEmpty()) app.scope.launch { app.phone.sendReports() }
    }
}
