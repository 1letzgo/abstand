import Foundation
import AVFoundation
import MediaToolbox
import CoreAudio
import os

// MARK: - EQ-Presets

/// Equalizer-Vorlagen für die Wiedergabe. Jede Preset beschreibt eine Kaskade
/// von Biquad-Filtern nach dem RBJ-Cookbook.
/// Werte bewusst konservativ — Hörbücher/Podcasts brauchen dezent, nicht aggressiv.
enum AudioEQPreset: String, CaseIterable, Identifiable {
  /// Neutral — kein Eingriff in das Signal.
  case flat
  /// Sprachverständlichkeit: Hochpass (Rumpeln weg), Presence-Boost, leichte Höhenanhebung.
  case voiceFocus
  /// Warme Stimme/Instrumente: Bass-Shelf.
  case bassBoost
  /// Mehr Luft/Klarheit: Höhen-Shelf.
  case trebleBoost
  /// Frei eingestellte Bänder aus dem EQ-Panel (`AudioEQBands`).
  case custom

  var id: String { rawValue }

  var label: String {
    switch self {
    case .flat: return String(localized: "Flat")
    case .voiceFocus: return String(localized: "Voice Focus")
    case .bassBoost: return String(localized: "Bass Boost")
    case .trebleBoost: return String(localized: "Treble Boost")
    case .custom: return String(localized: "Custom")
    }
  }

  var systemImage: String {
    switch self {
    case .flat: return "slider.horizontal.3"
    case .voiceFocus: return "person.wave.2"
    case .bassBoost: return "speaker.wave.1"
    case .trebleBoost: return "speaker.wave.3"
    case .custom: return "slider.vertical.3"
    }
  }

  /// Biquad-Kette für diese Preset. Reihenfolge = kaskadierungs-Reihenfolge.
  /// `.custom` hat keine feste Kette, die liefert `AudioEQBands.filters(gains:)`.
  var filters: [AudioEQBiquadFilter] {
    switch self {
    case .flat, .custom:
      return []
    case .voiceFocus:
      return [
        .init(type: .highPass, frequency: 80, gain: 0, q: 0.707),
        .init(type: .peaking, frequency: 2500, gain: 4.0, q: 1.0),
        .init(type: .highShelf, frequency: 6000, gain: 3.0, q: 0.707),
      ]
    case .bassBoost:
      return [
        .init(type: .lowShelf, frequency: 100, gain: 6.0, q: 0.707),
      ]
    case .trebleBoost:
      return [
        .init(type: .highShelf, frequency: 5000, gain: 5.0, q: 0.707),
      ]
    }
  }

  /// Gespeicherte Preset aus UserDefaults laden (Default `.flat`).
  static func loadSaved(key: String = "abstand_eq_preset") -> AudioEQPreset {
    guard let raw = UserDefaults.standard.string(forKey: key),
          let preset = AudioEQPreset(rawValue: raw) else { return .flat }
    return preset
  }
}

// MARK: - Frei einstellbare Bänder

/// Sechs Peak-Bänder des EQ-Panels. Auch außen keine Shelves: die erreichen an ihrer Eckfrequenz
/// nur die halbe Verstärkung, die Kurve läge dort weit neben dem Griff.
enum AudioEQBands {
  static let frequencies: [Double] = [80, 200, 500, 1500, 4000, 8000]
  /// Dezent genug für Sprache; der Processor begrenzt hart bei 0 dBFS und hat keinen Vorverstärker.
  static let maxGain: Double = 10
  static let gainStep: Double = 0.5
  private static let peakQ: Double = 1.0
  private static let defaultsKey = "abstand_eq_custom_gains"

  static var flatGains: [Double] { Array(repeating: 0, count: frequencies.count) }

  static func filters(gains: [Double]) -> [AudioEQBiquadFilter] {
    guard gains.count == frequencies.count else { return [] }
    return frequencies.indices.compactMap { index in
      guard gains[index] != 0 else { return nil }
      return AudioEQBiquadFilter(
        type: .peaking,
        frequency: frequencies[index],
        gain: gains[index],
        q: peakQ
      )
    }
  }

