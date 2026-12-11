package com.arayya.nabd

import android.app.Activity
import android.app.Application
import android.os.Bundle
import java.util.concurrent.atomic.AtomicInteger

/** Whether one of the app's screens is on screen right now (a process woken by a push has none). */
internal object NabdForeground : Application.ActivityLifecycleCallbacks {
    private val resumed = AtomicInteger(0)
    @Volatile
    private var installed = false

    @Synchronized
    fun install(app: Application) {
        if (installed) return
        installed = true
        app.registerActivityLifecycleCallbacks(this)
    }

    fun isResumed(): Boolean = resumed.get() > 0

    override fun onActivityResumed(a: Activity) {
        resumed.incrementAndGet()
    }

    override fun onActivityPaused(a: Activity) {
        if (resumed.decrementAndGet() < 0) resumed.set(0)
    }

    override fun onActivityCreated(a: Activity, b: Bundle?) {}
    override fun onActivityStarted(a: Activity) {}
    override fun onActivityStopped(a: Activity) {}
    override fun onActivitySaveInstanceState(a: Activity, b: Bundle) {}
    override fun onActivityDestroyed(a: Activity) {}
}
