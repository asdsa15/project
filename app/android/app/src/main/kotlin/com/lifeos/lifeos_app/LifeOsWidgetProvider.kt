package com.lifeos.lifeos_app

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.graphics.Color
import android.net.Uri
import android.view.View
import android.widget.RemoteViews
import es.antonborri.home_widget.HomeWidgetLaunchIntent

/**
 * LifeOS v2.0 桌面小组件 4×2「LifeOS 今日」。
 *
 * 数据来源：Flutter 侧 `WidgetService` 通过 home_widget 0.11.0 的
 * `HomeWidget.saveWidgetData(key, value)` 写入的 SharedPreferences 文件
 * `HomeWidgetPreferences`（即 HomeWidgetPlugin.PREFERENCES），key 为原始 id，
 * 不带前缀。随后 `HomeWidget.updateWidget(...)` 发出
 * `ACTION_APPWIDGET_UPDATE` 广播触发本 Provider 的 [onUpdate]。
 *
 * 本类不依赖 Glance / 定时任务：updatePeriodMillis=0，只在 Flutter 推送、
 * 系统重绘（桌面重建、包更新等）时按最新快照渲染。
 *
 * 本文件自包含，不需要修改 MainActivity：两个按钮用
 * [HomeWidgetLaunchIntent.getActivity] 启动 MainActivity（action =
 * `es.antonborri.home_widget.action.LAUNCH`，data = `lifeos://add_transaction`
 * 或 `lifeos://universal_scan`），由 home_widget 插件把深链交给 Flutter 的
 * `HomeWidget.widgetClicked` / `HomeWidget.initiallyLaunchedFromHomeWidget()`，
 * Dart 侧 `WidgetService.handleInitialLaunch()` / `launchActions` 负责路由。
 */