  static func loadSaved() -> [Double] {
    guard let saved = UserDefaults.standard.array(forKey: defaultsKey) as? [Double],
      saved.count == frequencies.count
    else { return flatGains }
    return saved.map { min(max($0, -maxGain), maxGain) }
  }

  static func save(_ gains: [Double]) {
    UserDefaults.standard.set(gains, forKey: defaultsKey)
  }

  /// Betragsgang der Kette in dB, für die Kurve im Panel. Bei `gain` 0 fällt ein Band aus der Kette.
  static func responseDB(
    filters: [AudioEQBiquadFilter],
    frequency: Double,
    sampleRate: Double = 44100
  ) -> Double {
    let w = 2.0 * .pi * frequency / sampleRate
    let cos1 = cos(w)
    let sin1 = sin(w)
    let cos2 = cos(2 * w)
    let sin2 = sin(2 * w)
    var db = 0.0
    for filter in filters {
      let c = AudioEQBiquadCoefficients.compute(filter: filter, sampleRate: sampleRate)
      let numRe = c.b0 + c.b1 * cos1 + c.b2 * cos2
      let numIm = -(c.b1 * sin1 + c.b2 * sin2)
      let denRe = 1 + c.a1 * cos1 + c.a2 * cos2
      let denIm = -(c.a1 * sin1 + c.a2 * sin2)
      let numerator = numRe * numRe + numIm * numIm
      let denominator = max(denRe * denRe + denIm * denIm, .leastNonzeroMagnitude)
      db += 10 * log10(max(numerator / denominator, 1e-12))
    }
    return db
  }
}

// MARK: - Biquad-Beschreibung

/// Ein Biquad-Filterabschnitt (Second-Order-Section) nach RBJ-Cookbook.
struct AudioEQBiquadFilter: Sendable {
  enum Kind: Sendable {
    case lowPass
    case highPass
    case peaking
    case lowShelf
    case highShelf
  }

  let type: Kind
  /// Eckfrequenz in Hz.
  let frequency: Double
  /// Verstärkung in dB (für peaking/lowShelf/highShelf).
  let gain: Double
  /// Güte (bandwidth).
  let q: Double
}

/// Berechnete Biquad-Koeffizienten (Direkt-Form-I, normalisiert auf a0=1).
/// y[n] = b0*x[n] + b1*x[n-1] + b2*x[n-2] - a1*y[n-1] - a2*y[n-2]
struct AudioEQBiquadCoefficients {
  let b0: Double
  let b1: Double
  let b2: Double
  let a1: Double
  let a2: Double

