package com.quickscreen.tv.service

import android.net.nsd.NsdManager
import android.net.nsd.NsdManager.RegistrationListener
import android.net.nsd.NsdServiceInfo
import android.os.SystemClock
import android.util.Log
import java.io.ByteArrayOutputStream
import java.net.InetAddress
import java.net.Inet6Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import javax.jmdns.impl.DNSOutgoing
import javax.jmdns.impl.DNSRecord
import javax.jmdns.impl.JmDNSImpl
import javax.jmdns.impl.HostInfo
import javax.jmdns.impl.ServiceInfoImpl
import javax.jmdns.impl.constants.DNSConstants
import javax.jmdns.impl.constants.DNSRecordClass
import javax.jmdns.JmDNS
import javax.jmdns.ServiceInfo

internal fun needsDiscoveryAnnouncement(boundIp: String, currentIp: String, recentSources: List<String>) =
    currentIp.isNotEmpty() && boundIp == currentIp && recentSources.none { it != currentIp }

internal fun lanService(
    type: String, name: String, port: Int, attributes: Map<String, ByteArray>,
): ServiceInfo {
    // Preserve the distinction between "key=" and a boolean "key", including AirPlay's
    // empty TXT fields. Never convert binary attributes through a String.
    val wire = ByteArrayOutputStream()
    for ((key, value) in attributes) {
        val prefix = "$key=".toByteArray()
        val length = prefix.size + value.size
        require(length <= 255)
        wire.write(length)
        wire.write(prefix)
        wire.write(value)
    }
    return ServiceInfo.create(type.trimEnd('.') + ".local.", name, port, 0, 0, wire.toByteArray())
}

// JmDNS binds one address per responder. Apple clients also ask for AAAA
// when resolving the SRV target. Include the same link's IPv6 address in
// responses that carry our A record, without starting another publisher.
internal fun addLocalIpv6(packet: DNSOutgoing, host: String, addresses: List<InetAddress>) {
    if (!packet.isResponse) return
    val local = packet.allAnswers.filter { it.name.equals(host, ignoreCase = true) }
    val ipv4 = local.filterIsInstance<DNSRecord.IPv4Address>().firstOrNull() ?: return
    if (local.any { it is DNSRecord.IPv6Address }) return
    val address = addresses.filterIsInstance<Inet6Address>().firstOrNull { it.isLinkLocalAddress } ?: return
    val named = Inet6Address.getByAddress(host, address.address, address.scopeId)
    val info = HostInfo.newHostInfo(named, null, host)
    val record = info.answers(DNSRecordClass.CLASS_IN, ipv4.isUnique, ipv4.getTTL()).singleOrNull() ?: return
    packet.addAnswer(record, 0L)
}

private class TvLanResponder(address: InetAddress, host: String) : JmDNSImpl(address, host) {
    val reception = MulticastReception()
    private val membership = MulticastMembership()

    fun refreshMembership(refresh: Boolean) {
        if (!refresh && !membership.pending) return
        val link = NetworkInterface.getByInetAddress(inetAddress) ?: return
        val target = InetSocketAddress(group, DNSConstants.MDNS_PORT)
        val current = socket ?: return
        if (current.isClosed) return
        try {
            membership.renew(current, target, link)
            Log.i("QuickScreenDiscovery", "Wi-Fi mDNS membership renewed, awaiting external response")
        } catch (e: Exception) {
            if (refresh) Log.w("QuickScreenDiscovery", "mDNS rejoin failed: ${e.javaClass.simpleName}")
        }
    }

    override fun send(out: DNSOutgoing) {
        if (out.isResponse) {
            try {
                val link = NetworkInterface.getByInetAddress(inetAddress)
                if (link != null) addLocalIpv6(out, localHost.name, link.inetAddresses.toList())
            } catch (e: Exception) {
                // Interface changes or a full packet must not prevent the IPv4 reply.
                Log.w("QuickScreenDiscovery", "IPv6 addition skipped: ${e.javaClass.simpleName}")
            }
        }
        super.send(out)
    }
}

