package com.lifeos.lifeos_app

import android.app.*
import android.content.*
import android.os.Build
import org.json.JSONArray
import org.json.JSONObject
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

// Keep only one pending OS alarm. The local plan survives reboot without network polling.
// 提醒语义（方案第 109 行）：
// - 到点且在一小时宽限内：按原样逐条发布通知；
// - 超过宽限仍未送达（关机/重启/闹钟延迟/权限被关）：不再静默丢弃，补发一条「有 N 项提醒未送达」摘要；
// - 每条提醒的发布/未送达/被划掉/被打开都写入本地审计（lifeos_reminder_events），
//   通知「已发布」或「被划掉/被点开」只表示用户看见过，绝不等于已读/已确认/已完成。
class ReminderReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == ACTION_CAPTURE_WATCHDOG) {
            PaymentNotificationListener.ensureBound(context.applicationContext)
            return
        }
        if (intent.action == Intent.ACTION_BOOT_COMPLETED ||
            intent.action == Intent.ACTION_MY_PACKAGE_REPLACED) {
            PaymentNotificationListener.ensureBound(context.applicationContext, force = true)
            PaymentNotificationListener.scheduleWatchdog(context.applicationContext)
        }
        if (intent.action == ACTION_FOCUS) {
            showFocusAlarm(context.applicationContext, intent)
            return
        }
        if (intent.action == ACTION_DISMISSED) {
            recordDismissed(context.applicationContext, intent)
            return
        }
        val raw = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).getString(KEY_PLAN, "[]")
        val plan = try {
            JSONArray(raw)
        } catch (_: Exception) {
            JSONArray()
        }
        schedule(context.applicationContext, plan)
    }

    companion object {
        private const val CHANNEL = "lifeos_daily"
        private const val PREFS_NAME = "lifeos_reminders"
        private const val KEY_PLAN = "plan"
        /** v2.5.7：记录已发送提醒指纹（key@at -> sentMs），防止 App 覆盖更新或重排时重复弹出同一提醒。 */
        private const val KEY_SENT = "sent_fingerprints_json"
        private const val SENT_TTL_MS = 48L * 3600L * 1000L
        /** 提醒审计事件存放位置（MainActivity.drainReminderEvents 读取同一常量）。 */
        const val EVENTS_PREFS_NAME = "lifeos_reminder_events"
        const val KEY_EVENTS = "events"
        private const val MAX_EVENTS = 200

        /** 到点后一小时宽限；超过视为未送达，进入补发摘要。 */
        private const val GRACE_MS = 3600000L
        private const val REQUEST_CODE_OPEN = 412

        /** 补发摘要通知使用固定 id，与单条提醒的 key.hashCode() 区分。 */
        private const val MISSED_NOTIFICATION_ID = 0x4C494645 // "LIFE"

        const val ACTION_DISMISSED = "com.lifeos.lifeos_app.action.REMINDER_DISMISSED"
        const val ACTION_CAPTURE_WATCHDOG = "com.lifeos.lifeos_app.action.CAPTURE_WATCHDOG"
        /** 专注计时结束闹钟：独立 action + requestCode(415)，与每日提醒的整体重排(411)互不影响。 */
        const val ACTION_FOCUS = "com.lifeos.lifeos_app.action.FOCUS_ALARM"
        private const val FOCUS_CHANNEL = "lifeos_focus"
        private const val REQUEST_CODE_FOCUS = 415
        private const val FOCUS_NOTIFICATION_ID = 0x464F4355 // "FOCU"
        private const val EXTRA_FOCUS_TITLE = "focus_title"
        private const val EXTRA_FOCUS_BODY = "focus_body"
        private const val EXTRA_NOTIFICATION_ID = "notification_id"
        private const val EXTRA_ENTRY_KEY = "entry_key"
        private const val EXTRA_EVENT_ID = "event_id"
        private const val SUMMARY_KEY = "__missed_summary__"

        fun schedule(context: Context, plan: JSONArray) {
            val app = context.applicationContext
            val manager = app.getSystemService(NotificationManager::class.java)
            val alarms = app.getSystemService(AlarmManager::class.java)
            val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            val pending = PendingIntent.getBroadcast(app, 411, Intent(app, ReminderReceiver::class.java), flags)
            try {
                alarms.cancel(pending)
            } catch (_: Exception) {
            }
            if (Build.VERSION.SDK_INT >= 26) {
                manager.createNotificationChannel(
                    NotificationChannel(CHANNEL, "日常提醒", NotificationManager.IMPORTANCE_DEFAULT)
                )
            }

            val now = System.currentTimeMillis()
            val prefs = app.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val sentMap = try {
                JSONObject(prefs.getString(KEY_SENT, "{}") ?: "{}")
            } catch (_: Exception) {
                JSONObject()
            }
            // 清理超过 48 小时的旧去重记录
            val cleanedSent = JSONObject()
            val keysIter = sentMap.keys()
            while (keysIter.hasNext()) {
                val k = keysIter.next()
                val ts = sentMap.optLong(k, 0L)
                if (now - ts in 0..SENT_TTL_MS) {
                    cleanedSent.put(k, ts)
                }
            }

            val future = JSONArray()
            val dueFresh = ArrayList<JSONObject>()
            val missed = ArrayList<JSONObject>()
            for (i in 0 until plan.length()) {
                val entry = try {
                    plan.getJSONObject(i)
                } catch (_: Exception) {
                    continue
                }
                val at = entry.optLong("at", 0L)
                if (at <= 0L) continue
                val fp = "${entry.optString("key", "")}@$at"
                if (cleanedSent.has(fp)) continue
                if (at > now) {
                    future.put(entry)
                } else if (now - at > GRACE_MS) {
                    missed.add(entry)
                    cleanedSent.put(fp, now)
                } else {
                    dueFresh.add(entry)
                    cleanedSent.put(fp, now)
                }
            }

            // 先同步持久化剩余计划与已发送去重集合，再发布通知：
            // 即使进程在发通知期间被杀或 App 覆盖更新重排，同一提醒绝不重复弹出。
            prefs.edit()
                .putString(KEY_PLAN, future.toString())
                .putString(KEY_SENT, cleanedSent.toString())
                .commit()
            if (future.length() > 0) {
                var earliest = Long.MAX_VALUE
                for (i in 0 until future.length()) {
                    val at = future.optJSONObject(i)?.optLong("at", Long.MAX_VALUE) ?: Long.MAX_VALUE
                    if (at > now && at < earliest) earliest = at
                }
                if (earliest != Long.MAX_VALUE) {
                    try {
                        alarms.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, earliest, pending)
                    } catch (_: SecurityException) {
                        // 系统拒绝精确/空闲闹钟时保留计划，下一次 onReceive/启动会按当前时间重新兜底。
                    }
                }
            }

            val enabled = try {
                manager.areNotificationsEnabled()
            } catch (_: Exception) {
                false
            }
            if (!enabled) {
                // 通知被禁用：不假装已提醒。全部记为未送达，供 App 打开时提示补看。
                for (entry in dueFresh) {
                    recordEvent(app, entry, state = STATE_UNDELIVERED, reason = "notifications_disabled", notificationId = entry.optString("key", "").hashCode(), note = "通知权限未开启，提醒未送达")
                }
                for (entry in missed) {
                    recordEvent(app, entry, state = STATE_UNDELIVERED, reason = "notifications_disabled", notificationId = entry.optString("key", "").hashCode(), note = "通知权限未开启，提醒未送达")
                }
                return
            }

            val open = PendingIntent.getActivity(
                app,
                REQUEST_CODE_OPEN,
                Intent(app, MainActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP),
                flags
            )

            // 1) 宽限内到点：保持原有逐条通知（id/title/body/点击打开方式不变），追加删除回执与审计。
            for (entry in dueFresh) {
                val key = entry.optString("key", "")
                val at = entry.optLong("at", 0L)
                val title = entry.optString("title", "提醒")
                val body = entry.optString("body", "")
                val notificationId = key.hashCode()
                val publishedEventId = eventId(notificationId, at, key)
                try {
                    val dismiss = PendingIntent.getBroadcast(
                        app,
                        notificationId,
                        Intent(app, ReminderReceiver::class.java)
                            .setAction(ACTION_DISMISSED)
                            .putExtra(EXTRA_NOTIFICATION_ID, notificationId)
                            .putExtra(EXTRA_ENTRY_KEY, key)
                            .putExtra(EXTRA_EVENT_ID, publishedEventId),
                        flags
                    )
                    val builder = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(app, CHANNEL)
                    else Notification.Builder(app)
                    val notification = builder.setSmallIcon(android.R.drawable.ic_dialog_info)
                        .setContentTitle(title).setContentText(body)
                        .setVisibility(Notification.VISIBILITY_PRIVATE)
                        .setContentIntent(open)
                        .setDeleteIntent(dismiss)
                        .setAutoCancel(true).build()
                    manager.notify(notificationId, notification)
                    recordEvent(
                        app, entry, state = STATE_PUBLISHED_UNCONFIRMED, reason = "published",
                        notificationId = notificationId, eventId = publishedEventId,
                        note = "通知已发布，不等于已读、已完成或已确认"
                    )
                } catch (_: SecurityException) {
                    recordEvent(
                        app, entry, state = STATE_UNDELIVERED, reason = "security_exception",
                        notificationId = notificationId, eventId = publishedEventId,
                        note = "系统拒绝发布通知（权限被撤销），提醒未送达"
                    )
                } catch (_: Exception) {
                    recordEvent(
                        app, entry, state = STATE_UNDELIVERED, reason = "notify_failed",
                        notificationId = notificationId, eventId = publishedEventId,
                        note = "通知发布失败，提醒未送达"
                    )
                }
            }

            // 2) 超过宽限的过期提醒：补发一条摘要，绝不静默丢弃；每项同时记未送达。
            if (missed.isNotEmpty()) {
                val lines = ArrayList<String>()
                val names = ArrayList<String>()
                for (entry in missed) {
                    val at = entry.optLong("at", 0L)
                    val title = entry.optString("title", "提醒")
                    lines.add("${formatDateTime(at)} $title")
                    names.add(title)
                    recordEvent(
                        app, entry, state = STATE_UNDELIVERED, reason = "expired_before_delivery",
                        notificationId = entry.optString("key", "").hashCode(),
                        note = "超过一小时补发时限，未单独发布，已计入补发摘要"
                    )
                }
                val summaryTitle = "有 ${missed.size} 项提醒未送达"
                val preview = lines.take(5).joinToString("；") + if (lines.size > 5) " 等" else ""
                val summaryText = "已过期：$preview。点开查看，并到 LifeOS 确认是否已完成。"
                try {
                    val builder = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(app, CHANNEL)
                    else Notification.Builder(app)
                    val notification = builder.setSmallIcon(android.R.drawable.ic_dialog_info)
                        .setContentTitle(summaryTitle)
                        .setContentText(summaryText)
                        .setStyle(Notification.BigTextStyle().bigText(summaryText))
                        .setVisibility(Notification.VISIBILITY_PRIVATE)
                        .setContentIntent(open)
                        .setAutoCancel(true)
                        .build()
                    manager.notify(MISSED_NOTIFICATION_ID, notification)
                    recordEvent(
                        app,
                        JSONObject().put("key", SUMMARY_KEY).put("at", now).put("title", summaryTitle).put("body", summaryText),
                        state = STATE_PUBLISHED_UNCONFIRMED, reason = "missed_summary_published",
                        notificationId = MISSED_NOTIFICATION_ID,
                        note = "补发摘要已发布：包含 ${missed.size} 项未送达提醒，不等于已读或已完成"
                    )
                } catch (_: Exception) {
                    // 摘要也发不出去时，未送达记录已在上面逐项写入，App 下次打开仍可提示补看。
                }
            } else {
                // 没有过期项时清掉旧的补发摘要，避免用户看到过时提示。
                try {
                    manager.cancel(MISSED_NOTIFICATION_ID)
                } catch (_: Exception) {
                }
            }
        }

        /**
         * 预约专注计时结束闹钟。返回是否成功交给 AlarmManager。
         * 只使用 setAndAllowWhileIdle（非精确）：AndroidManifest 未声明 SCHEDULE_EXACT_ALARM / USE_EXACT_ALARM，
         * 精确闹钟在 API 31+ 会抛 SecurityException；非精确可能比 atMillis 晚几分钟送达。
         */
        fun scheduleFocus(context: Context, atMillis: Long, title: String, body: String): Boolean {
            val app = context.applicationContext
            if (atMillis <= System.currentTimeMillis()) return false
            return try {
                val alarms = app.getSystemService(AlarmManager::class.java)
                val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
                val intent = Intent(app, ReminderReceiver::class.java).apply {
                    action = ACTION_FOCUS
                    putExtra(EXTRA_FOCUS_TITLE, title)
                    putExtra(EXTRA_FOCUS_BODY, body)
                }
                val pending = PendingIntent.getBroadcast(app, REQUEST_CODE_FOCUS, intent, flags)
                alarms.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, atMillis, pending)
                true
            } catch (_: Exception) {
                false
            }
        }

        /** 取消专注计时闹钟并清掉可能还挂着的「专注结束」通知。 */
        fun cancelFocus(context: Context) {
            val app = context.applicationContext
            try {
                val alarms = app.getSystemService(AlarmManager::class.java)
                val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
                val intent = Intent(app, ReminderReceiver::class.java).apply { action = ACTION_FOCUS }
                val pending = PendingIntent.getBroadcast(app, REQUEST_CODE_FOCUS, intent, flags)
                alarms.cancel(pending)
                pending.cancel()
            } catch (_: Exception) {
            }
            try {
                app.getSystemService(NotificationManager::class.java).cancel(FOCUS_NOTIFICATION_ID)
            } catch (_: Exception) {
            }
        }

        /** 到点：发「专注结束」通知，点击打开 App。不写提醒审计事件，也不触发每日提醒重排。 */
        private fun showFocusAlarm(context: Context, intent: Intent) {
            val app = context.applicationContext
            val title = intent.getStringExtra(EXTRA_FOCUS_TITLE).orEmpty().ifBlank { "专注结束" }
            val body = intent.getStringExtra(EXTRA_FOCUS_BODY).orEmpty()
            try {
                val manager = app.getSystemService(NotificationManager::class.java)
                if (Build.VERSION.SDK_INT >= 26) {
                    manager.createNotificationChannel(
                        NotificationChannel(FOCUS_CHANNEL, "专注计时", NotificationManager.IMPORTANCE_DEFAULT)
                    )
                }
                val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
                val open = PendingIntent.getActivity(
                    app,
                    REQUEST_CODE_OPEN,
                    Intent(app, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP),
                    flags
                )
                val builder = if (Build.VERSION.SDK_INT >= 26) {
                    Notification.Builder(app, FOCUS_CHANNEL)
                } else {
                    Notification.Builder(app)
                }
                builder.setSmallIcon(android.R.drawable.ic_dialog_info)
                    .setContentTitle(title)
                    .setContentText(body)
                    .setStyle(Notification.BigTextStyle().bigText(body))
                    .setVisibility(Notification.VISIBILITY_PRIVATE)
                    .setContentIntent(open)
                    .setAutoCancel(true)
                manager.notify(FOCUS_NOTIFICATION_ID, builder.build())
            } catch (_: Exception) {
            }
        }

        private const val STATE_PUBLISHED_UNCONFIRMED = "published_unconfirmed"
        private const val STATE_DISMISSED_UNCONFIRMED = "dismissed_unconfirmed"
        private const val STATE_UNDELIVERED = "undelivered"

        private fun eventId(notificationId: Int, at: Long, key: String): String =
            "$STATE_PUBLISHED_UNCONFIRMED|$notificationId|$at|$key"

        private fun formatDateTime(epochMillis: Long): String =
            SimpleDateFormat("MM-dd HH:mm", Locale.getDefault()).format(Date(epochMillis))

        /** 用户划掉或点开通知：只说明通知消失/被看见，仍不写已读或已完成。 */
        private fun recordDismissed(context: Context, intent: Intent) {
            val notificationId = intent.getIntExtra(EXTRA_NOTIFICATION_ID, 0)
            val key = intent.getStringExtra(EXTRA_ENTRY_KEY).orEmpty()
            val parentEventId = intent.getStringExtra(EXTRA_EVENT_ID).orEmpty()
            val event = JSONObject().apply {
                put("event_id", "$STATE_DISMISSED_UNCONFIRMED|$parentEventId")
                put("parent_event_id", parentEventId)
                put("key", key)
                put("notification_id", notificationId)
                put("state", STATE_DISMISSED_UNCONFIRMED)
                put("reason", "user_dismissed_or_opened")
                put("note", "通知已划掉或被点开，不等于已读、已完成或已确认")
                put("recorded_at", System.currentTimeMillis())
                put("read", false)
                put("confirmed", false)
            }
            appendEvent(context, event)
        }

        private fun recordEvent(
            context: Context,
            entry: JSONObject,
            state: String,
            reason: String,
            notificationId: Int?,
            eventId: String? = null,
            note: String = "",
        ) {
            val key = entry.optString("key", "")
            val at = entry.optLong("at", 0L)
            val id = eventId ?: eventId(notificationId ?: 0, at, key)
            val event = JSONObject().apply {
                put("event_id", id)
                put("key", key)
                put("title", entry.optString("title", ""))
                put("scheduled_at", at)
                put("scheduled_at_iso", isoUtc(at))
                put("state", state)
                put("reason", reason)
                put("note", note)
                put("recorded_at", System.currentTimeMillis())
                put("notification_id", notificationId ?: JSONObject.NULL)
                put("read", false)
                put("confirmed", false)
            }
            appendEvent(context, event)
        }

        private fun appendEvent(context: Context, event: JSONObject) {
            val prefs = context.getSharedPreferences(EVENTS_PREFS_NAME, Context.MODE_PRIVATE)
            val arr = try {
                JSONArray(prefs.getString(KEY_EVENTS, "[]"))
            } catch (_: Exception) {
                JSONArray()
            }
            val id = event.optString("event_id")
            for (i in 0 until arr.length()) {
                if (arr.optJSONObject(i)?.optString("event_id") == id) return
            }
            while (arr.length() >= MAX_EVENTS) arr.remove(0)
            arr.put(event)
            prefs.edit().putString(KEY_EVENTS, arr.toString()).apply()
        }

        private fun isoUtc(epochMillis: Long): String {
            val fmt = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US)
            fmt.timeZone = java.util.TimeZone.getTimeZone("UTC")
            return fmt.format(Date(epochMillis))
        }
    }
}
