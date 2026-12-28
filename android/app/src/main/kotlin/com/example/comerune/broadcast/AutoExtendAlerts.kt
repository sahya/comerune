package com.example.comerune.broadcast

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.annotation.RequiresApi
import com.example.comerune.R
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Shows the results of the automatic broadcast extension as notifications of their own (Issue #888).
 * The one of the foreground service is silent and disappears when the broadcast ends.
 */
class AutoExtendAlerts(context: Context, messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {
    private val appContext = context.applicationContext
    private val manager = appContext.getSystemService(NotificationManager::class.java)

    init {
        MethodChannel(messenger, "com.example.comerune/auto_extend_alerts").setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "areEnabled" -> result.success(areEnabled())
            "show" -> {
                show(
                    title = call.argument<String>("title").orEmpty(),
                    text = call.argument<String>("text").orEmpty(),
                    isProblem = call.argument<Boolean>("isProblem") == true,
                )
                result.success(null)
            }
            "cancel" -> {
                manager.cancel(NOTIFICATION_ID)
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    /** Whether the user would see a problem. A channel that does not exist yet is not blocked. */
    private fun areEnabled(): Boolean {
        if (!manager.areNotificationsEnabled()) {
            return false
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return true
        }
        val channel = manager.getNotificationChannel(PROBLEM_CHANNEL_ID)
        return channel == null || channel.importance != NotificationManager.IMPORTANCE_NONE
    }

    private fun show(title: String, text: String, isProblem: Boolean) {
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(appContext, createChannel(isProblem))
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(appContext)
                .setPriority(if (isProblem) Notification.PRIORITY_HIGH else Notification.PRIORITY_LOW)
                .setVibrate(if (isProblem) VIBRATION else null)
        }
        val notification = builder
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(text)
            .setStyle(Notification.BigTextStyle().bigText(text))
            .setContentIntent(openAppIntent())
            .setAutoCancel(true)
            .build()
        manager.notify(NOTIFICATION_ID, notification)
    }

    /**
     * No sound in either: the user is on air, and the microphone would pick it up. A problem pops up
     * and vibrates instead.
     */
    @RequiresApi(Build.VERSION_CODES.O)
    private fun createChannel(isProblem: Boolean): String {
        val channel = if (isProblem) {
            NotificationChannel(PROBLEM_CHANNEL_ID, "自動延長の失敗", NotificationManager.IMPORTANCE_HIGH).apply {
                description = "放送を自動で延長できなかったときに知らせます"
                setSound(null, null)
                enableVibration(true)
                vibrationPattern = VIBRATION
            }
        } else {
            NotificationChannel(SUCCESS_CHANNEL_ID, "自動延長の成功", NotificationManager.IMPORTANCE_LOW).apply {
                description = "放送を自動で延長したときに、音を出さずに知らせます"
            }
        }
        manager.createNotificationChannel(channel)
        return channel.id
    }

    /** Brings the app back as it was, like its launcher icon does. */
    private fun openAppIntent(): PendingIntent? {
        val intent = appContext.packageManager.getLaunchIntentForPackage(appContext.packageName) ?: return null
        intent.setPackage(null)
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED)
        return PendingIntent.getActivity(
            appContext,
            0,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    private companion object {
        /** Only the latest result matters. The foreground service uses 1000. */
        const val NOTIFICATION_ID = 888
        const val PROBLEM_CHANNEL_ID = "comerune_auto_extend_problem"
        const val SUCCESS_CHANNEL_ID = "comerune_auto_extend_success"
        val VIBRATION = longArrayOf(0, 400, 200, 400)
    }
}
