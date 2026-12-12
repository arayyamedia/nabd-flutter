package com.arayya.nabd

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import java.io.ByteArrayOutputStream
import java.util.UUID
import android.graphics.Color
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import org.json.JSONArray
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL

/** Draws a Nabd push (the data message FCM carried) and reports receipts. */
internal object NabdNotifier {
    const val DEFAULT_CHANNEL = "nabd_default"
    const val EXTRA_OPEN = "nabd_open"
    const val ACTION_OPEN = "com.arayya.nabd.OPEN"
    private const val TAG = "Nabd"

    fun ensureDefaultChannel(ctx: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val nm = ctx.getSystemService(NotificationManager::class.java) ?: return
        if (nm.getNotificationChannel(DEFAULT_CHANNEL) != null) return
        val name = channelName(ctx)
        nm.createNotificationChannel(NotificationChannel(DEFAULT_CHANNEL, name, NotificationManager.IMPORTANCE_HIGH))
    }

    private fun channelName(ctx: Context): String =
        if (ctx.resources.configuration.locales[0].language == "ar") "الإشعارات" else "Notifications"

    /** Called from the FCM service thread (it may block for up to ~10 s: image download and the receipt). */
    fun handle(ctx: Context, raw: String) {
        val n = try {
            JSONObject(raw)
        } catch (e: Exception) {
            Log.w(TAG, "Not a Nabd payload")
            return
        }
        val ref = n.optString("r")
        if (n.optInt("s") == 1) { // silent: nothing to draw
            if (ref.isNotEmpty()) receipt(ctx, ref, "delivered")
            return
        }
        val store = NabdStore.of(ctx)
        val showFg = store.get(NabdStore.SHOW_FOREGROUND) != "0"
        // «delivered» = shown, or reached the app while it was open and set not to show; never for a push the phone
        // did not show (notifications off, drawing failed)
        val reached = if (!showFg && NabdForeground.isResumed()) {
            true
        } else {
            try {
                draw(ctx, n, store)
            } catch (e: Throwable) {
                Log.w(TAG, "Could not show the notification: ${e.message}")
                false
            }
        }
        if (reached && ref.isNotEmpty()) receipt(ctx, ref, "delivered")
    }

