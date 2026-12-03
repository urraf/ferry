package app.ferry.android

import android.app.Application

class FerryApp : Application() {
    override fun onCreate() {
        super.onCreate()
        Prefs.init(this)
        Notifs.createChannels(this)
        Transfers.init(this)
        ResumeStore.init(this)
        SendStore.init(this)
        Receiver.init(this)
        Discovery.init(this)
        Sender.init(this)
        Sounds.init(this)
        AppState.init()
    }
}
