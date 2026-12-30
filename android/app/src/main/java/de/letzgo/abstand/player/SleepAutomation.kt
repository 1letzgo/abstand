package de.letzgo.abstand.player

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.PowerManager
import java.util.Calendar
import java.util.Locale
import kotlin.math.sqrt

/** iOS: Nachtfenster des Sleep-Timers — Minuten des Tages, darf über Mitternacht gehen. */
data class SleepNightWindow(val fromMinutes: Int, val untilMinutes: Int) {
    fun contains(minuteOfDay: Int): Boolean = when {
        fromMinutes == untilMinutes -> true
        fromMinutes < untilMinutes -> minuteOfDay in fromMinutes until untilMinutes
        else -> minuteOfDay >= fromMinutes || minuteOfDay < untilMinutes
    }

    /** Minuten bis zum Ende des Fensters, in dem [minuteOfDay] liegt. */
    fun minutesUntilEnd(minuteOfDay: Int): Int = Math.floorMod(untilMinutes - minuteOfDay, MINUTES_PER_DAY)
        .let { if (it == 0) MINUTES_PER_DAY else it }

    companion object {
        const val MINUTES_PER_DAY = 24 * 60
        const val DEFAULT_FROM = 22 * 60
        const val DEFAULT_UNTIL = 6 * 60
        const val DEFAULT_DURATION = 30

        fun clockLabel(minutes: Int): String = String.format(Locale.ROOT, "%02d:%02d", minutes / 60, minutes % 60)
    }
}

/**
 * Startet den Timer nachts von selbst — höchstens dort, wo der Nutzer ihn nicht ausgeschaltet hat:
 * „Aus“ gilt bis zum Ende des laufenden Nachtfensters.
 */
class SleepNightAutomation(
    private val clockMillis: () -> Long = System::currentTimeMillis,
    private val minuteOfDay: (Long) -> Int = ::localMinuteOfDay,
) {
    private var dismissedUntil = 0L

    /** Dauer in Minuten, wenn der Timer jetzt starten soll, sonst `null`. */
    fun durationToStart(enabled: Boolean, window: SleepNightWindow, durationMinutes: Int): Int? {
        if (!enabled || durationMinutes <= 0) return null
        val now = clockMillis()
        if (now < dismissedUntil || !window.contains(minuteOfDay(now))) return null
        return durationMinutes
    }

    fun userTurnedOff(window: SleepNightWindow) {
        val now = clockMillis()
        val minute = minuteOfDay(now)
        if (window.contains(minute)) dismissedUntil = now + window.minutesUntilEnd(minute) * 60_000L
    }

    fun userStartedTimer() {
        dismissedUntil = 0L
    }

    companion object {
        private fun localMinuteOfDay(millis: Long): Int = Calendar.getInstance().run {
            timeInMillis = millis
            get(Calendar.HOUR_OF_DAY) * 60 + get(Calendar.MINUTE)
        }
    }
}

/** Erkennt kräftiges Schütteln: drei Ausschläge in gut einer Sekunde. Ein einzelner Stoß (Umdrehen, Ablegen) reicht nicht. */
class ShakeDetector {
    private val jolts = ArrayDeque<Long>()

    /** Beschleunigung in m/s² samt Schwerkraft; `true` genau einmal je Schütteln. */
    fun onSample(x: Float, y: Float, z: Float, timeMillis: Long): Boolean {
        val g = sqrt(x * x + y * y + z * z) / SensorManager.GRAVITY_EARTH
        if (g < THRESHOLD_G) return false
        if (jolts.isNotEmpty() && timeMillis - jolts.last() < MIN_GAP_MS) return false
        while (jolts.isNotEmpty() && timeMillis - jolts.first() > WINDOW_MS) jolts.removeFirst()
        jolts.addLast(timeMillis)
        if (jolts.size < JOLTS) return false
        jolts.clear()
        return true
    }

    companion object {
        const val THRESHOLD_G = 1.8f
        const val MIN_GAP_MS = 90L
        const val WINDOW_MS = 1_300L
        const val JOLTS = 3
    }
}

/**
 * Hört nur dann auf den Beschleunigungssensor, wenn Schütteln etwas bewirkt (letzte 60 s des Timers und
 * 60 s danach) — sonst kostete die Einstellung die ganze Nacht Akku.
 */
class ShakeMonitor(context: Context, private val onShake: () -> Unit) : SensorEventListener {
    private val sensors = context.applicationContext.getSystemService(SensorManager::class.java)
    private val wakeLock = context.applicationContext.getSystemService(PowerManager::class.java)
        ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "abstand:shake")?.apply { setReferenceCounted(false) }
    private var detector = ShakeDetector()
    private var listening = false

    fun setActive(active: Boolean) {
        if (active == listening) return
        if (active) {
            val accelerometer = sensors?.getDefaultSensor(Sensor.TYPE_ACCELEROMETER) ?: return
            detector = ShakeDetector()
            listening = sensors.registerListener(this, accelerometer, SensorManager.SENSOR_DELAY_GAME)
            // Nach dem Ablauf spielt nichts mehr: ohne Wake-Lock schliefe das Gerät vor dem Schütteln ein.
            if (listening) runCatching { wakeLock?.acquire(MAX_LISTEN_MS) }
        } else {
            sensors?.unregisterListener(this)
            listening = false
            runCatching { if (wakeLock?.isHeld == true) wakeLock.release() }
        }
    }

    override fun onSensorChanged(event: SensorEvent) {
        val v = event.values
        if (listening && detector.onSample(v[0], v[1], v[2], event.timestamp / 1_000_000)) onShake()
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit

    private companion object {
        const val MAX_LISTEN_MS = 130_000L
    }
}
