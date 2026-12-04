package com.yingbox.yingbox_core.download

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/**
 * 下载设置（仅 Wi-Fi / 下载通知 / 并发数）：
 * - prefs 持久化 + StateFlow 供 UI 实时渲染（改动即生效）
 * - 并发数默认 1、上限 2（⑦ 阶段约束）
 */
object YbDownloadSettings {

    private const val PREFS = "yb_downloads"
    private const val KEY_ONLY_WIFI = "only_wifi"
    private const val KEY_NOTIFICATIONS = "notifications_enabled"
    private const val KEY_CONCURRENCY = "concurrency"

    private val _onlyWifi = MutableStateFlow(false)
    val onlyWifi: StateFlow<Boolean> = _onlyWifi

    private val _notificationsEnabled = MutableStateFlow(true)
    val notificationsEnabled: StateFlow<Boolean> = _notificationsEnabled

    private val _concurrency = MutableStateFlow(1)
    val concurrency: StateFlow<Int> = _concurrency

    private var initialized = false

    /** 进程内初始化一次（YbApp / Manager 首次触达时调用） */
    fun init(context: Context) = synchronized(this) {
        if (!initialized) {
            val prefs = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            _onlyWifi.value = prefs.getBoolean(KEY_ONLY_WIFI, false)
            _notificationsEnabled.value = prefs.getBoolean(KEY_NOTIFICATIONS, true)
            _concurrency.value = prefs.getInt(KEY_CONCURRENCY, 1).coerceIn(1, 2)
            initialized = true
        }
    }

    fun setOnlyWifi(context: Context, value: Boolean) {
        init(context)
        _onlyWifi.value = value
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putBoolean(KEY_ONLY_WIFI, value).apply()
    }

    fun setNotificationsEnabled(context: Context, value: Boolean) {
        init(context)
        _notificationsEnabled.value = value
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putBoolean(KEY_NOTIFICATIONS, value).apply()
    }

    fun setConcurrency(context: Context, value: Int) {
        init(context)
        val v = value.coerceIn(1, 2)
        _concurrency.value = v
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putInt(KEY_CONCURRENCY, v).apply()
    }

    /**
     * 当前网络是否免流量（Wi-Fi/以太网等非计费网络）。
     * 无活动网络或未验证连通性返回 false（视为不满足下载条件）。
     */
    fun isUnmetered(context: Context): Boolean {
        val cm = context.getSystemService(ConnectivityManager::class.java)
        val network = cm.activeNetwork ?: return false
        val caps = cm.getNetworkCapabilities(network) ?: return false
        return caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) &&
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
    }
}