  /// RBJ-Cookbook-Formeln bei gegebener Sample-Rate.
  static func compute(filter: AudioEQBiquadFilter, sampleRate: Double) -> AudioEQBiquadCoefficients {
    let sr = max(sampleRate, 1.0)
    let w0 = 2.0 * .pi * filter.frequency / sr
    let cosW0 = cos(w0)
    let sinW0 = sin(w0)
    let A = pow(10.0, filter.gain / 40.0)
    let alpha = sinW0 / (2.0 * max(filter.q, 0.0001))

    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a0 = 1.0, a1 = 0.0, a2 = 0.0

    switch filter.type {
    case .lowPass:
      b0 = (1 - cosW0) / 2
      b1 = 1 - cosW0
      b2 = (1 - cosW0) / 2
      a0 = 1 + alpha
      a1 = -2 * cosW0
      a2 = 1 - alpha
    case .highPass:
      b0 = (1 + cosW0) / 2
      b1 = -(1 + cosW0)
      b2 = (1 + cosW0) / 2
      a0 = 1 + alpha
      a1 = -2 * cosW0
      a2 = 1 - alpha
    case .peaking:
      b0 = 1 + alpha * A
      b1 = -2 * cosW0
      b2 = 1 - alpha * A
      a0 = 1 + alpha / A
      a1 = -2 * cosW0
      a2 = 1 - alpha / A
    case .lowShelf:
      let sqrtA = sqrt(A)
      b0 = A * ((A + 1) - (A - 1) * cosW0 + 2 * sqrtA * alpha)
      b1 = 2 * A * ((A - 1) - (A + 1) * cosW0)
      b2 = A * ((A + 1) - (A - 1) * cosW0 - 2 * sqrtA * alpha)
      a0 = (A + 1) + (A - 1) * cosW0 + 2 * sqrtA * alpha
      a1 = -2 * ((A - 1) + (A + 1) * cosW0)
      a2 = (A + 1) + (A - 1) * cosW0 - 2 * sqrtA * alpha
    case .highShelf:
      let sqrtA = sqrt(A)
      b0 = A * ((A + 1) + (A - 1) * cosW0 + 2 * sqrtA * alpha)
      b1 = -2 * A * ((A - 1) + (A + 1) * cosW0)
      b2 = A * ((A + 1) + (A - 1) * cosW0 - 2 * sqrtA * alpha)
      a0 = (A + 1) - (A - 1) * cosW0 + 2 * sqrtA * alpha
      a1 = 2 * ((A - 1) - (A + 1) * cosW0)
      a2 = (A + 1) - (A - 1) * cosW0 - 2 * sqrtA * alpha
    }

    return .init(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
  }
}

// MARK: - Lautstärke angleichen

/// Laufender Zustand des Angleichers, alle Kanäle gemeinsam (das Stereobild bleibt stehen).
nonisolated struct AudioLevelerState {
  /// Mittlere Leistung der letzten Sekundenbruchteile.
  var power: Double = 0
  /// Aktueller Pegelausgleich in dB.
  var gainDB: Double = 0
  /// Dämpfung des Begrenzers, 1 = keine.
  var limiter: Double = 1
}

/// Hebt leise Sprache an und nimmt laute zurück: langsamer Pegelausgleich auf einen Zielpegel,
/// danach ein Begrenzer gegen Spitzen. Pausen und Rauschen werden nicht hochgezogen.
nonisolated struct AudioLevelerSettings {
  private static let targetDB: Double = -19
  private static let maxBoostDB: Double = 12
  private static let maxCutDB: Double = 10
  /// Darunter ist es Pause oder Rauschen: Ausgleich stehen lassen.
  private static let gateDB: Double = -48
  private static let ceiling: Double = 0.89
  /// Der Ausgleich wird blockweise gerechnet, der Verlauf dazwischen linear.
  private static let blockFrames = 64

  private let powerCoefficient: Double
  private let boostStepDB: Double
  private let cutStepDB: Double
  private let limiterRelease: Double

  init(sampleRate: Double) {
    let rate = max(sampleRate, 8000)
    let block = Double(Self.blockFrames) / rate
    powerCoefficient = 1 - exp(-block / 0.4)
    // Lauter darf es nur langsam werden (6 dB/s), leiser schnell (30 dB/s).
    boostStepDB = 6 * block
    cutStepDB = 30 * block
    limiterRelease = 1 - exp(-1 / (0.12 * rate))
  }

  /// Keine Allokation, kein Lock: läuft im Render-Callback.
  func process(
    buffers: UnsafeMutableAudioBufferListPointer, channelCount: Int, frames: Int,
    state: inout AudioLevelerState
  ) {
    guard channelCount > 0 else { return }
    var start = 0
    while start < frames {
      let count = min(Self.blockFrames, frames - start)
      var sum = 0.0
      for channel in 0..<channelCount {
        guard let data = buffers[channel].mData?.assumingMemoryBound(to: Float.self) else { continue }
        for frame in start..<(start + count) {
          let value = Double(data[frame])
          sum += value * value
        }
      }
      let power = sum / Double(count * channelCount)
      state.power += (power - state.power) * powerCoefficient
      let levelDB = 10 * log10(max(state.power, 1e-10))
      let previousGain = pow(10, state.gainDB / 20)
      if levelDB > Self.gateDB {
        let wanted = min(max(Self.targetDB - levelDB, -Self.maxCutDB), Self.maxBoostDB)
        let change = min(max(wanted - state.gainDB, -cutStepDB), boostStepDB)
        state.gainDB += change
      }
      let gain = pow(10, state.gainDB / 20)
      let slope = (gain - previousGain) / Double(count)
      for offset in 0..<count {
        let frame = start + offset
        let current = previousGain + slope * Double(offset + 1)
        var peak = 0.0
        for channel in 0..<channelCount {
          guard let data = buffers[channel].mData?.assumingMemoryBound(to: Float.self) else { continue }
          peak = max(peak, abs(Double(data[frame])) * current)
        }
        let allowed = peak > Self.ceiling ? Self.ceiling / peak : 1
        if allowed < state.limiter {
          state.limiter = allowed
        } else {
          state.limiter += (1 - state.limiter) * limiterRelease
          // Beim Lösen nie über die Grenze.
          if state.limiter > allowed { state.limiter = allowed }
        }
        let factor = Float(current * state.limiter)
        for channel in 0..<channelCount {
          guard let data = buffers[channel].mData?.assumingMemoryBound(to: Float.self) else { continue }
          data[frame] *= factor
        }
      }
      start += count
    }
  }
}

// MARK: - DSP-Prozessor

/// Biquad-Kaskade pro Kanal mit Zustandsspeicher (Direct-Form-II transposed).
/// Realtime-sicher: `process` blockiert nie und gibt keinen Speicher frei. Der Wechsel der
/// Konfiguration läuft über ein Unfair-Lock, das `process` nur per Try-Lock nimmt — ist es
/// gerade belegt (Main tauscht), rendert der Callback mit dem zuletzt aktiven Snapshot weiter.
/// Eine abgelöste Konfiguration wird erst beim nächsten `configure` (Main/Pipeline) freigegeben,
/// nie auf dem Audio-Thread.
final class AudioEQProcessor {
  /// Unveränderliche Biquad-Koeffizienten-Tabelle + kanalbezogener Zustandspuffer.
  /// Die Zustände beschreibt nur der Render-Thread (und `copyStates` beim Tausch unter dem Lock).
  private final class Configuration {
    let coefficients: [AudioEQBiquadCoefficients]
    /// [Kanal][Stage] — Direct-Form-II-transposed-Zustände. Feste Puffer, keine Reallokation.
    let states: UnsafeMutablePointer<StageState>
    let stageCount: Int
    let channelCount: Int
    /// Lautstärke angleichen; `nil` = aus.
    let leveler: AudioLevelerSettings?

