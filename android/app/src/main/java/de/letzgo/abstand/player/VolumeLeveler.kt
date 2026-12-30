package de.letzgo.abstand.player

import androidx.media3.common.C
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.audio.BaseAudioProcessor
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.exp
import kotlin.math.log10
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sqrt

/**
 * „Lautstärke angleichen": hebt leise Stellen an und senkt laute ab. Folgt der Sprachlautstärke träge (kein
 * hörbares Pumpen), lässt Pausen in Ruhe (sonst käme Rauschen hoch) und fängt Spitzen mit einem Begrenzer ab.
 */
class VolumeLeveler(private val sampleRate: Int, private val channels: Int) {
    private val blockFrames = maxOf(1, sampleRate / 100)
    private var energy = 0.0
    private var level = 0.0
    private var framesInBlock = 0
    private var gain = 1.0
    private var targetGain = 1.0
    private var limiter = 1.0
    private val gainStep = smoothing(GAIN_SECONDS)
    private val limiterRelease = smoothing(LIMITER_RELEASE_SECONDS)

    private fun smoothing(seconds: Double) = 1 - exp(-1 / (seconds * sampleRate))

    /** Ein und aus ohne Sprung: beim Ausschalten gleitet die Verstärkung zurück auf 1. */
    var enabled = false

    val isIdle: Boolean get() = !enabled && abs(gain - 1) < 0.001 && limiter > 0.999

    /** Ein Frame (alle Kanäle, −1…1) an Ort und Stelle. */
    fun process(frame: DoubleArray) {
        var sum = 0.0
        for (c in 0 until channels) sum += frame[c] * frame[c]
        energy += sum / channels
        if (++framesInBlock >= blockFrames) finishBlock()
        gain += (targetGain - gain) * gainStep
        var peak = 0.0
        for (c in 0 until channels) {
            frame[c] *= gain
            peak = maxOf(peak, abs(frame[c]))
        }
        val allowed = if (peak * limiter > CEILING) CEILING / peak else null
        limiter = allowed ?: (limiter + (1 - limiter) * limiterRelease)
        if (peak * limiter > CEILING) limiter = CEILING / peak
        for (c in 0 until channels) frame[c] *= limiter
    }

    private fun finishBlock() {
        val block = energy / framesInBlock
        energy = 0.0
        framesInBlock = 0
        if (!enabled) {
            targetGain = 1.0
            level = 0.0
            return
        }
        if (block < GATE_POWER) return
        // Lauter schnell, leiser langsam folgen: kurze Satzpausen ändern nichts.
        val seconds = if (level == 0.0) 0.0 else if (block > level) ATTACK_SECONDS else RELEASE_SECONDS
        level = if (seconds == 0.0) block else level + (block - level) * (1 - exp(-0.01 / seconds))
        val db = TARGET_DB - 20 * log10(sqrt(level))
        targetGain = 10.0.pow(db.coerceIn(-MAX_CUT_DB, MAX_BOOST_DB) / 20)
    }

    companion object {
        const val TARGET_DB = -19.0
        const val MAX_BOOST_DB = 12.0
        const val MAX_CUT_DB = 10.0
        const val CEILING = 0.9
        private const val GATE_POWER = 1e-5 // −50 dBFS
        private const val ATTACK_SECONDS = 0.3
        private const val RELEASE_SECONDS = 3.0
        private const val GAIN_SECONDS = 0.25
        private const val LIMITER_RELEASE_SECONDS = 0.15
    }
}

/** [VolumeLeveler] in der Media3-Audiokette (16-bit PCM, hinter dem Equalizer). */
class VolumeLevelerAudioProcessor : BaseAudioProcessor() {
    @Volatile var enabled = false

    private var leveler: VolumeLeveler? = null
    private var levelerFormat: AudioProcessor.AudioFormat? = null
    private var frame = DoubleArray(0)

    override fun onConfigure(inputAudioFormat: AudioProcessor.AudioFormat): AudioProcessor.AudioFormat =
        if (inputAudioFormat.encoding == C.ENCODING_PCM_16BIT) inputAudioFormat else AudioProcessor.AudioFormat.NOT_SET

    override fun onReset() {
        leveler = null
        levelerFormat = null
    }

    override fun queueInput(inputBuffer: ByteBuffer) {
        val remaining = inputBuffer.remaining()
        if (remaining == 0) return
        // Über Sprünge und Kapitelgrenzen hinweg derselbe Regler: sonst beginnt jede Datei wieder zu leise.
        val current = leveler?.takeIf { levelerFormat == inputAudioFormat }
            ?: VolumeLeveler(inputAudioFormat.sampleRate, inputAudioFormat.channelCount).also {
                leveler = it
                levelerFormat = inputAudioFormat
                frame = DoubleArray(inputAudioFormat.channelCount)
            }
        current.enabled = enabled
        val out = replaceOutputBuffer(remaining)
        if (current.isIdle) {
            out.put(inputBuffer)
            out.flip()
            return
        }
        val input = inputBuffer.order(ByteOrder.nativeOrder())
        while (input.remaining() >= 2 * frame.size) {
            for (c in frame.indices) frame[c] = input.getShort() / 32768.0
            current.process(frame)
            for (c in frame.indices) out.putShort((frame[c].coerceIn(-1.0, 1.0) * 32767.0).roundToInt().toShort())
        }
        inputBuffer.position(inputBuffer.limit())
        out.flip()
    }
}
