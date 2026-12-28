package com.suda.yzune.class_schedule

import android.app.AlarmManager
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.util.TypedValue
import android.view.View
import android.widget.RemoteViews
import es.antonborri.home_widget.HomeWidgetPlugin
import org.json.JSONArray
import org.json.JSONObject
import java.time.DayOfWeek
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeParseException
import java.time.temporal.ChronoUnit
import java.time.temporal.TemporalAdjusters
import java.util.Calendar

object WidgetHelper {

    const val KEY_ALL_COURSES = "allCourses"
    const val KEY_TODAY_COURSES = "todayCourses"
    const val KEY_WEEK_START_DATE = "semesterStartDate"
    const val PREF_NAME = "HomeWidgetPreferences"
    const val ACTION_MIDNIGHT_REFRESH =
        "com.suda.yzune.class_schedule.ACTION_WIDGET_MIDNIGHT_REFRESH"

    private const val MAX_LIST_ITEMS = 5
    private const val MIDNIGHT_ALARM_REQ_CODE = 20260401

    private val WIDGET_REFRESH_ACTIONS = setOf(
        AppWidgetManager.ACTION_APPWIDGET_UPDATE,
        ACTION_MIDNIGHT_REFRESH,
        Intent.ACTION_DATE_CHANGED,
        Intent.ACTION_TIME_CHANGED,
        Intent.ACTION_TIMEZONE_CHANGED,
        Intent.ACTION_BOOT_COMPLETED,
        Intent.ACTION_MY_PACKAGE_REPLACED,
    )

    /// 公共 onReceive 处理，覆盖小组件更新、显式午夜定时刷新及跨天/时区/开机广播（AND-04）
    fun handleOnReceive(context: Context, intent: Intent, clazz: Class<*>) {
        if (intent.action in WIDGET_REFRESH_ACTIONS) {
            if (intent.action == ACTION_MIDNIGHT_REFRESH) {
                // 午夜显式闹钟统一刷新全部三种小组件并重新排程次日午夜闹钟
                updateAllWidgets(context)
                scheduleMidnightRefresh(context)
                return
            }
            runCatching {
                val mgr = AppWidgetManager.getInstance(context)
                val ids = mgr.getAppWidgetIds(ComponentName(context, clazz))
                if (ids.isNotEmpty()) {
                    when (clazz) {
                        ScheduleWidgetListProvider::class.java -> {
                            val todayCourses = getTodayCourses(context)
                            ids.forEach { updateListView(context, mgr, it, todayCourses) }
                        }
                        ScheduleWidgetCompactProvider::class.java -> {
                            val todayCourses = getTodayCourses(context)
                            ids.forEach { updateCompactView(context, mgr, it, todayCourses) }
                        }
                        ScheduleWidgetWeekProvider::class.java -> {
                            val weekCourses = getAllCoursesForCurrentWeek(context)
                            ids.forEach { updateWeekView(context, mgr, it, weekCourses) }
                        }
                    }
                }
                scheduleMidnightRefresh(context)
            }.onFailure { e ->
                android.util.Log.w("WidgetHelper", "Widget refresh failed for ${clazz.simpleName}", e)
            }
        }
    }

    /// 安排次日 00:01 显式广播刷新，绕过 Android 8+ 隐式 DATE_CHANGED 广播限制（AND-04）
    fun scheduleMidnightRefresh(context: Context) {
        runCatching {
            val mgr = AppWidgetManager.getInstance(context)
            val hasAnyWidget = listOf(
                ScheduleWidgetListProvider::class.java,
                ScheduleWidgetCompactProvider::class.java,
                ScheduleWidgetWeekProvider::class.java,
            ).any { mgr.getAppWidgetIds(ComponentName(context, it)).isNotEmpty() }

            val alarmManager =
                context.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
            val intent = Intent(context, ScheduleWidgetListProvider::class.java).apply {
                action = ACTION_MIDNIGHT_REFRESH
            }
            val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            val pending = PendingIntent.getBroadcast(
                context,
                MIDNIGHT_ALARM_REQ_CODE,
                intent,
                flags,
            )
            if (!hasAnyWidget) {
                alarmManager.cancel(pending)
                return
            }
            val nextMidnightMillis = LocalDate.now()
                .plusDays(1)
                .atTime(0, 1)
                .atZone(ZoneId.systemDefault())
                .toInstant()
                .toEpochMilli()
            alarmManager.setAndAllowWhileIdle(
                AlarmManager.RTC,
                nextMidnightMillis,
                pending,
            )
        }.onFailure { e ->
            android.util.Log.w("WidgetHelper", "scheduleMidnightRefresh failed", e)
        }
    }

