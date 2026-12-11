package com.arayya.nabd

import android.content.Context
import org.json.JSONObject
import java.io.File

/**
 * Nabd's small key-value store: one JSON file in noBackupFilesDir, so a backup restored on a new phone does not
 * carry this phone's device id and secret (the two phones would otherwise share one Nabd device).
 * The secret sits in its own file, apart from the rest.
 */
internal class NabdStore private constructor(dir: File) {
    private val kvFile = File(dir, "nabd_kv.json")
    private val secretFile = File(dir, "nabd_secret")
    private var cache: JSONObject? = null

    @Synchronized
    private fun all(): JSONObject {
        cache?.let { return it }
        val o = try {
            if (kvFile.exists()) JSONObject(kvFile.readText()) else JSONObject()
        } catch (_: Exception) {
            JSONObject()
        }
        cache = o
        return o
    }

    @Synchronized
    fun get(key: String): String? = all().optString(key, "").ifEmpty { null }

    @Synchronized
    fun set(key: String, value: String?) {
        val o = all()
        if (value == null) o.remove(key) else o.put(key, value)
        write(kvFile, o.toString())
    }

    @Synchronized
    fun secret(): String? = try {
        if (secretFile.exists()) secretFile.readText().ifEmpty { null } else null
    } catch (_: Exception) {
        null
    }

    @Synchronized
    fun setSecret(v: String?) {
        if (v == null) secretFile.delete() else write(secretFile, v)
    }

    private fun write(f: File, text: String) {
        val tmp = File(f.parentFile, f.name + ".tmp")
        tmp.writeText(text)
        if (!tmp.renameTo(f)) {
            f.writeText(text)
            tmp.delete()
        }
    }

    companion object {
        @Volatile
        private var instance: NabdStore? = null

        fun of(ctx: Context): NabdStore =
            instance ?: synchronized(this) {
                instance ?: NabdStore(ctx.applicationContext.noBackupFilesDir).also { instance = it }
            }

        // keys the native side uses itself (Dart's keys are prefixed "kv.")
        const val APP_ID = "cfg.app_id"
        const val ENDPOINT = "cfg.endpoint"
        const val FIREBASE = "cfg.firebase"
        const val SHOW_FOREGROUND = "cfg.show_foreground"
        const val TOKEN = "fcm.token"
        const val ASKED = "perm.asked"
        const val NOTIF_SEQ = "notif.seq"
        const val BADGE = "badge"
    }
}
