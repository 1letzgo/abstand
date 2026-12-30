package de.letzgo.abstand.watch

import android.content.Context
import android.net.Uri
import com.google.android.gms.wearable.CapabilityClient
import com.google.android.gms.wearable.MessageEvent
import com.google.android.gms.wearable.Wearable
import com.google.android.gms.wearable.WearableListenerService
import de.letzgo.abstand.watchlink.WatchCodec
import de.letzgo.abstand.watchlink.WatchPaths
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.tasks.await
import kotlinx.coroutines.withContext
import java.io.File

/** Weg zur Uhr. Getrennt vom Inhalt ([WatchBridge]), damit sich der ohne echte Uhr prüfen lässt. */
interface WatchTransport {
    /** [node] = `null`: alle Uhren mit abstand. */
    suspend fun send(node: String?, path: String, data: ByteArray)

    suspend fun sendFile(node: String, path: String, file: File, offset: Long)
}

/** Über die Play-Dienste (Bluetooth oder WLAN, das entscheidet das System). */
class DataLayerTransport(private val context: Context) : WatchTransport {
    override suspend fun send(node: String?, path: String, data: ByteArray) {
        val nodes = if (node != null) listOf(node) else {
            Wearable.getCapabilityClient(context).getCapability(WatchPaths.WATCH_CAPABILITY, CapabilityClient.FILTER_REACHABLE).await().nodes.map { it.id }
        }
        nodes.forEach { Wearable.getMessageClient(context).sendMessage(it, path, data).await() }
    }

    override suspend fun sendFile(node: String, path: String, file: File, offset: Long) {
        val client = Wearable.getChannelClient(context)
        val channel = client.openChannel(node, path).await()
        // Die Play-Dienste lesen selbst weiter; die Uhr schließt den Kanal, wenn sie alles hat.
        withContext(Dispatchers.IO) { client.sendFile(channel, Uri.fromFile(file), offset, -1L).await() }
    }
}

/** Nimmt Anfragen der Uhr an, auch wenn die App gerade nicht läuft. Aufruf im Hintergrund-Thread des Dienstes. */
class WatchListenerService : WearableListenerService() {
    override fun onMessageReceived(event: MessageEvent) {
        if (event.path != WatchPaths.REQUEST) return
        val request = WatchCodec.request(event.data) ?: return
        // Warten hält den Dienst (und damit die App) am Leben, bis die Anfrage erledigt ist.
        runBlocking { WatchBridge.handle(event.sourceNodeId, request) }
    }
}
