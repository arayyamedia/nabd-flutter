package com.arayya.nabd

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.net.Uri
import android.util.Log
import com.google.firebase.FirebaseApp
import com.google.firebase.FirebaseOptions
import org.json.JSONObject

/** Runs when the app's process starts (also when a push wakes it), before the FCM service needs Firebase. */
class NabdInitProvider : ContentProvider() {
    override fun onCreate(): Boolean {
        context?.let { NabdFirebase.ensure(it) }
        return true
    }

    override fun query(u: Uri, p: Array<out String>?, s: String?, a: Array<out String>?, o: String?): Cursor? = null
    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, s: String?, a: Array<out String>?): Int = 0
    override fun update(uri: Uri, v: ContentValues?, s: String?, a: Array<out String>?): Int = 0
}

internal object NabdFirebase {
    /**
     * The default FirebaseApp, from the options the app passed to Nabd.init (saved by the plugin).
     * If the app has its own google-services.json, Firebase is already up and this does nothing.
     */
    @Synchronized
    fun ensure(ctx: Context): Boolean {
        if (FirebaseApp.getApps(ctx).isNotEmpty()) return true
        val raw = NabdStore.of(ctx).get(NabdStore.FIREBASE) ?: return false
        return try {
            val o = JSONObject(raw)
            val opts = FirebaseOptions.Builder()
                .setProjectId(o.getString("projectId"))
                .setApplicationId(o.getString("appId"))
                .setApiKey(o.getString("apiKey"))
                .setGcmSenderId(o.getString("senderId"))
                .build()
            FirebaseApp.initializeApp(ctx.applicationContext, opts)
            true
        } catch (e: Exception) {
            Log.w("Nabd", "Firebase options are not usable: ${e.message}")
            false
        }
    }
}