    init(coefficients: [AudioEQBiquadCoefficients], channelCount: Int, leveler: AudioLevelerSettings? = nil) {
      self.leveler = leveler
      self.coefficients = coefficients
      self.stageCount = coefficients.count
      self.channelCount = channelCount
      let count = max(1, channelCount) * max(1, coefficients.count)
      states = .allocate(capacity: count)
      states.initialize(repeating: StageState(), count: count)
    }

    deinit {
      states.deinitialize(count: max(1, channelCount) * max(1, stageCount))
      states.deallocate()
    }

    func copyStates(from other: Configuration) {
      guard stageCount == other.stageCount, channelCount == other.channelCount else { return }
      let count = max(1, channelCount) * max(1, stageCount)
      states.update(from: other.states, count: count)
    }
  }

  /// Zustand pro Biquad (Direct-Form-II transposed).
  struct StageState {
    var z1: Double = 0
    var z2: Double = 0
  }

  /// Übergabe zwischen `configure` (Main/Pipeline) und `process` (Render-Thread).
  /// `active` tauscht nur der Render-Thread; `pending` setzt nur `configure`; `retired` hält die
  /// abgelöste Konfiguration, bis `configure` sie abholt und außerhalb des Audio-Threads freigibt.
  private struct SwapState {
    var active: Configuration
    var pending: Configuration?
    var retired: Configuration?
  }

