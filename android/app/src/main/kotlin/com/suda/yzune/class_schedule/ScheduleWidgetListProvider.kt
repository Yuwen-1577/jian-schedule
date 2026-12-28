package com.suda.yzune.class_schedule

import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.Context
import android.content.Intent

class ScheduleWidgetListProvider : AppWidgetProvider() {

    override fun onReceive(context: Context, intent: Intent) {
        super.onReceive(context, intent)
        if (intent.action != AppWidgetManager.ACTION_APPWIDGET_UPDATE) {
            WidgetHelper.handleOnReceive(context, intent, ScheduleWidgetListProvider::class.java)
        }
    }

    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray
    ) {
        runCatching {
            val courses = WidgetHelper.getTodayCourses(context)
            for (appWidgetId in appWidgetIds) {
                WidgetHelper.updateListView(context, appWidgetManager, appWidgetId, courses)
            }
            WidgetHelper.scheduleMidnightRefresh(context)
        }.onFailure { e ->
            android.util.Log.w("ScheduleWidgetList", "onUpdate failed", e)
        }
    }

    override fun onDisabled(context: Context) {
        super.onDisabled(context)
        WidgetHelper.scheduleMidnightRefresh(context)
    }
}