class LifeOsWidgetProvider : AppWidgetProvider() {

    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        val prefs = context.getSharedPreferences(PREFERENCES_NAME, Context.MODE_PRIVATE)
        for (appWidgetId in appWidgetIds) {
            appWidgetManager.updateAppWidget(appWidgetId, buildRemoteViews(context, prefs))
        }
    }

    override fun onEnabled(context: Context) {
        // 第一个实例被添加：系统随后会派发 ACTION_APPWIDGET_UPDATE，无需额外初始化。
        super.onEnabled(context)
    }

    override fun onDisabled(context: Context) {
        // 最后一个实例被移除：无定时任务/后台资源需要释放。
        super.onDisabled(context)
    }

    override fun onReceive(context: Context, intent: Intent) {
        // 标准分发：ACTION_APPWIDGET_UPDATE / ENABLED / DISABLED / DELETED 由基类路由到上面的回调。
        super.onReceive(context, intent)
    }

    /**
     * 用当前 SharedPreferences 快照构建一个 4×2 的 RemoteViews。
     * 只读取 `lifeos_widget_*` 这些 key，类型不匹配或缺失时回退到安全默认值。
     */
    private fun buildRemoteViews(context: Context, prefs: SharedPreferences): RemoteViews {
        val views = RemoteViews(context.packageName, R.layout.lifeos_widget_4x2)

        // 两个直达入口始终可点：即使还没有任何快照，也能一键记一笔 / 拍一拍。
        views.setOnClickPendingIntent(
            R.id.widget_action_add,
            launchIntent(context, Uri.parse(DEEP_LINK_ADD_TRANSACTION)),
        )
        views.setOnClickPendingIntent(
            R.id.widget_action_scan,
            launchIntent(context, Uri.parse(DEEP_LINK_UNIVERSAL_SCAN)),
        )

        val hasData = prefs.readBoolean(KEY_HAS_DATA, false)
        val updatedLabel = prefs.readString(KEY_UPDATED_AT_LABEL, "").trim()
        views.setTextViewText(
            R.id.widget_updated,
            updatedLabel.ifEmpty { context.getString(R.string.widget_updated_default) },
        )

        if (!hasData) {
            // 无快照（首次安装尚未同步）：只显示引导文案 + 两个按钮。
            views.setViewVisibility(R.id.widget_schedule_1, View.GONE)
            views.setViewVisibility(R.id.widget_schedule_2, View.GONE)
            views.setViewVisibility(R.id.widget_no_schedule, View.GONE)
            views.setViewVisibility(R.id.widget_budget_block, View.GONE)
            views.setViewVisibility(R.id.widget_reconcile, View.GONE)
            views.setViewVisibility(R.id.widget_empty, View.VISIBLE)
            return views
        }

        views.setViewVisibility(R.id.widget_empty, View.GONE)

        // ── 今日前 2 条安排（时间 + 标题，Dart 侧已截断到 2 条 / 14 runes）──
        val scheduleCount = prefs.readInt(KEY_SCHEDULE_COUNT, 0).coerceIn(0, 2)
        val rowIds = arrayOf(R.id.widget_schedule_1, R.id.widget_schedule_2)
        val timeIds = arrayOf(R.id.widget_schedule_1_time, R.id.widget_schedule_2_time)
        val titleIds = arrayOf(R.id.widget_schedule_1_title, R.id.widget_schedule_2_title)
        val timeKeys = arrayOf(KEY_SCHEDULE_1_TIME, KEY_SCHEDULE_2_TIME)
        val titleKeys = arrayOf(KEY_SCHEDULE_1_TITLE, KEY_SCHEDULE_2_TITLE)
        var scheduleRowsShown = 0
        for (index in 0..1) {
            val title = prefs.readString(titleKeys[index], "").trim()
            if (index < scheduleCount && title.isNotEmpty()) {
                views.setViewVisibility(rowIds[index], View.VISIBLE)
                views.setTextViewText(timeIds[index], prefs.readString(timeKeys[index], "").trim())
                views.setTextViewText(titleIds[index], title)
                scheduleRowsShown++
            } else {
                views.setViewVisibility(rowIds[index], View.GONE)
            }
        }
        views.setViewVisibility(
            R.id.widget_no_schedule,
            if (scheduleRowsShown == 0) View.VISIBLE else View.GONE,
        )

        // ── 本月预算进度（未设预算时整块隐藏）──
        val budgetAvailable = prefs.readBoolean(KEY_BUDGET_AVAILABLE, false)
        if (budgetAvailable) {
            val remainingText = prefs.readString(KEY_BUDGET_REMAINING, "")
            val totalText = prefs.readString(KEY_BUDGET_TOTAL, "")
            val usedPercent = prefs.readInt(KEY_BUDGET_USED_PERCENT, 0).coerceAtLeast(0)
            val overBudget = prefs.readBoolean(KEY_BUDGET_OVER, false)
            val progress = prefs.readInt(KEY_BUDGET_PROGRESS, 0).coerceIn(0, 100)
            val percentLabel = "$usedPercent%"
            views.setViewVisibility(R.id.widget_budget_block, View.VISIBLE)
            views.setTextViewText(
                R.id.widget_budget_summary,
                context.getString(R.string.widget_budget_summary, remainingText, totalText),
            )
            views.setTextViewText(
                R.id.widget_budget_percent,
                if (overBudget) {
                    context.getString(R.string.widget_budget_over, percentLabel)
                } else {
                    context.getString(R.string.widget_budget_percent, percentLabel)
                },
            )
            views.setProgressBar(R.id.widget_budget_bar, 100, progress, false)
            // TextView.setTextColor(int) 是 @RemotableViewMethod，可用 setInt 反射调用。
            // 颜色直接取 DS2.0 tokens（与 widget_colors.xml 一致）：不引入额外 androidx 编译依赖。
            views.setInt(
                R.id.widget_budget_percent,
                "setTextColor",
                Color.parseColor(if (overBudget) COLOR_DANGER else COLOR_PRIMARY),
            )
        } else {
            views.setViewVisibility(R.id.widget_budget_block, View.GONE)
        }

        // ── 待核对角标：N>0 陶土色胶囊；0 显示「已清」鼠尾草绿胶囊 ──
        val badge = prefs.readInt(KEY_RECONCILE_BADGE, 0).coerceAtLeast(0)
        val badgeText = prefs.readString(KEY_RECONCILE_TEXT, "").trim().ifEmpty {
            if (badge > 0) {
                context.getString(R.string.widget_reconcile_pending, badge)
            } else {
                context.getString(R.string.widget_reconcile_clear)
            }
        }
        views.setViewVisibility(R.id.widget_reconcile, View.VISIBLE)
        views.setTextViewText(R.id.widget_reconcile, badgeText)
        views.setInt(
            R.id.widget_reconcile,
            "setBackgroundResource",
            if (badge > 0) R.drawable.widget_pill_primary else R.drawable.widget_pill_clear,
        )
        // v2.0：点击待核对角标直达今日待核对页（lifeos://pending_review）。
        views.setOnClickPendingIntent(
            R.id.widget_reconcile,
            launchIntent(context, Uri.parse(DEEP_LINK_PENDING_REVIEW)),
        )

        return views
    }

    /**
     * 直达 MainActivity 的 PendingIntent。action/data 由 home_widget 的
     * [HomeWidgetLaunchIntent.getActivity] 统一设置（含 immutable / 后台启动兼容处理）；
     * 两个按钮 data 不同 → PendingIntent 身份不同，不会互相覆盖 extras。
     */
    private fun launchIntent(context: Context, uri: Uri): PendingIntent =
        HomeWidgetLaunchIntent.getActivity(context, MainActivity::class.java, uri)

    companion object {
        /** home_widget 0.11.0 HomeWidgetPlugin.PREFERENCES 的常量值。 */
        private const val PREFERENCES_NAME = "HomeWidgetPreferences"

        /** 深链：与 Dart 侧 WidgetDeepLinks 保持一致。 */
        const val DEEP_LINK_ADD_TRANSACTION = "lifeos://add_transaction"
        const val DEEP_LINK_UNIVERSAL_SCAN = "lifeos://universal_scan"
        const val DEEP_LINK_PENDING_REVIEW = "lifeos://pending_review"

        /** 快照 key：与 Dart 侧 WidgetKeys 保持一致（home_widget 用原始 id 作为 key）。 */
        private const val KEY_HAS_DATA = "lifeos_widget_has_data"
        private const val KEY_SCHEDULE_COUNT = "lifeos_widget_schedule_count"
        private const val KEY_SCHEDULE_1_TIME = "lifeos_widget_schedule_1_time"
        private const val KEY_SCHEDULE_1_TITLE = "lifeos_widget_schedule_1_title"
        private const val KEY_SCHEDULE_2_TIME = "lifeos_widget_schedule_2_time"
        private const val KEY_SCHEDULE_2_TITLE = "lifeos_widget_schedule_2_title"
        private const val KEY_BUDGET_AVAILABLE = "lifeos_widget_budget_available"
        private const val KEY_BUDGET_REMAINING = "lifeos_widget_budget_remaining"
        private const val KEY_BUDGET_TOTAL = "lifeos_widget_budget_total"
        private const val KEY_BUDGET_PROGRESS = "lifeos_widget_budget_progress"
        private const val KEY_BUDGET_USED_PERCENT = "lifeos_widget_budget_used_percent"
        private const val KEY_BUDGET_OVER = "lifeos_widget_budget_over"
        private const val KEY_RECONCILE_BADGE = "lifeos_widget_reconcile_badge"
        private const val KEY_RECONCILE_TEXT = "lifeos_widget_reconcile_text"
        private const val KEY_UPDATED_AT_LABEL = "lifeos_widget_updated_at_label"

        /** 与 res/values/widget_colors.xml 的 widget_primary / widget_danger 同值。 */
        private const val COLOR_PRIMARY = "#B8623F"
        private const val COLOR_DANGER = "#C25B52"
    }
}

// ───────────────────────── 类型安全的 SharedPreferences 读取 ─────────────────────────
// home_widget 保存 String / Boolean / Int 时类型与 Dart 值一致；这里对旧版本或手工写入
// 造成的类型漂移做容错（SharedPreferences.getBoolean 类型不符会抛 ClassCastException）。

private fun SharedPreferences.readString(key: String, defaultValue: String): String {
    val value = all[key] ?: return defaultValue
    return if (value is String) value else value.toString()
}

private fun SharedPreferences.readBoolean(key: String, defaultValue: Boolean): Boolean {
    return when (val value = all[key]) {
        is Boolean -> value
        is String -> value.equals("true", ignoreCase = true) || value.trim() == "1"
        is Number -> value.toInt() != 0
        else -> defaultValue
    }
}

private fun SharedPreferences.readInt(key: String, defaultValue: Int): Int {
    return when (val value = all[key]) {
        is Int -> value
        is Number -> value.toInt()
        is String -> {
            val trimmed = value.trim()
            trimmed.toIntOrNull() ?: trimmed.toDoubleOrNull()?.toInt() ?: defaultValue
        }
        is Boolean -> if (value) 1 else 0
        else -> defaultValue
    }
}