  private let swapState: OSAllocatedUnfairLock<SwapState>
  /// Fallback, wenn das Lock gerade belegt ist. Unretained: zeigt immer auf `swapState.active`
  /// (nur der Render-Thread ersetzt `active`, und er aktualisiert diesen Zeiger im selben Schritt),
  /// das Objekt lebt also mindestens so lange wie dieser Zeiger gilt.
  private var lastRendered: Unmanaged<Configuration>
  /// Nur der Render-Thread liest und schreibt.
  private var levelerState = AudioLevelerState()

  init() {
    let initial = Configuration(coefficients: [], channelCount: 2)
    lastRendered = Unmanaged.passUnretained(initial)
    swapState = OSAllocatedUnfairLock(uncheckedState: SwapState(active: initial))
  }

  /// Konfiguriert die Filterkette neu. Aufrufbar vom Main-Thread oder aus `prepare` (Audio-Pipeline,
  /// nicht der Render-Callback). Legt die neue Konfiguration nur bereit — übernommen wird sie im
  /// nächsten `process`. Freigaben (abgelöste bzw. nie übernommene Konfiguration) passieren hier.
  func configure(
    filters: [AudioEQBiquadFilter], sampleRate: Double, channelCount: Int, leveling: Bool = false
  ) {
    let coeffs = filters.map { AudioEQBiquadCoefficients.compute(filter: $0, sampleRate: sampleRate) }
    let newConfig = Configuration(coefficients: coeffs, channelCount: max(1, channelCount),
      leveler: leveling ? AudioLevelerSettings(sampleRate: sampleRate) : nil)
    let garbage = swapState.withLockUnchecked { state -> (Configuration?, Configuration?) in
      let dropped = (state.retired, state.pending)
      state.retired = nil
      state.pending = newConfig
      return dropped
    }
    // Erst nach dem Lock loslassen — `deinit` soll den Render-Thread nicht aufhalten.
    withExtendedLifetime(garbage) {}
  }