/**
 * Select one responder for Direct, AirPlay and RAOP on the current link. Registration callbacks
 * from the platform alone do not establish that the TV answers LAN queries. Socket operations,
 * probes and goodbyes must never block an RTSP callback or the UI thread.
 */
class TvServicePublisher internal constructor(
    private val platform: NsdManager?,
    private val isWifi: (String) -> Boolean,
    private val address: () -> String,
    private val idle: () -> Boolean,
    private val refreshLock: () -> Unit,
) : AutoCloseable {
    private val worker = Executors.newSingleThreadScheduledExecutor()
    @Volatile internal var path: DiscoveryPath? = null
        private set
    internal val canSwitch: Boolean get() = path != null && platform != null
    private val registrations = mutableMapOf<RegistrationListener, ServiceInfo>()
    private var responder: JmDNS? = null
    val selfAnnouncing: Boolean get() = path == DiscoveryPath.LOCAL
    private val platformListeners = mutableSetOf<RegistrationListener>()

    init {
        worker.scheduleWithFixedDelay({
            try {
                announceIfIsolated()
            } catch (e: Exception) {
                Log.w("QuickScreenDiscovery", "Announcement failed: ${e.javaClass.simpleName}")
            }
        }, 2, 2, TimeUnit.SECONDS)
    }

    // A local PTR reply can succeed even when the AP stops forwarding multicast to the TV.
    // In that case clients need unsolicited records, including the address and TXT, so they
    // can resolve the receiver without a second round trip. Use the same socket and names
    // as regular answers. No additional listeners or changes to the casting session.
    private fun announceIfIsolated() {
        val dns = responder as? TvLanResponder ?: return
        if (!dns.isAnnounced || registrations.isEmpty()) return
        val bound = dns.inetAddress.hostAddress ?: return
        val active = address()
        if (bound != active) return
        val now = System.currentTimeMillis()
        val recent = dns.cache.allValues().mapNotNull {
            (it as? DNSRecord)?.takeIf { record -> now - record.created in 0L..15_000L }?.recordSource?.hostAddress
        }
        val peer = !needsDiscoveryAnnouncement(bound, active, recent)
        val wifiIdle = idle() && isWifi(bound)
        if (peer && !dns.reception.observed) Log.i("QuickScreenDiscovery", "External mDNS reception confirmed")
        val action = dns.reception.tick(SystemClock.elapsedRealtime(), peer, wifiIdle)
        if (action.recovered) Log.i("QuickScreenDiscovery", "External mDNS reception resumed")
        if (wifiIdle && idle()) {
            if (action.rejoin) {
                Log.w("QuickScreenDiscovery", "No external mDNS responses after three probes, renewing Wi-Fi multicast")
                refreshLock()
            }
            dns.refreshMembership(action.rejoin)
            if (action.query) {
                runCatching { dns.send(airPlayDiscoveryQuestion()) }.onFailure {
                    Log.w("QuickScreenDiscovery", "External probe failed: ${it.javaClass.simpleName}")
                }
            }
        }
        if (!action.announce) return
        val host = dns.localHost
        for (service in registrations.values.filterIsInstance<ServiceInfoImpl>()) {
            if (!service.isAnnounced) continue
            val packet = DNSOutgoing(DNSConstants.FLAGS_QR_RESPONSE or DNSConstants.FLAGS_AA)
            val records = service.answers(DNSRecordClass.CLASS_IN, true, 120, host) +
                host.answers(DNSRecordClass.CLASS_IN, true, 120)
            for (record in records) packet.addAnswer(record, 0L)
            dns.send(packet)
        }
    }

    private fun choosePath(): DiscoveryPath {
        val ip = address()
        val wifi = ip.isNotBlank() && isWifi(ip)
        val multicast = wifi && runCatching {
            val link = NetworkInterface.getByInetAddress(InetAddress.getByName(ip))
            link != null && link.isUp && !link.isLoopback && link.supportsMulticast()
        }.getOrDefault(false)
        return discoveryPath(wifi, multicast, platform != null)
    }

    private fun registerPlatform(info: NsdServiceInfo, listener: RegistrationListener) {
        try {
            checkNotNull(platform).registerService(info, NsdManager.PROTOCOL_DNS_SD, listener)
            platformListeners.add(listener)
        } catch (_: Exception) {
            listener.onRegistrationFailed(info, NsdManager.FAILURE_INTERNAL_ERROR)
        }
    }

    private fun open(): JmDNS {
        val ip = address()
        check(ip.isNotEmpty())
        val host = "qs-" + ip.replace('.', '-')
        val lan = InetAddress.getByAddress(host, InetAddress.getByName(ip).address)
        return TvLanResponder(lan, host).also { responder = it }
    }

    fun registerService(
        info: NsdServiceInfo,
        listener: RegistrationListener,
        previous: RegistrationListener? = null,
    ) {
        worker.execute {
            if (path == null) {
                path = choosePath()
                Log.i("QuickScreenDiscovery", "Discovery path=$path")
            }
            if (path == DiscoveryPath.SYSTEM) {
                previous?.let { remove(it) }
                registerPlatform(info, listener)
                return@execute
            }
            try {
                val service = lanService(info.serviceType, info.serviceName, info.port, info.attributes)
                val old = previous?.let { registrations[it] }
                if (old != null && old.qualifiedName == service.qualifiedName && old.port == service.port) {
                    // Busy/idle TXT changes must not take the service offline for a new probe.
                    if (!old.textBytes.contentEquals(service.textBytes)) old.setText(service.textBytes)
                    registrations.remove(previous)
                    registrations[listener] = old
                } else {
                    if (previous != null) remove(previous)
                    val dns = responder ?: open()
                    dns.registerService(service)
                    registrations[listener] = service
                    info.serviceName = service.name
                }
            } catch (e: Exception) {
                previous?.let { remove(it) }
                Log.w("QuickScreenDiscovery", "Local registration failed: ${e.javaClass.simpleName}")
                // A bind failure can be handled immediately. If other services
                // are live, let the idle watchdog move the complete batch.
                if (registrations.isEmpty() && platform != null) {
                    clearRegistrations()
                    path = DiscoveryPath.SYSTEM
                    registerPlatform(info, listener)
                } else {
                    listener.onRegistrationFailed(info, NsdManager.FAILURE_INTERNAL_ERROR)
                }
                return@execute
            }
            listener.onServiceRegistered(info)
        }
    }

    fun unregisterService(listener: RegistrationListener) {
        if (!worker.isShutdown) worker.execute { remove(listener) }
    }

    private fun remove(listener: RegistrationListener) {
        if (platformListeners.remove(listener)) runCatching { platform?.unregisterService(listener) }
        registrations.remove(listener)?.let { runCatching { responder?.unregisterService(it) } }
    }

    private fun clearRegistrations() {
        platformListeners.toList().forEach(::remove)
        val old = responder
        responder = null
        registrations.clear()
        runCatching { old?.close() }
    }

    // Serialized before the three new registrations. Ordinary repairs keep the
    // selected backend. A different interface or address requires a fresh choice.
    internal fun reset(reason: String) {
        worker.execute {
            clearRegistrations()
            path = when (reason) {
                "network" -> null
                "switch" -> if (path == DiscoveryPath.SYSTEM) DiscoveryPath.LOCAL else DiscoveryPath.SYSTEM
                else -> path
            }
            Log.i("QuickScreenDiscovery", "Discovery reset reason=$reason path=$path")
        }
    }

    override fun close() {
        worker.execute { clearRegistrations() }
        worker.shutdown()
    }
}
