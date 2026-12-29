// apps/mobile/android/app/src/main/kotlin/io/github/lixuedenon/localroll_mobile/Notify.kt
package io.github.lixuedenon.localroll_mobile

import android.Manifest
import android.app.Activity
import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Notifications made on this phone (see lib/services/reminders.dart): shown
 * at once, or "not backed up for 7 days" at a set time — also when the app
 * is closed or the phone was restarted. Channel: localroll/notify.
 */
object Notify {
    private const val CHANNEL_ID = "reminders"
    private const val PREFS = "reminders"
    private const val REMIND_ID = 2001

    fun register(activity: Activity, messenger: BinaryMessenger) {
        MethodChannel(messenger, "localroll/notify").setMethodCallHandler { call, result ->
            val ctx = activity.applicationContext
            val title = call.argument<String>("title") ?: ""
            val body = call.argument<String>("body") ?: ""
            val channel = call.argument<String>("channel") ?: "Keepnear"
            when (call.method) {
                "ask" -> {
                    if (Build.VERSION.SDK_INT >= 33 && !permitted(ctx)) {
                        activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 7002)
                    }
                    result.success(allowed(ctx))
                }
                "allowed" -> result.success(allowed(ctx))
                "show" -> {
                    val id = if (call.argument<String>("id") == "arrived") 2003 else 2002
                    show(ctx, id, channel, title, body)
                    result.success(null)
                }
                "plan" -> {
                    val at = (call.argument<Number>("at") ?: 0).toLong()
                    ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
                        .putLong("at", at).putString("channel", channel).putString("title", title).putString("body", body)
                        .apply()
                    setAlarm(ctx, at)
                    result.success(null)
                }
                "unplan" -> {
                    ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().clear().apply()
                    alarms(ctx).cancel(alarmIntent(ctx))
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun permitted(ctx: Context) = Build.VERSION.SDK_INT < 33 ||
        ctx.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED

    private fun manager(ctx: Context) = ctx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
    private fun alarms(ctx: Context) = ctx.getSystemService(Context.ALARM_SERVICE) as AlarmManager

    private fun allowed(ctx: Context) = permitted(ctx) && (Build.VERSION.SDK_INT < 24 || manager(ctx).areNotificationsEnabled())

    private fun alarmIntent(ctx: Context): PendingIntent = PendingIntent.getBroadcast(
        ctx, 1, Intent(ctx, ReminderReceiver::class.java),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
    )

    /** Not to the minute, and the phone is not woken for it: no special permission needed. */
    private fun setAlarm(ctx: Context, at: Long) = alarms(ctx).set(AlarmManager.RTC, at, alarmIntent(ctx))

    /** After a restart or an update of the app: the alarm is gone, set again. */
    fun again(ctx: Context) {
        val at = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getLong("at", 0)
        if (at > 0) setAlarm(ctx, at)
    }

    /** The time has come. Once; the app sets the next one when it is opened. */
    fun due(ctx: Context) {
        val p = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (p.getLong("at", 0) <= 0) return
        show(ctx, REMIND_ID, p.getString("channel", null) ?: "Keepnear", p.getString("title", null) ?: "", p.getString("body", null) ?: "")
        p.edit().putLong("at", 0).apply()
    }

    private fun show(ctx: Context, id: Int, channel: String, title: String, body: String) {
        if (!permitted(ctx)) return
        val nm = manager(ctx)
        if (Build.VERSION.SDK_INT >= 26) {
            nm.createNotificationChannel(NotificationChannel(CHANNEL_ID, channel, NotificationManager.IMPORTANCE_DEFAULT))
        }
        val open = ctx.packageManager.getLaunchIntentForPackage(ctx.packageName)
        val pi = PendingIntent.getActivity(ctx, 0, open, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val b = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(ctx, CHANNEL_ID)
        else @Suppress("DEPRECATION") Notification.Builder(ctx)
        nm.notify(
            id,
            b.setSmallIcon(android.R.drawable.stat_sys_upload_done)
                .setContentTitle(title)
                .setContentText(body)
                .setContentIntent(pi)
                .setAutoCancel(true)
                .build(),
        )
    }
}

/** The reminder's time, and the phone's start (alarms do not survive one). */
class ReminderReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED, Intent.ACTION_MY_PACKAGE_REPLACED -> Notify.again(context)
            else -> Notify.due(context)
        }
    }
}