  /// Verarbeitet deinterleaved Float32-Puffer (ein `AudioBuffer` pro Kanal, wie `MTAudioProcessingTap`).
  func process(buffers: UnsafeMutableAudioBufferListPointer, frameCount: AVAudioFrameCount) {
    // Try-Lock: blockiert nie. Liegt eine neue Konfiguration bereit, Filterzustände übernehmen
    // (memcpy, keine Allokation) und die alte nach `retired` schieben — freigegeben wird sie in `configure`.
    let fresh = swapState.withLockIfAvailableUnchecked { state -> Unmanaged<Configuration> in
      if let next = state.pending, state.retired == nil {
        if next.stageCount > 0 { next.copyStates(from: state.active) }
        state.retired = state.active
        state.active = next
        state.pending = nil
      }
      return Unmanaged.passUnretained(state.active)
    }
    if let fresh { lastRendered = fresh }
    // Unretained lesen: kein Release auf dem Audio-Thread; das Objekt hält `swapState.active`.
    let config = lastRendered.takeUnretainedValue()
    let stages = config.stageCount
    guard stages > 0 || config.leveler != nil else {
      levelerState = AudioLevelerState()
      return
    }
    let frames = Int(frameCount)
    guard frames > 0 else { return }
    let channelCount = min(buffers.count, config.channelCount)
    defer {
      if let leveler = config.leveler {
        leveler.process(buffers: buffers, channelCount: channelCount, frames: frames, state: &levelerState)
      } else {
        levelerState = AudioLevelerState()
      }
    }
    guard stages > 0 else { return }

    for ch in 0..<channelCount {
      guard let data = buffers[ch].mData else { continue }
      let buffer = data.assumingMemoryBound(to: Float.self)
      let base = ch * stages
      for frame in 0..<frames {
        var sample = Double(buffer[frame])
        for stage in 0..<stages {
          let c = config.coefficients[stage]
          let sPtr = config.states.advanced(by: base + stage)
          // Direct-Form-II transposed (RBJ):
          //   y  = b0*x + z1
          //   z1 = b1*x - a1*y + z2
          //   z2 = b2*x - a2*y
          let y = c.b0 * sample + sPtr.pointee.z1
          sPtr.pointee.z1 = c.b1 * sample - c.a1 * y + sPtr.pointee.z2
          sPtr.pointee.z2 = c.b2 * sample - c.a2 * y
          sample = y
        }
        // Soft-Clip gegen gelegentliche Übersteuerung durch Shelving-Boosts.
        if sample > 1.0 { sample = 1.0 }
        else if sample < -1.0 { sample = -1.0 }
        buffer[frame] = Float(sample)
      }
    }
  }

}

// MARK: - MTAudioProcessingTap Factory

/// Hält Processor + Filterkette zusammen, damit die C-Callbacks keinen Swift-Kontext capturen müssen.
/// Preset-Wechsel sind live (ohne Tap-Rebuild) möglich — `reconfigure` tauscht nur die Filter,
/// der Tap und sein Audio-Render-Pfad bleiben unangetastet (verhindert Race/Crash beim Swappen
/// des `audioMix` während der Audio-Realtime-Thread läuft).
final class AudioEQTapContext {
  let processor: AudioEQProcessor
  /// Audio-Thread (`prepare`) und Main (`reconfigure`) greifen zu, daher das Lock.
  private let filters: OSAllocatedUnfairLock<[AudioEQBiquadFilter]>
  /// Letzte bekannte Sample-Rate aus `prepare`-Callback. Für Live-Reconfigure gebraucht.
  private var lastSampleRate: Double = 44100
  /// Letzte bekannte Kanalzahl aus `prepare`/`process`. Für Live-Reconfigure gebraucht.
  private var lastChannelCount: Int = 2

  /// Nur Main schreibt, `prepare` liest: wie die Filter hinter dem Lock.
  private let leveling: OSAllocatedUnfairLock<Bool>

  init(processor: AudioEQProcessor, filters: [AudioEQBiquadFilter], leveling: Bool) {
    self.processor = processor
    self.leveling = OSAllocatedUnfairLock(initialState: leveling)
    self.filters = OSAllocatedUnfairLock(initialState: filters)
  }

  /// Wird aus `prepare`-Callback aufgerufen — initialisiert Processor mit Sample-Rate + Kanälen.
  func prepare(processingFormat: UnsafePointer<AudioStreamBasicDescription>) {
    lastSampleRate = processingFormat.pointee.mSampleRate
    lastChannelCount = Int(processingFormat.pointee.mChannelsPerFrame)
    processor.configure(
      filters: filters.withLock { $0 }, sampleRate: lastSampleRate, channelCount: lastChannelCount,
      leveling: leveling.withLock { $0 })
  }

  func setLeveling(_ enabled: Bool) {
    leveling.withLock { $0 = enabled }
    reconfigure(filters: filters.withLock { $0 })
  }

  /// Live-Wechsel — nur Filterkoeffizienten tauschen; übernommen im nächsten Render-Callback.
  func reconfigure(filters newFilters: [AudioEQBiquadFilter]) {
    filters.withLock { $0 = newFilters }
    processor.configure(
      filters: newFilters, sampleRate: lastSampleRate, channelCount: lastChannelCount,
      leveling: leveling.withLock { $0 })
  }
}

/// Erzeugt einen `MTAudioProcessingTap`, der rohe PCM-Samples durch einen `AudioEQProcessor` leitet.
///
/// Lifecycle: Das `init`-Callback retained den Context (`passRetained`) und speichert ihn als
/// Tap-Storage. Das `finalize`-Callback releast ihn wieder. Damit hat der Tap eine EIGENE
/// ARC-Referenz — der PlaybackController darf seinen `eqTapContext` jederzeit auf `nil` setzen,
/// ohne dass der Audio-Realtime-Thread ins Leere greift (use-after-free-Wurzel behoben).
enum AudioEQTapFactory {

