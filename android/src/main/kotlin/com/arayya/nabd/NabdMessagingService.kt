package com.arayya.nabd

import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage

/** FCM is only the pipe: every Nabd push arrives as a data message and Nabd draws it. */
class NabdMessagingService : FirebaseMessagingService() {
    override fun onMessageReceived(message: RemoteMessage) {
        val raw = message.data["nabd"] ?: return // not ours
        NabdNotifier.handle(applicationContext, raw)
        if (NabdForeground.isResumed()) NabdPlugin.received(raw) // the app is on screen: Dart's Nabd.onReceived
    }

    override fun onNewToken(token: String) {
        NabdPlugin.tokenChanged(applicationContext, token)
    }
}
