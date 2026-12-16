package com.quickscreen.tv.update

import android.content.Context
import android.content.Intent
import androidx.core.content.FileProvider
import java.nio.file.Path

class ApkInstaller(private val context: Context) {
    fun launchSystemInstaller(apkPath: Path) {
        val uri = FileProvider.getUriForFile(
            context,
            "${context.packageName}.fileprovider",
            apkPath.toFile(),
        )
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(intent)
    }
}