    /** Returns true when the notification was posted. */
    private fun draw(ctx: Context, n: JSONObject, store: NabdStore): Boolean {
        ensureDefaultChannel(ctx)
        val nm = NotificationManagerCompat.from(ctx)
        if (!nm.areNotificationsEnabled()) return false
        // Android 13+: the runtime permission, checked explicitly (notifications can be «enabled» before it is granted)
        if (Build.VERSION.SDK_INT >= 33 &&
            ContextCompat.checkSelfPermission(ctx, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) return false
        val tag = n.optString("c").ifEmpty { null }
        val id = if (tag != null) 0 else nextId(store)
        val channel = n.optString("ch").let { c ->
            if (c.isNotEmpty() && channelExists(ctx, c)) c else DEFAULT_CHANNEL
        }
        val title = n.optString("t")
        val body = n.optString("bd")
        val nonce = newNonce(ctx) // one per notification, shared by the body and its buttons
        val b = NotificationCompat.Builder(ctx, channel)
            .setSmallIcon(smallIcon(ctx))
            .setContentText(body)
            .setAutoCancel(true)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setContentIntent(openIntent(ctx, n, nonce, null, null, id, tag))
        if (title.isNotEmpty()) b.setContentTitle(title)
        n.optString("st").ifEmpty { null }?.let { b.setSubText(it) }
        n.optString("co").ifEmpty { null }?.let { c ->
            try {
                b.setColor(Color.parseColor(c))
            } catch (_: Exception) {
            }
        }
        badge(n, store)?.let { b.setNumber(it) }
        val buttons = n.optJSONArray("b") ?: JSONArray()
        for (i in 0 until minOf(3, buttons.length())) {
            val x = buttons.optJSONObject(i) ?: continue
            val bid = x.optString("id")
            val text = x.optString("t")
            if (bid.isEmpty() || text.isEmpty()) continue
            val pi = openIntent(ctx, n, nonce, bid, x.optString("u").ifEmpty { null }, id, tag) ?: continue
            b.addAction(0, text, pi)
        }
        b.setStyle(NotificationCompat.BigTextStyle().bigText(body))
        val picture = n.optString("i").ifEmpty { null }?.let { picture(it) }
        if (picture != null) {
            try {
                b.setLargeIcon(picture)
                b.setStyle(NotificationCompat.BigPictureStyle().bigPicture(picture).bigLargeIcon(null as Bitmap?))
                nm.notify(tag, id, b.build())
                return true
            } catch (e: Throwable) {
                Log.w(TAG, "Picture not shown: ${e.message}")
                b.setLargeIcon(null as Bitmap?)
                b.setStyle(NotificationCompat.BigTextStyle().bigText(body))
            }
        }
        nm.notify(tag, id, b.build()) // without the picture rather than not at all
        return true
    }

    private fun badge(n: JSONObject, store: NabdStore): Int? {
        val now = store.get(NabdStore.BADGE)?.toIntOrNull() ?: 0
        val v = when {
            n.has("bs") -> n.optInt("bs")
            n.has("bi") -> maxOf(0, now + n.optInt("bi"))
            else -> return null
        }
        store.set(NabdStore.BADGE, v.toString())
        return v
    }

    private fun nextId(store: NabdStore): Int {
        val v = ((store.get(NabdStore.NOTIF_SEQ)?.toIntOrNull() ?: 0) % 100_000) + 1
        store.set(NabdStore.NOTIF_SEQ, v.toString())
        return v
    }

    private fun channelExists(ctx: Context, id: String): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return true
        return ctx.getSystemService(NotificationManager::class.java)?.getNotificationChannel(id) != null
    }

    /** meta-data com.arayya.nabd.notification_icon in the app's manifest, else drawable ic_stat_nabd, else the app icon. */
    private fun smallIcon(ctx: Context): Int {
        try {
            val ai = ctx.packageManager.getApplicationInfo(ctx.packageName, PackageManager.GET_META_DATA)
            val r = ai.metaData?.getInt("com.arayya.nabd.notification_icon", 0) ?: 0
            if (r != 0) return r
        } catch (_: Exception) {
        }
        val d = ctx.resources.getIdentifier("ic_stat_nabd", "drawable", ctx.packageName)
        if (d != 0) return d
        return ctx.applicationInfo.icon
    }