    private fun resolveColor(context: Context, resId: Int): Int {
        return context.getColor(resId)
    }

    private fun createLaunchPendingIntent(context: Context): PendingIntent {
        val launchIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        return PendingIntent.getActivity(
            context,
            0,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    fun dpToPx(context: Context, dp: Float): Int {
        return TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP, dp, context.resources.displayMetrics
        ).toInt()
    }

    fun luminance(argb: Int): Double {
        val r = Color.red(argb) / 255.0
        val g = Color.green(argb) / 255.0
        val b = Color.blue(argb) / 255.0
        return 0.299 * r + 0.587 * g + 0.114 * b
    }

    fun isColorDark(argb: Int): Boolean = luminance(argb) < 0.5

    fun toArgbHex(colorValue: Int): String {
        return String.format("#%08X", colorValue)
    }

    fun getTodayDayOfWeek(): Int {
        return when (Calendar.getInstance().get(Calendar.DAY_OF_WEEK)) {
            Calendar.MONDAY -> 1
            Calendar.TUESDAY -> 2
            Calendar.WEDNESDAY -> 3
            Calendar.THURSDAY -> 4
            Calendar.FRIDAY -> 5
            Calendar.SATURDAY -> 6
            Calendar.SUNDAY -> 7
            else -> 1
        }
    }

    fun getCurrentTeachingWeek(context: Context): Int? {
        val prefs = context.getSharedPreferences(PREF_NAME, Context.MODE_PRIVATE)
        val weekStartStr = prefs.getString(KEY_WEEK_START_DATE, null)
            ?: return null
        return try {
            // AND-02：统一回落到当周周一，与 Dart normalizeSemesterStart 保持完全一致
            val parsed = LocalDate.parse(weekStartStr)
            val startDate = parsed.with(TemporalAdjusters.previousOrSame(DayOfWeek.MONDAY))
            val diffDays = ChronoUnit.DAYS.between(startDate, LocalDate.now())
            if (diffDays < 0) return null
            val week = diffDays / 7 + 1
            week.toInt().takeIf { it in 1..52 }
        } catch (e: DateTimeParseException) {
            android.util.Log.w("WidgetHelper", "Failed to parse semester start date", e)
            null
        }
    }

    fun updateAllWidgets(context: Context) {
        val widgetClasses = listOf(
            ScheduleWidgetListProvider::class.java,
            ScheduleWidgetCompactProvider::class.java,
            ScheduleWidgetWeekProvider::class.java,
        )
        for (clazz in widgetClasses) {
            val intent = Intent(context, clazz).apply {
                action = AppWidgetManager.ACTION_APPWIDGET_UPDATE
            }
            val ids = AppWidgetManager.getInstance(context)
                .getAppWidgetIds(ComponentName(context, clazz))
            if (ids.isNotEmpty()) {
                intent.putExtra(AppWidgetManager.EXTRA_APPWIDGET_IDS, ids)
                context.sendBroadcast(intent)
            }
        }
        scheduleMidnightRefresh(context)
    }

    fun getTodayCourses(context: Context): List<Course> {
        val currentWeek = getCurrentTeachingWeek(context) ?: return emptyList()
        val todayDay = getTodayDayOfWeek()
        return parseStoredCourses(context).filter { course ->
            course.day == todayDay && isActiveInWeek(course, currentWeek)
        }
    }

    /// 获取当前教学周所有课程（不过滤星期几），用于周视图
    fun getAllCoursesForCurrentWeek(context: Context): List<Course> {
        val currentWeek = getCurrentTeachingWeek(context) ?: return emptyList()
        return parseStoredCourses(context).filter { course ->
            isActiveInWeek(course, currentWeek)
        }
    }

    private fun getCoursesJson(context: Context): String? {
        val widgetPrefs = HomeWidgetPlugin.getData(context)
        val allCoursesJson = widgetPrefs.getString(KEY_ALL_COURSES, null)
        if (!allCoursesJson.isNullOrBlank()) return allCoursesJson
        return widgetPrefs.getString(KEY_TODAY_COURSES, null)
    }

    private fun parseStoredCourses(context: Context): List<Course> {
        val coursesJson = getCoursesJson(context) ?: return emptyList()
        val courses = mutableListOf<Course>()

        try {
            val arr = JSONArray(coursesJson)
            for (i in 0 until arr.length()) {
                try {
                    val o = arr.getJSONObject(i)
                    val startWeek = o.optInt("startWeek", 1)
                    val endWeek = o.optInt("endWeek", 20)
                    val weekType = o.optInt("weekType", 0)

                    courses.add(
                        Course(
                            id = o.optInt("id", 0),
                            name = o.optString("name", ""),
                            room = o.optString("room", ""),
                            teacher = o.optString("teacher", ""),
                            day = o.optInt("day", 0),
                            startPeriod = o.optInt("startPeriod", 1),
                            duration = o.optInt("duration", 2),
                            activeWeeks = if (o.has("activeWeeks")) parseActiveWeeks(o) else null,
                            startWeek = startWeek,
                            endWeek = endWeek,
                            weekType = weekType,
                            colorValue = o.optInt("colorValue", 0xFF8A4A35.toInt()),
                            startTime = o.optString("startTime", ""),
                            endTime = o.optString("endTime", "")
                        )
                    )
                } catch (itemError: Exception) {
                    android.util.Log.w("WidgetHelper", "Skipping malformed course JSON at index $i", itemError)
                }
            }
        } catch (e: Exception) {
            android.util.Log.w("WidgetHelper", "Failed to parse courses JSON", e)
        }

        return courses
    }

    private fun parseActiveWeeks(o: JSONObject): List<Int> {
        val arr = o.optJSONArray("activeWeeks") ?: return emptyList()
        val weeks = mutableListOf<Int>()
        for (i in 0 until arr.length()) {
            val week = arr.optInt(i, -1)
            if (week > 0) weeks.add(week)
        }
        return weeks
    }

    private fun isActiveInWeek(course: Course, currentWeek: Int): Boolean {
        if (course.activeWeeks != null) {
            return course.activeWeeks.contains(currentWeek)
        }

        if (currentWeek < course.startWeek || currentWeek > course.endWeek) return false
        if (course.weekType == 1 && (currentWeek % 2 == 0)) return false
        if (course.weekType == 2 && (currentWeek % 2 == 1)) return false
        return true
    }

    fun updateListView(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetId: Int,
        courses: List<Course>
    ) {
        val views = RemoteViews(context.packageName, R.layout.schedule_widget_list)
        views.setOnClickPendingIntent(R.id.widget_list_root, createLaunchPendingIntent(context))

        val dayLabels = arrayOf("一", "二", "三", "四", "五", "六", "日")
        val todayLabel = "周${dayLabels[(getTodayDayOfWeek() - 1).coerceIn(0, 6)]}"
        val week = getCurrentTeachingWeek(context)
        val subtitle = if (week != null) "第 $week 周 · $todayLabel" else todayLabel
        views.setTextViewText(R.id.widget_list_subtitle, subtitle)

        if (courses.isEmpty()) {
            views.setViewVisibility(R.id.widget_course_list, View.GONE)
            views.setViewVisibility(R.id.widget_more_hint, View.GONE)
            views.setViewVisibility(R.id.widget_empty, View.VISIBLE)
        } else {
            views.setViewVisibility(R.id.widget_course_list, View.VISIBLE)
            views.setViewVisibility(R.id.widget_empty, View.GONE)
            views.removeAllViews(R.id.widget_course_list)

            val sorted = courses.sortedBy { it.startPeriod }
            val visible = sorted.take(MAX_LIST_ITEMS)
            for (course in visible) {
                val item = RemoteViews(context.packageName, R.layout.schedule_widget_list_item)
                item.setInt(
                    R.id.item_color_bar,
                    "setColorFilter",
                    Color.parseColor(toArgbHex(course.colorValue))
                )
                item.setTextViewText(R.id.item_course_name, course.name)
                val timeText = if (course.startTime.isNotEmpty() && course.endTime.isNotEmpty()) {
                    "${course.startTime} - ${course.endTime}"
                } else {
                    formatFallbackTimeRange(course.startPeriod, course.duration)
                }
                item.setTextViewText(R.id.item_course_time, timeText)
                val room = if (course.room.isNotBlank()) "· ${course.room}" else ""
                item.setTextViewText(R.id.item_course_room, room)
                views.addView(R.id.widget_course_list, item)
            }

            val remaining = sorted.size - visible.size
            if (remaining > 0) {
                views.setViewVisibility(R.id.widget_more_hint, View.VISIBLE)
                views.setTextViewText(R.id.widget_more_hint, "还有 $remaining 节课 · 点击查看全部")
            } else {
                views.setViewVisibility(R.id.widget_more_hint, View.GONE)
            }
        }

        appWidgetManager.updateAppWidget(appWidgetId, views)
    }

    fun updateCompactView(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetId: Int,
        courses: List<Course>
    ) {
        val views = RemoteViews(context.packageName, R.layout.schedule_widget_compact)
        views.setOnClickPendingIntent(R.id.widget_compact_root, createLaunchPendingIntent(context))

        if (courses.isEmpty()) {
            views.setViewVisibility(R.id.widget_compact_content, View.GONE)
            views.setViewVisibility(R.id.widget_compact_empty, View.VISIBLE)
        } else {
            views.setViewVisibility(R.id.widget_compact_content, View.VISIBLE)
            views.setViewVisibility(R.id.widget_compact_empty, View.GONE)

            val sorted = courses.sortedBy { it.startPeriod }
            val now = Calendar.getInstance()
            val currentMinuteOfDay = now.get(Calendar.HOUR_OF_DAY) * 60 + now.get(Calendar.MINUTE)

            var active: Course? = null
            var activeStartTime = 0
            var activeEndTime = 0
            var next: Course? = null

            for (course in sorted) {
                val courseStart = parseMinutes(course.startTime, periodToMinute(course.startPeriod))
                val courseEnd = parseMinutes(
                    course.endTime,
                    periodToMinute(course.startPeriod + course.duration - 1) + 45
                )
                if (currentMinuteOfDay in courseStart until courseEnd) {
                    active = course
                    activeStartTime = courseStart
                    activeEndTime = courseEnd
                    break
                }
                if (courseStart > currentMinuteOfDay && next == null) {
                    next = course
                }
            }

            val course = active ?: next ?: sorted.last()
            val label = when {
                active != null -> "正在上课"
                next != null -> "下一节课"
                else -> "今日课程已结束"
            }
            views.setInt(
                R.id.widget_compact_color_dot,
                "setColorFilter",
                Color.parseColor(toArgbHex(course.colorValue))
            )
            views.setTextViewText(R.id.widget_compact_label, label)
            views.setTextViewText(R.id.widget_compact_name, course.name)

            val timeText = if (course.startTime.isNotEmpty() && course.endTime.isNotEmpty()) {
                "${course.startTime} - ${course.endTime}"
            } else {
                formatFallbackTimeRange(course.startPeriod, course.duration)
            }
            views.setTextViewText(R.id.widget_compact_time, timeText)

            val room = if (course.room.isNotBlank()) "@${course.room}" else ""
            views.setTextViewText(R.id.widget_compact_room, room)

            if (active != null && activeEndTime > activeStartTime) {
                val elapsed = currentMinuteOfDay - activeStartTime
                val total = activeEndTime - activeStartTime
                val progress = (elapsed * 100 / total).coerceIn(0, 100)
                // 原生水平 ProgressBar，全 API（Android 7–15）均原生支持
                views.setViewVisibility(R.id.widget_compact_progress, View.VISIBLE)
                views.setProgressBar(R.id.widget_compact_progress, 100, progress, false)
                views.setViewVisibility(R.id.widget_compact_progress_text, View.VISIBLE)
                views.setTextViewText(R.id.widget_compact_progress_text, "$progress%")
            } else {
                views.setViewVisibility(R.id.widget_compact_progress, View.GONE)
                views.setViewVisibility(R.id.widget_compact_progress_text, View.GONE)
            }
        }

        appWidgetManager.updateAppWidget(appWidgetId, views)
    }

    fun updateWeekView(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetId: Int,
        courses: List<Course>
    ) {
        val views = RemoteViews(context.packageName, R.layout.schedule_widget_week)
        views.setOnClickPendingIntent(R.id.widget_week_root, createLaunchPendingIntent(context))

        val week = getCurrentTeachingWeek(context)
        views.setTextViewText(
            R.id.widget_week_title,
            if (week != null) "第 $week 周课表" else "本周课表"
        )

        if (courses.isEmpty()) {
            views.setViewVisibility(R.id.widget_week_content, View.GONE)
            views.setViewVisibility(R.id.widget_week_empty, View.VISIBLE)
        } else {
            views.setViewVisibility(R.id.widget_week_content, View.VISIBLE)
            views.setViewVisibility(R.id.widget_week_empty, View.GONE)

            val dayColors = mutableMapOf<Int, MutableList<Int>>()
            for (c in courses.sortedBy { it.startPeriod }) {
                dayColors.getOrPut(c.day) { mutableListOf() }.add(c.colorValue)
            }

            val headerIds = intArrayOf(
                R.id.week_header_mon, R.id.week_header_tue, R.id.week_header_wed,
                R.id.week_header_thu, R.id.week_header_fri, R.id.week_header_sat,
                R.id.week_header_sun
            )
            val cellIds = intArrayOf(
                R.id.week_cell_mon, R.id.week_cell_tue, R.id.week_cell_wed,
                R.id.week_cell_thu, R.id.week_cell_fri, R.id.week_cell_sat,
                R.id.week_cell_sun
            )

            val dayLabels = arrayOf("一", "二", "三", "四", "五", "六", "日")
            val todayDay = getTodayDayOfWeek()
            val accentColor = resolveColor(context, R.color.widget_accent)
            val secondaryTextColor = resolveColor(context, R.color.widget_text_secondary)
            val todayHighlightBg = resolveColor(context, R.color.widget_today_highlight)

            for (dayIndex in 0 until 7) {
                val cellId = cellIds[dayIndex]
                val headerId = headerIds[dayIndex]
                val isToday = dayIndex + 1 == todayDay

                views.setTextColor(headerId, if (isToday) accentColor else secondaryTextColor)
                views.removeAllViews(cellId)
                val colors = dayColors[dayIndex + 1] ?: emptyList()
                val count = colors.size.coerceAtMost(4)

                for (j in 0 until count) {
                    val block = RemoteViews(context.packageName, R.layout.widget_color_block)
                    block.setInt(
                        R.id.color_block_view,
                        "setColorFilter",
                        Color.parseColor(toArgbHex(colors[j]))
                    )
                    views.addView(cellId, block)
                }

                views.setContentDescription(cellId, "周${dayLabels[dayIndex]}，${colors.size}节课")
                views.setInt(
                    cellId,
                    "setBackgroundColor",
                    if (isToday) todayHighlightBg else Color.TRANSPARENT,
                )
            }
        }

        appWidgetManager.updateAppWidget(appWidgetId, views)
    }

    private fun formatFallbackTimeRange(startPeriod: Int, duration: Int): String {
        val startMin = periodToMinute(startPeriod)
        val endPeriod = (startPeriod + duration - 1).coerceAtLeast(startPeriod)
        val endMin = (periodToMinute(endPeriod) + 45).coerceAtMost(23 * 60 + 59)
        return "%02d:%02d - %02d:%02d".format(
            startMin / 60,
            startMin % 60,
            endMin / 60,
            endMin % 60,
        )
    }

    // AND-03：精确对齐 Dart defaultTimeSlots 12 节作息表（杜绝旧公式第 2/3 节重叠与第 12 节错算 13:50）
    private val defaultPeriodStartMinutes = intArrayOf(
        8 * 60,        // 1: 08:00-08:45
        8 * 60 + 55,   // 2: 08:55-09:40
        10 * 60,       // 3: 10:00-10:45
        10 * 60 + 55,  // 4: 10:55-11:40
        14 * 60,       // 5: 14:00-14:45
        14 * 60 + 55,  // 6: 14:55-15:40
        16 * 60,       // 7: 16:00-16:45
        16 * 60 + 55,  // 8: 16:55-17:40
        19 * 60,       // 9: 19:00-19:45
        19 * 60 + 55,  // 10: 19:55-20:40
        20 * 60 + 50,  // 11: 20:50-21:35
        21 * 60 + 45,  // 12: 21:45-22:30
    )

    private fun periodToMinute(period: Int): Int {
        if (period <= 1) return defaultPeriodStartMinutes[0]
        if (period <= defaultPeriodStartMinutes.size) {
            return defaultPeriodStartMinutes[period - 1]
        }
        val extra = (period - defaultPeriodStartMinutes.size) * 55
        return (defaultPeriodStartMinutes.last() + extra).coerceAtMost(23 * 60 + 14)
    }

    /// 解析 "HH:mm" 格式字符串为分钟数，失败时返回 fallback
    private fun parseMinutes(time: String, fallback: Int): Int {
        if (time.isEmpty()) return fallback
        return try {
            val parts = time.split(":")
            parts[0].toInt() * 60 + parts[1].toInt()
        } catch (_: Exception) {
            fallback
        }
    }

    data class Course(
        val id: Int,
        val name: String,
        val room: String,
        val teacher: String,
        val day: Int,
        val startPeriod: Int,
        val duration: Int,
        val activeWeeks: List<Int>?,
        val startWeek: Int,
        val endWeek: Int,
        val weekType: Int,
        val colorValue: Int,
        val startTime: String,
        val endTime: String
    )
}
