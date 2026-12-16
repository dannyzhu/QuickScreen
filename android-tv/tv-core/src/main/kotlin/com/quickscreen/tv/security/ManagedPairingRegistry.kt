package com.quickscreen.tv.security

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import java.util.concurrent.CopyOnWriteArrayList

data class PendingPairingRequest(
    val requestId: String,
    val verificationCode: String,
    val clientLabel: String,
    val remoteAddress: String,
    val createdAtMs: Long,
    val expiresAtMs: Long,
)

data class ApprovedPairingSession(
    val sessionId: String,
    val clientLabel: String,
    val remoteAddress: String,
    val approvedAtMs: Long,
    val expiresAtMs: Long,
)

data class PairingCreation(
    val request: PendingPairingRequest,
    val pollSecret: String,
)

sealed interface PairingPollResult {
    data object NotFound : PairingPollResult
    data class Pending(val expiresAtMs: Long) : PairingPollResult
    data class Approved(val pairingToken: String, val session: ApprovedPairingSession) : PairingPollResult
    data object Rejected : PairingPollResult
    data object Expired : PairingPollResult
}

class ManagedPairingRegistry(
    private val clockMillis: () -> Long = System::currentTimeMillis,
) {
    private enum class RequestStatus {
        PENDING,
        APPROVED,
        REJECTED,
        EXPIRED,
    }

    private data class RequestRecord(
        val request: PendingPairingRequest,
        val pollSecret: String,
        var status: RequestStatus = RequestStatus.PENDING,
        var approvedToken: String? = null,
        var approvedSession: ApprovedPairingSession? = null,
        var terminalAtMs: Long = 0L,
    )

    private data class ActiveSessionRecord(
        val session: ApprovedPairingSession,
        val token: String,
    )

    private val lock = Any()
    private val random = SecureRandom()
    private val requests = LinkedHashMap<String, RequestRecord>()
    private val activeSessions = LinkedHashMap<String, ActiveSessionRecord>()
    private val tokenToSessionId = HashMap<String, String>()
    private val revocationListeners = CopyOnWriteArrayList<(revokedSessionId: String?) -> Unit>()

    private val _pendingRequests = MutableStateFlow<List<PendingPairingRequest>>(emptyList())
    val pendingRequests: StateFlow<List<PendingPairingRequest>> = _pendingRequests.asStateFlow()

    private val _approvedSessions = MutableStateFlow<List<ApprovedPairingSession>>(emptyList())
    val approvedSessions: StateFlow<List<ApprovedPairingSession>> = _approvedSessions.asStateFlow()

    fun addRevocationListener(listener: (revokedSessionId: String?) -> Unit) {
        revocationListeners += listener
    }

    fun removeRevocationListener(listener: (revokedSessionId: String?) -> Unit) {
        revocationListeners -= listener
    }

    fun createRequest(
        clientLabel: String,
        remoteAddress: String,
        requestTtlMs: Long = 120_000L,
    ): PairingCreation = synchronized(lock) {
        val now = clockMillis()
        pruneExpiredLocked(now)

        val safeLabel = clientLabel.trim().take(80).ifBlank { "Web 管理员" }
        val safeAddr = remoteAddress.trim().take(64).ifBlank { "unknown" }
        val ttl = requestTtlMs.coerceIn(5_000L, 15 * 60_000L)

        // Evict oldest pending request if cap exceeded
        val pendingIds = requests.values
            .filter { it.status == RequestStatus.PENDING }
            .map { it.request.requestId }
        if (pendingIds.size >= MAX_PENDING_REQUESTS) {
            val overflow = pendingIds.size - MAX_PENDING_REQUESTS + 1
            for (oldId in pendingIds.take(overflow)) {
                requests[oldId]?.let {
                    it.status = RequestStatus.EXPIRED
                    it.terminalAtMs = now
                }
            }
        }

        val requestId = generateRandomId("pair")
        val pollSecret = generateSecretToken()
        val verificationCode = String.format("%06d", random.nextInt(1_000_000))
        val pending = PendingPairingRequest(
            requestId = requestId,
            verificationCode = verificationCode,
            clientLabel = safeLabel,
            remoteAddress = safeAddr,
            createdAtMs = now,
            expiresAtMs = now + ttl,
        )
        requests[requestId] = RequestRecord(
            request = pending,
            pollSecret = pollSecret,
        )
        trimRequestHistoryLocked()
        publishFlowsLocked()
        PairingCreation(request = pending, pollSecret = pollSecret)
    }

    fun approveRequest(
        requestId: String,
        sessionTtlMs: Long = 30 * 60_000L,
    ): ApprovedPairingSession? = synchronized(lock) {
        val now = clockMillis()
        pruneExpiredLocked(now)

        val record = requests[requestId] ?: return@synchronized null
        if (record.status != RequestStatus.PENDING) return@synchronized null
        if (now >= record.request.expiresAtMs) {
            record.status = RequestStatus.EXPIRED
            record.terminalAtMs = now
            publishFlowsLocked()
            return@synchronized null
        }

        val ttl = sessionTtlMs.coerceIn(1_000L, 24 * 60 * 60_000L)
        val sessionId = generateRandomId("psess")
        val token = generateSecretToken()
        val session = ApprovedPairingSession(
            sessionId = sessionId,
            clientLabel = record.request.clientLabel,
            remoteAddress = record.request.remoteAddress,
            approvedAtMs = now,
            expiresAtMs = now + ttl,
        )
        activeSessions[sessionId] = ActiveSessionRecord(session = session, token = token)
        tokenToSessionId[token] = sessionId

        record.status = RequestStatus.APPROVED
        record.approvedToken = token
        record.approvedSession = session
        record.terminalAtMs = now

        publishFlowsLocked()
        session
    }

    fun rejectRequest(requestId: String): Boolean = synchronized(lock) {
        val now = clockMillis()
        pruneExpiredLocked(now)

        val record = requests[requestId] ?: return@synchronized false
        if (record.status != RequestStatus.PENDING) return@synchronized false
        record.status = RequestStatus.REJECTED
        record.terminalAtMs = now
        publishFlowsLocked()
        true
    }

    fun pollStatus(requestId: String, pollSecret: String): PairingPollResult = synchronized(lock) {
        val now = clockMillis()
        pruneExpiredLocked(now)

        val record = requests[requestId] ?: return@synchronized PairingPollResult.NotFound
        if (!constantTimeEquals(record.pollSecret, pollSecret)) {
            return@synchronized PairingPollResult.NotFound
        }

        when (record.status) {
            RequestStatus.PENDING -> {
                if (now >= record.request.expiresAtMs) {
                    record.status = RequestStatus.EXPIRED
                    record.terminalAtMs = now
                    publishFlowsLocked()
                    PairingPollResult.Expired
                } else {
                    PairingPollResult.Pending(expiresAtMs = record.request.expiresAtMs)
                }
            }
            RequestStatus.APPROVED -> {
                val tok = record.approvedToken
                val sess = record.approvedSession
                if (tok != null && sess != null && activeSessions.containsKey(sess.sessionId)) {
                    PairingPollResult.Approved(pairingToken = tok, session = sess)
                } else {
                    PairingPollResult.Expired
                }
            }
            RequestStatus.REJECTED -> PairingPollResult.Rejected
            RequestStatus.EXPIRED -> PairingPollResult.Expired
        }
    }

    fun isValidPairingToken(token: String?): Boolean = findSessionByToken(token) != null

    fun findSessionByToken(token: String?): ApprovedPairingSession? = synchronized(lock) {
        if (token.isNullOrBlank()) return@synchronized null
        val now = clockMillis()
        pruneExpiredLocked(now)
        val sessionId = tokenToSessionId[token] ?: return@synchronized null
        val record = activeSessions[sessionId] ?: return@synchronized null
        if (now >= record.session.expiresAtMs) {
            activeSessions.remove(sessionId)
            tokenToSessionId.remove(token)
            publishFlowsLocked()
            return@synchronized null
        }
        record.session
    }

    fun revokeSession(sessionId: String): Boolean {
        val removed = synchronized(lock) {
            val now = clockMillis()
            pruneExpiredLocked(now)
            val record = activeSessions.remove(sessionId) ?: return@synchronized false
            tokenToSessionId.remove(record.token)
            // Clear token reference from request record if present
            requests.values.forEach { req ->
                if (req.approvedSession?.sessionId == sessionId) {
                    req.approvedToken = null
                }
            }
            publishFlowsLocked()
            true
        }
        if (removed) {
            notifyRevocationListeners(sessionId)
        }
        return removed
    }

    fun revokeAll() {
        val hadAny = synchronized(lock) {
            val anySessions = activeSessions.isNotEmpty()
            activeSessions.clear()
            tokenToSessionId.clear()
            requests.values.forEach { req ->
                if (req.status == RequestStatus.APPROVED) {
                    req.approvedToken = null
                }
            }
            publishFlowsLocked()
            anySessions
        }
        if (hadAny) {
            notifyRevocationListeners(null)
        } else {
            // Still notify so callers can clear any residual previews unconditionally
            notifyRevocationListeners(null)
        }
    }

    private fun notifyRevocationListeners(sessionId: String?) {
        for (listener in revocationListeners) {
            runCatching { listener(sessionId) }
        }
    }

    private fun pruneExpiredLocked(now: Long) {
        var changed = false

        val expiredSessionIds = activeSessions.values
            .filter { now >= it.session.expiresAtMs }
            .map { it.session.sessionId }
        for (sid in expiredSessionIds) {
            val rec = activeSessions.remove(sid)
            if (rec != null) {
                tokenToSessionId.remove(rec.token)
                changed = true
            }
        }

        val toRemoveRequests = mutableListOf<String>()
        for ((id, rec) in requests) {
            if (rec.status == RequestStatus.PENDING && now >= rec.request.expiresAtMs) {
                rec.status = RequestStatus.EXPIRED
                rec.terminalAtMs = now
                changed = true
            } else if (
                rec.status != RequestStatus.PENDING &&
                rec.terminalAtMs > 0L &&
                now - maxOf(rec.terminalAtMs, rec.approvedSession?.expiresAtMs ?: 0L) > TERMINAL_RETENTION_MS
            ) {
                toRemoveRequests += id
            }
        }
        for (id in toRemoveRequests) {
            requests.remove(id)
        }

        if (changed) {
            publishFlowsLocked()
        }
    }

    private fun trimRequestHistoryLocked() {
        while (requests.size > MAX_TRACKED_REQUESTS) {
            val oldestTerminal = requests.entries.firstOrNull { it.value.status != RequestStatus.PENDING }
                ?: requests.entries.firstOrNull()
                ?: break
            requests.remove(oldestTerminal.key)
        }
    }

    private fun publishFlowsLocked() {
        _pendingRequests.value = requests.values
            .filter { it.status == RequestStatus.PENDING }
            .map { it.request }
        _approvedSessions.value = activeSessions.values
            .map { it.session }
    }

    private fun generateRandomId(prefix: String): String {
        val raw = ByteArray(12)
        random.nextBytes(raw)
        val encoded = Base64.getUrlEncoder().withoutPadding().encodeToString(raw)
        return "${prefix}_$encoded"
    }

    private fun generateSecretToken(): String {
        val raw = ByteArray(32)
        random.nextBytes(raw)
        return Base64.getUrlEncoder().withoutPadding().encodeToString(raw)
    }

    private fun constantTimeEquals(a: String, b: String): Boolean =
        MessageDigest.isEqual(
            a.toByteArray(StandardCharsets.UTF_8),
            b.toByteArray(StandardCharsets.UTF_8),
        )

    companion object {
        private const val MAX_PENDING_REQUESTS = 16
        private const val MAX_TRACKED_REQUESTS = 64
        private const val TERMINAL_RETENTION_MS = 10 * 60_000L
    }
}
