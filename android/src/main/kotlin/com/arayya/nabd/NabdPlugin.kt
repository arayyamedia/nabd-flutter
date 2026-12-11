package com.arayya.nabd

import android.Manifest
import android.app.Activity
import android.app.Application
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.google.firebase.messaging.FirebaseMessaging
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import org.json.JSONArray
import org.json.JSONObject
import java.util.Locale
import java.util.TimeZone

class NabdPlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler,
    PluginRegistry.NewIntentListener, PluginRegistry.RequestPermissionsResultListener {

    private lateinit var ctx: Context
    private lateinit var channel: MethodChannel
    private var binding: ActivityPluginBinding? = null
    private var permissionResult: MethodChannel.Result? = null
    private var dartReady = false
    private val pendingOpens = mutableListOf<Map<String, Any?>>()
    private val main = Handler(Looper.getMainLooper())

    // MARK: - engine

    override fun onAttachedToEngine(b: FlutterPlugin.FlutterPluginBinding) {
        ctx = b.applicationContext
        channel = MethodChannel(b.binaryMessenger, "nabd")
        channel.setMethodCallHandler(this)
        instances.add(this)
        (ctx as? Application)?.let { NabdForeground.install(it) }
    }

    override fun onDetachedFromEngine(b: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        instances.remove(this)
    }

    override fun onAttachedToActivity(b: ActivityPluginBinding) {
        binding = b
        b.addOnNewIntentListener(this)
        b.addRequestPermissionsResultListener(this)
        handleOpen(b.activity.intent) // the tap that started the app
    }

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()
    override fun onReattachedToActivityForConfigChanges(b: ActivityPluginBinding) = onAttachedToActivity(b)

    override fun onDetachedFromActivity() {
        // the screen went away during the prompt (rotation, finish): the answer is not known yet; the real one reaches
        // Nabd through the "permission" sync when the person answers
        permissionResult?.success(if (permission() == "granted") "granted" else "not_asked")
        permissionResult = null
        binding?.removeOnNewIntentListener(this)
        binding?.removeRequestPermissionsResultListener(this)
        binding = null
    }

    override fun onNewIntent(intent: Intent): Boolean = handleOpen(intent)

    // MARK: - Dart calls

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val store = NabdStore.of(ctx)
        when (call.method) {
            "configure" -> {
                store.set(NabdStore.APP_ID, call.argument<String>("appId"))
                store.set(NabdStore.ENDPOINT, call.argument<String>("endpoint"))
                store.set(NabdStore.SHOW_FOREGROUND, if (call.argument<Boolean>("showInForeground") == false) "0" else "1")
                call.argument<Map<String, String>>("firebase")?.let { store.set(NabdStore.FIREBASE, JSONObject(it).toString()) }
                NabdNotifier.ensureDefaultChannel(ctx)
                fetchToken()
                result.success(null)
            }
            "deviceInfo" -> result.success(
                mapOf(
                    "platform" to "android",
                    "token" to store.get(NabdStore.TOKEN),
                    "permission" to permission(),
                    "locale" to Locale.getDefault().toLanguageTag(),
                    "timezone" to TimeZone.getDefault().id,
                    "app_version" to appVersion(),
                    "os_version" to Build.VERSION.RELEASE,
                    "model" to "${Build.MANUFACTURER} ${Build.MODEL}",
                ),
            )
            "requestPermission" -> requestPermission(result)
            "kvGet" -> result.success(store.get("kv." + call.argument<String>("key")))
            "kvSet" -> {
                store.set("kv." + call.argument<String>("key"), call.argument<String>("value"))
                result.success(null)
            }
            "secretGet" -> result.success(store.secret())
            "secretSet" -> {
                store.setSecret(call.argument<String>("value"))
                result.success(null)
            }
            "clearBadge" -> {
                store.set(NabdStore.BADGE, null)
                result.success(null)
            }
            "laTake" -> result.success(emptyList<Any>()) // Live Activities are iPhone only
            "laSetEnabled" -> result.success(null)
            "drainOpened" -> {
                dartReady = true
                val l = pendingOpens.toList()
                pendingOpens.clear()
                result.success(l)
            }
            else -> result.notImplemented()
        }
    }

    private fun appVersion(): String = try {
        ctx.packageManager.getPackageInfo(ctx.packageName, 0).versionName ?: ""
    } catch (_: Exception) {
        ""
    }

    // MARK: - permission

    private fun permission(): String {
        if (NotificationManagerCompat.from(ctx).areNotificationsEnabled()) return "granted"
        if (Build.VERSION.SDK_INT >= 33 &&
            ContextCompat.checkSelfPermission(ctx, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
            NabdStore.of(ctx).get(NabdStore.ASKED) == null
        ) return "not_asked"
        return "denied"
    }

    private fun requestPermission(result: MethodChannel.Result) {
        val act: Activity? = binding?.activity
        if (Build.VERSION.SDK_INT < 33 || act == null || act.isFinishing || act.isDestroyed || permission() == "granted" ||
            ContextCompat.checkSelfPermission(ctx, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        ) {
            result.success(permission())
            return
        }
        permissionResult?.success(permission()) // a second prompt while one is open: answer the first
        permissionResult = result
        NabdStore.of(ctx).set(NabdStore.ASKED, "1")
        ActivityCompat.requestPermissions(act, arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQUEST_CODE)
    }

    override fun onRequestPermissionsResult(code: Int, perms: Array<out String>, grants: IntArray): Boolean {
        if (code != REQUEST_CODE) return false
        permissionResult?.success(permission())
        permissionResult = null
        channel.invokeMethod("permission", null)
        return true
    }

    // MARK: - token

    private fun fetchToken() {
        if (!NabdFirebase.ensure(ctx)) {
            Log.w("Nabd", "Firebase is not set up: pass androidFirebase to Nabd.init (or add google-services.json)")
            return
        }
        try {
            FirebaseMessaging.getInstance().token
                .addOnSuccessListener { t -> tokenChanged(ctx, t) }
                .addOnFailureListener { e -> Log.w("Nabd", "No FCM token yet: ${e.message}") }
        } catch (e: Exception) {
            Log.w("Nabd", "FCM is not available: ${e.message}")
        }
    }

    // MARK: - opens

    private fun handleOpen(intent: Intent?): Boolean {
        val raw = intent?.getStringExtra(NabdNotifier.EXTRA_OPEN) ?: return false
        intent.removeExtra(NabdNotifier.EXTRA_OPEN) // not again when the activity is re-created
        val o = try {
            JSONObject(raw)
        } catch (_: Exception) {
            return false
        }
        // only opens from notifications Nabd posted, each once (not a forged intent, not a replay after process death)
        if (!NabdNotifier.consumeNonce(ctx, o.optString("k"))) return false
        // a button does not close its notification by itself
        NotificationManagerCompat.from(ctx).cancel(o.optString("ntag").ifEmpty { null }, o.optInt("nid"))
        val ref = o.optString("r")
        if (ref.isNotEmpty()) Thread { NabdNotifier.receipt(ctx, ref, "opened") }.start()
        val open = mutableMapOf<String, Any?>("m" to o.optString("m"))
        o.optString("u").ifEmpty { null }?.let { open["u"] = it }
        o.optJSONObject("d")?.let { open["d"] = toMap(it) }
        o.optString("action").ifEmpty { null }?.let { open["action"] = it }
        if (dartReady) channel.invokeMethod("opened", open) else pendingOpens.add(open)
        return true
    }

    companion object {
        private const val REQUEST_CODE = 0x4e61 // "Na"

        /** Every attached engine (the app's, and any background engine another plugin starts). */
        private val instances = java.util.concurrent.CopyOnWriteArraySet<NabdPlugin>()

        /** A Nabd push that arrived while one of the app's screens is on: every engine running Nabd is told. */
        internal fun received(raw: String) {
            val n = try { JSONObject(raw) } catch (e: Exception) { return }
            val got = mutableMapOf<String, Any?>("m" to n.optString("m"))
            n.optJSONObject("d")?.let { got["d"] = toMap(it) }
            for (p in instances) p.main.post { if (p.dartReady) p.channel.invokeMethod("received", got) }
        }

        /** A new FCM token (from the service or the first fetch): kept, and every engine running Nabd is told. */
        internal fun tokenChanged(ctx: Context, token: String) {
            val store = NabdStore.of(ctx)
            if (store.get(NabdStore.TOKEN) == token) return
            store.set(NabdStore.TOKEN, token)
            for (p in instances) p.main.post { p.channel.invokeMethod("token", null) }
        }

        private fun toMap(o: JSONObject): Map<String, Any?> =
            o.keys().asSequence().associateWith { k -> fromJson(o.get(k)) }

        private fun fromJson(v: Any?): Any? = when (v) {
            is JSONObject -> toMap(v)
            is JSONArray -> (0 until v.length()).map { fromJson(v.get(it)) }
            JSONObject.NULL -> null
            else -> v
        }
    }
}
