package com.quickscreen.tv.update

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.quickscreen.tv.BuildConfig
import com.quickscreen.tv.service.QuickScreenForegroundService
import com.quickscreen.tv.web.TvPackage
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

class TvUpdates(private val service: QuickScreenForegroundService) {
    private val prefs = service.getSharedPreferences("software-updates", Context.MODE_PRIVATE)
    private val directory = File(service.filesDir, "updates/online")
    private val current = BuildConfig.VERSION_NAME.removeSuffix("-debug")
    var automatic by mutableStateOf(prefs.getBoolean("check", !BuildConfig.DEBUG))
        private set
    var download by mutableStateOf(prefs.getBoolean("download", false))
        private set
    var note by mutableStateOf("当前版本 v$current")
        private set
    private var available by mutableStateOf<TvPackage?>(null)
    private var working = false
    private var refreshPending = prefs.getBoolean("pending", false)
    private var ready by mutableStateOf(false)
    val action: String? get() = available?.let { (if (ready) "安装" else "下载并安装") + " v" + it.version }

    private fun idle(): Boolean = service.coordinator.state.value.run { appInForeground && !isBusy }

    fun configure(check: Boolean, prefetch: Boolean) {
        automatic = check
        download = check && prefetch
        prefs.edit().putBoolean("check", automatic).putBoolean("download", download).putLong("next", 0).apply()
    }

    suspend fun check(manual: Boolean, toast: (String) -> Unit) {
        val remaining = prefs.getLong("next", 0) - System.currentTimeMillis()
        if (working || (!manual && (!automatic || (!refreshPending && remaining in 1..86400000L)))) return
        if (!idle()) {
            if (manual) toast("请在投屏结束后检查更新")
            return
        }
        working = true
        refreshPending = false
        note = "正在检查更新…"
        var retry = 3600000L
        try {
            val item = TvPackage.latest()
            available = item.takeIf { it.newerThan(current) }
            ready = false
            note = if (available == null) "已是最新版本 v$current" else "发现 v${item.version}，请在电视设置中安装"
            if (available != null && automatic && download && idle()) {
                prepare(item)
            }
            retry = 86400000L
            if (idle() && (manual || available != null)) toast(note)
        } catch (e: CancellationException) {
            retry = 0
            note = "已暂停，空闲时再检查"
            throw e
        } catch (_: Exception) {
            note = "无法获取或验证更新，请稍后重试"
            if (manual && idle()) toast(note)
        } finally {
            prefs.edit().putBoolean("pending", available != null)
                .putLong("next", System.currentTimeMillis() + retry).apply()
            working = false
        }
    }

    private suspend fun prepare(item: TvPackage): File {
        note = "正在下载并校验 v${item.version}…"
        val apk = item.download(directory)
        withContext(Dispatchers.IO) {
            val info = service.packageManager.getPackageArchiveInfo(apk.path, 0)
            require(info?.packageName == service.packageName && info.versionName == item.version)
            require(service.apkUpdateValidator.validate(apk.toPath()).isValid)
        }
        ready = true
        note = "v${item.version} 已下载，请在电视设置中确认安装"
        return apk
    }

    suspend fun install(toast: (String) -> Unit) {
        val item = available ?: return
        if (working) return
        if (!idle()) return toast("请在投屏结束后安装")
        working = true
        try {
            val apk = prepare(item)
            if (!idle()) return
            if (Build.VERSION.SDK_INT >= 26 && !service.packageManager.canRequestPackageInstalls()) {
                note = "请允许 QuickScreen 安装应用，返回后再次选择安装"
                toast(note)
                service.startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:" + service.packageName)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            } else {
                ApkInstaller(service).launchSystemInstaller(apk.toPath())
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            note = "无法安装，请检查网络、安装权限及应用签名"
            if (idle()) toast(note)
        } finally { working = false }
    }
}
