package com.quickscreen.tv.service

internal enum class DiscoveryService(val type: String) {
    DIRECT("_quickscreen._tcp."),
    AIRPLAY("_airplay._tcp."),
    RAOP("_raop._tcp."),
}

internal enum class DiscoveryPath { SYSTEM, LOCAL }

// Wi-Fi can stop delivering multicast to a sleeping receiver. An app-owned
// socket can proactively announce all three services even in that situation.
internal fun discoveryPath(wifi: Boolean, multicast: Boolean, platform: Boolean): DiscoveryPath =
    if (!platform || (wifi && multicast)) DiscoveryPath.LOCAL else DiscoveryPath.SYSTEM

internal data class DiscoveryRepair(val services: Set<DiscoveryService>, val reason: String)

/** Called from one foreground-service worker, using elapsed realtime. */
internal class DiscoveryWatchdog {
    private val misses = mutableMapOf<DiscoveryService, Int>()

    private val repaired = mutableSetOf<DiscoveryService>()
    private var switchAfter = 0L
    private var initialized = false
    private var previous: String? = null
    private var stableAt = 0L
    private var linkDirty = false
    private var nextRepair = 0L
    private var cooldown = 60_000L

    private var renewAt = 0L

    // A null observation means "no probe this tick", not a successful response.
    fun sample(
        now: Long,
        link: String?,
        idle: Boolean,
        missing: Set<DiscoveryService>?,
        wifi: Boolean = false,
        selfAnnouncing: Boolean = false,
        canSwitch: Boolean = false,
    ): DiscoveryRepair? {
        if (!initialized || previous != link) {
            repaired.clear()
            switchAfter = 0L
            linkDirty = initialized
            initialized = true
            previous = link
            renewAt = now + 900_000L
            stableAt = now + 5_000L
            misses.clear()
            cooldown = 60_000L
            nextRepair = minOf(nextRepair, now + cooldown)
        }
        if (link == null || !idle) {
            repaired.clear()
            misses.clear()
            return null
        }
        if (missing != null) {
            if (canSwitch) repaired.retainAll(missing) else repaired.clear()
            misses.keys.retainAll(missing)
            for (type in missing) misses[type] = ((misses[type] ?: 0) + 1).coerceAtMost(3)
            if (missing.isEmpty()) cooldown = 60_000L
        }
        if (now < stableAt || now < nextRepair) return null
        val failed = misses.filterValues { it >= 3 }.keys
        val action = when {
            linkDirty -> DiscoveryRepair(DiscoveryService.entries.toSet(), "network")
            canSwitch && now >= switchAfter && failed.any { it in repaired } -> {
                repaired.clear()
                switchAfter = now + 900_000L
                DiscoveryRepair(DiscoveryService.entries.toSet(), "switch")
            }
            failed.isNotEmpty() -> {
                if (canSwitch) repaired.addAll(failed)
                DiscoveryRepair(failed.toSet(), "missing")
            }
            wifi && !selfAnnouncing && now >= renewAt -> DiscoveryRepair(DiscoveryService.entries.toSet(), "renew")
            else -> return null
        }
        misses.clear()
        linkDirty = false
        renewAt = now + 900_000L
        nextRepair = now + cooldown
        cooldown = (cooldown * 2).coerceAtMost(900_000L)
        return action
    }
}

/** Some Android responders suppress multicast queries originating on the same device. */
internal class DiscoveryEvidence {
    private var network: String? = null
    private val resolvable = mutableSetOf<DiscoveryService>()
    private val observable = mutableSetOf<DiscoveryService>()

    fun missing(
        link: String,
        expected: Set<DiscoveryService>,
        registered: Set<DiscoveryService>,
        silent: Set<DiscoveryService>,
        resolved: Set<DiscoveryService> = emptySet(),
    ): Set<DiscoveryService> {
        if (network != link) {
            observable.clear()
            resolvable.clear()
            network = link
        }
        observable.addAll(registered - silent)
        resolvable.addAll(resolved)
        return (expected - registered) + silent.intersect(observable) + (resolvable.intersect(registered) - resolved)
    }
}