  /// Erzeugt einen Tap. Der Context wird vom Tap retained — Aufrufer darf seine eigene Ref
  /// nach dem Erzeugen freigeben.
  static func makeTap(context: AudioEQTapContext) -> MTAudioProcessingTap? {
    let clientPtr = Unmanaged.passRetained(context).toOpaque()

    var callbacks = MTAudioProcessingTapCallbacks(
      version: kMTAudioProcessingTapCallbacksVersion_0,
      clientInfo: clientPtr,
      init: { _, clientInfo, tapStorageOut in
        // Storage = clientInfo (retained) — Tap hält eigene Ref, Audio-Thread sicher.
        tapStorageOut.pointee = clientInfo
      },
      finalize: { tap in
        // Tap wird freigegeben — mit ihm unsere retained Ref auf den Context.
        let raw = MTAudioProcessingTapGetStorage(tap)
        Unmanaged<AudioEQTapContext>.fromOpaque(raw).release()
      },
      prepare: { tap, _, processingFormat in
        let raw = MTAudioProcessingTapGetStorage(tap)
        let ctx = Unmanaged<AudioEQTapContext>.fromOpaque(raw).takeUnretainedValue()
        ctx.prepare(processingFormat: processingFormat)
      },
      unprepare: { _ in },
      process: { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
        let raw = MTAudioProcessingTapGetStorage(tap)
        let ctx = Unmanaged<AudioEQTapContext>.fromOpaque(raw).takeUnretainedValue()

        // WICHTIG: Die Buffer-Zeiger in `bufferListInOut` sind beim Aufruf NULL. Erst
        // `MTAudioProcessingTapGetSourceAudio` füllt sie mit den Quell-Frames (system-owned,
        // nur während des Callbacks gültig). Ohne diesen Aufruf liefert der Player stumm.
        var sourceFlags: MTAudioProcessingTapFlags = 0
        var sourceFrames: CMItemCount = 0
        let status = MTAudioProcessingTapGetSourceAudio(
          tap,
          numberFrames,
          bufferListInOut,
          &sourceFlags,
          nil,
          &sourceFrames
        )
        guard status == noErr else {
          numberFramesOut.pointee = 0
          return
        }

        // In-place Verarbeitung der gelieferten Quell-Frames. MTAudioProcessingTap liefert
        // deinterleaved Float32 — pro Buffer ein Kanal.
        let frames = AVAudioFrameCount(sourceFrames)
        if frames > 0 {
          let buffers = UnsafeMutableAudioBufferListPointer(bufferListInOut)
          if buffers.count > 0 {
            ctx.processor.process(buffers: buffers, frameCount: frames)
          }
        }

        // StartOfStream/EndOfStream-Flags durchreichen.
        flagsOut.pointee = sourceFlags
        numberFramesOut.pointee = sourceFrames
      }
    )

    var tapRef: MTAudioProcessingTap?
    let status = withUnsafePointer(to: &callbacks) { cbPtr -> OSStatus in
      MTAudioProcessingTapCreate(
        kCFAllocatorDefault,
        cbPtr,
        kMTAudioProcessingTapCreationFlag_PostEffects,
        &tapRef
      )
    }
    // Bei Misserfolg müssen wir die oben retained Ref wieder freigeben.
    if status != noErr || tapRef == nil {
      Unmanaged<AudioEQTapContext>.fromOpaque(clientPtr).release()
    }
    guard status == noErr, let tap = tapRef else {
      os_log(.error, "EQ-Tap-Erzeugung fehlgeschlagen: %{public}d", status)
      return nil
    }
    return tap
  }
}
