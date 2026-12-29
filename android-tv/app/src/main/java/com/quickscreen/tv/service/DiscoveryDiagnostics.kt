package com.quickscreen.tv.service

import com.quickscreen.tv.web.DiscoveryStatus

internal fun DiscoveryStatus.hudLine(): String {
    val address = when (addresses) {
        "dual" -> "IPv4+IPv6"
        "ipv4" -> if (fallback) "IPv4 降级" else "IPv4"
        else -> "待广播"
    }
    val check = if (busy) "自检暂停" else when (local) {
        "ok" -> "本机通过"
        "partial" -> "本机未完整解析"
        "missing" -> "本机异常"
        else -> "本机待测"
    }
    val rx = when (reception) {
        "recent" -> "外部已收"
        "silent" -> "外部无回应"
        "probing" -> "外部探测中"
        else -> "外部未确认"
    }
    val age = lastPeerSeconds?.let { " ${it}s前" }.orEmpty()
    val path = if (backend == "system") "系统广播" else "$address · $rx$age"
    return "$check · $path · 恢复尝试 $repairs"
}