    /**
     * Opens the app's launcher activity explicitly (not as a fresh launch), so a running app gets onNewIntent. The
     * extra carries a one-time nonce: an open that another app forges, or one replayed after process death, is ignored.
     */
    private fun openIntent(
        ctx: Context, n: JSONObject, nonce: String, action: String?, buttonUrl: String?, id: Int, tag: String?,
    ): PendingIntent? {
        val launcher = ctx.packageManager.getLaunchIntentForPackage(ctx.packageName)?.component ?: run {
            Log.w(TAG, "No launcher activity: a tap cannot open the app")
            return null
        }
        val open = JSONObject()
        open.put("k", nonce)
        open.put("m", n.optString("m"))
        open.put("r", n.optString("r"))
        (buttonUrl ?: n.optString("u").ifEmpty { null })?.let { open.put("u", it) }
        n.optJSONObject("d")?.let { open.put("d", it) }
        action?.let { open.put("action", it) }
        open.put("nid", id)
        tag?.let { open.put("ntag", it) }
        val intent = Intent(ACTION_OPEN)
            .setComponent(ComponentName(launcher.packageName, launcher.className))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            .putExtra(EXTRA_OPEN, open.toString())
        val code = (n.optString("m") + (action ?: "") + id).hashCode()
        return PendingIntent.getActivity(
            ctx, code, intent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    private const val MAX_IMAGE_BYTES = 5_000_000
    private const val MAX_IMAGE_SIDE = 1024
    private const val IMAGE_BUDGET_MS = 4_000L

    /** The picture: https only, 4 s and 5 MB at most in all, scaled down to 1024 px. Null on any trouble. */
    private fun picture(url: String): Bitmap? {
        if (!url.startsWith("https://")) return null
        val bytes = try {
            download(url)
        } catch (_: Throwable) {
            null
        } ?: return null
        return try {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
            if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
            var sample = 1
            while (maxOf(bounds.outWidth, bounds.outHeight) / sample > MAX_IMAGE_SIDE) sample *= 2
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size, BitmapFactory.Options().apply { inSampleSize = sample })
        } catch (_: Throwable) { // OutOfMemoryError included: never crash the app for a picture
            null
        }
    }

    private fun download(url: String): ByteArray? {
        val deadline = System.nanoTime() + IMAGE_BUDGET_MS * 1_000_000
        val c = URL(url).openConnection() as HttpURLConnection
        c.connectTimeout = 3_000
        c.readTimeout = 3_000
        c.instanceFollowRedirects = true
        try {
            if (c.responseCode !in 200..299 || c.contentLengthLong > MAX_IMAGE_BYTES) return null
            val out = ByteArrayOutputStream()
            val buf = ByteArray(16 * 1024)
            c.inputStream.use { inp ->
                while (true) {
                    if (System.nanoTime() > deadline) return null
                    val r = inp.read(buf)
                    if (r < 0) break
                    out.write(buf, 0, r)
                    if (out.size() > MAX_IMAGE_BYTES) return null
                }
            }
            return out.toByteArray()
        } finally {
            c.disconnect()
        }
    }

    // one-time open nonces: one per notification, the 300 most recent (a notification left in the tray longer than
    // 300 newer ones is the only tap that is ignored)
    private const val NONCES = "open.nonces"

    @Synchronized
    private fun newNonce(ctx: Context): String {
        val store = NabdStore.of(ctx)
        val l = try { JSONArray(store.get(NONCES) ?: "[]") } catch (_: Exception) { JSONArray() }
        val k = UUID.randomUUID().toString()
        l.put(k)
        val keep = JSONArray()
        for (i in maxOf(0, l.length() - 300) until l.length()) keep.put(l.getString(i))
        store.set(NONCES, keep.toString())
        return k
    }

    /** True once per nonce: the open is real and seen for the first time. */
    @Synchronized
    fun consumeNonce(ctx: Context, k: String): Boolean {
        if (k.isEmpty()) return false
        val store = NabdStore.of(ctx)
        val l = try { JSONArray(store.get(NONCES) ?: "[]") } catch (_: Exception) { JSONArray() }
        val keep = JSONArray()
        var found = false
        for (i in 0 until l.length()) if (l.getString(i) == k) found = true else keep.put(l.getString(i))
        if (found) store.set(NONCES, keep.toString())
        return found
    }

    /** POST /v1/sdk/receipts. Blocking: call from a background thread. */
    fun receipt(ctx: Context, ref: String, event: String) {
        val store = NabdStore.of(ctx)
        val appId = store.get(NabdStore.APP_ID) ?: return
        val ep = store.get(NabdStore.ENDPOINT) ?: return
        try {
            val c = URL(ep.trimEnd('/') + "/v1/sdk/receipts").openConnection() as HttpURLConnection
            c.requestMethod = "POST"
            c.connectTimeout = 4_000
            c.readTimeout = 4_000
            c.doOutput = true
            c.setRequestProperty("Content-Type", "application/json")
            val body = JSONObject()
                .put("app_id", appId)
                .put("items", JSONArray().put(JSONObject().put("r", ref).put("e", event)))
            c.outputStream.use { it.write(body.toString().toByteArray(Charsets.UTF_8)) }
            c.responseCode
            c.disconnect()
        } catch (e: Exception) {
            Log.w(TAG, "Receipt not sent: ${e.message}")
        }
    }
}
