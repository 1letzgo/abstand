package de.letzgo.abstand.wear

import android.app.Application
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob

/** Hält die wenigen Teile der Uhr-App zusammen; sie leben so lange wie der Prozess. */
class WearApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        instance = this
    }

    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    val library by lazy { WatchLibrary(filesDir) }
    val phone by lazy { PhoneLink(this, scope, library, DataLayerTransport(this)) }
    val downloads by lazy { WatchDownloads(this, scope, library, phone) }
    val player by lazy { WatchPlayer(this, scope, library, phone) }

    companion object {
        lateinit var instance: WearApplication
            private set
    }
}
