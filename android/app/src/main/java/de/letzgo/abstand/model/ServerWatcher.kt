package de.letzgo.abstand.model

import de.letzgo.abstand.logic.ServerWatch
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/** iOS: `HomeServerNotice`. */
enum class HomeServerNotice {
    usingDownloads, unreachable;

    companion object {
        /** iOS: `homeServerNotice` — im bewusst gewählten Offline-Modus keiner. */
        fun of(
            isLoggedIn: Boolean, isManualOffline: Boolean, isAutomaticOffline: Boolean,
            isServerSilent: Boolean, isServerReachable: Boolean, hasDownloads: Boolean,
        ): HomeServerNotice? = when {
            !isLoggedIn || isManualOffline -> null
            isAutomaticOffline -> if (hasDownloads) usingDownloads else unreachable
            isServerSilent && !isServerReachable -> unreachable
            else -> null
        }
    }
}

/**
 * iOS: „Server beobachten“ in `AppModelOffline.swift` — fragt nach, solange der Server nicht antwortet, und
 * schaltet von selbst auf Downloads um und zurück. Regeln und Wartezeiten: [ServerWatch]. Im Hintergrund still.
 */
class ServerWatcher internal constructor(
    private val scope: CoroutineScope,
    private val session: SessionStore,
    private val hasDownloads: () -> Boolean,
) {
    private val watch = ServerWatch()
    private val inForeground = MutableStateFlow(false)
    private val wake = Channel<Unit>(Channel.CONFLATED)
    private var verifyJob: Job? = null

    private val _isSilent = MutableStateFlow(false)
    /** iOS: `isServerSilent` — mehrfach hintereinander keine Antwort. */
    val isSilent: StateFlow<Boolean> = _isSilent.asStateFlow()

    private val _isChecking = MutableStateFlow(false)
    /** iOS: `isCheckingServer`. */
    val isChecking: StateFlow<Boolean> = _isChecking.asStateFlow()

    internal fun start() {
        scope.launch {
            combine(
                session.isLoggedIn, session.offlineHomeMode, session.offlineHomeModeAuto, session.isServerReachable, inForeground,
            ) { loggedIn, manual, auto, reachable, foreground ->
                if (!loggedIn || manual || (reachable && !auto)) resetSilence()
                loggedIn && !manual && (auto || !reachable) && foreground
            }.distinctUntilChanged().collectLatest { shouldWatch -> if (shouldWatch) observe() }
        }
    }

    internal fun setForeground(foreground: Boolean) {
        inForeground.value = foreground
        if (!foreground) return
        checkNow()
        // Galt er als erreichbar, kann er inzwischen weg sein.
        verifyReachable()
    }

    /** Neues Netz, Vordergrund oder „Erneut versuchen“: sofort prüfen statt die Wartezeit abzuwarten. */
    fun checkNow() {
        wake.trySend(Unit)
    }

    /**
     * Nach einem Verbindungsfehler: Antwortet der Server, Liegengebliebenes nachreichen; sonst gilt er als weg,
     * und die Beobachtung übernimmt.
     */
    fun verifyReachable() {
        if (!session.isServerReachable.value || !session.mayUseServerNetwork || verifyJob?.isActive == true) return
        verifyJob = scope.launch {
            val epoch = session.accountSessionEpoch.value
            val answers = session.serverAnswers()
            if (epoch != session.accountSessionEpoch.value) return@launch
            if (answers) session.notifyServerAnswered() else session.markServerUnreachable()
        }
    }

    private fun resetSilence() {
        watch.reset()
        _isSilent.value = false
    }

    private suspend fun observe() {
        var waitMs = FIRST_WAIT_MS
        var startGrace = START_GRACE_CHECKS
        while (true) {
            withTimeoutOrNull(waitMs) { wake.receive() }
            // Dem App-Start den Vortritt lassen, aber nicht endlos: Ohne Server hängt er selbst in der Leitung.
            val isStarting = session.isAppBootstrapInProgress.value || session.isDeferredBootstrapNetworkRefreshInProgress.value
            if (session.isLeavingOfflineMode || (isStarting && startGrace > 0)) {
                if (isStarting) startGrace -= 1
                waitMs = START_WAIT_MS
                continue
            }
            checkOnce()
            // Antwortet, aber die Anmeldung klappt nicht: nicht im Sekundentakt nachfragen.
            waitMs = if (watch.failures == 0) SETTLED_WAIT_MS else watch.nextDelayMs
        }
    }

    private suspend fun checkOnce() {
        val epoch = session.accountSessionEpoch.value
        _isChecking.value = true
        val answered = try {
            session.serverAnswers()
        } finally {
            _isChecking.value = false
        }
        if (epoch != session.accountSessionEpoch.value) return
        val step = watch.record(answered, session.offlineHomeModeAuto.value, session.offlineHomeMode.value, hasDownloads())
        _isSilent.value = !answered && watch.failures >= ServerWatch.FAILURES_BEFORE_OFFLINE
        when (step) {
            ServerWatch.Step.goOffline -> session.enterAutomaticOfflineMode()
            ServerWatch.Step.goOnline -> session.exitOfflineHomeUI()
            // Eigener Job: Sobald der Server als erreichbar gilt, endet diese Beobachtung.
            ServerWatch.Step.none -> if (answered && session.mayUseServerNetwork) scope.launch { session.probeServerConnection() }.join()
        }
    }

    private companion object {
        const val FIRST_WAIT_MS = 3_000L
        const val START_WAIT_MS = 2_000L
        const val START_GRACE_CHECKS = 3
        const val SETTLED_WAIT_MS = 60_000L
    }
}
