import SwiftUI

// MARK: - Model

struct PlayerTranscriptLine: Identifiable, Equatable {
  let id: String
  let words: [PlayerTranscriptWord]
  let globalStart: Double
  let globalEnd: Double

  var spokenWords: [PlayerTranscriptWord] {
    words.filter { !$0.isWhitespaceOnly }
  }
}



struct PlayerTeleprompterLayout: Equatable {
  let slotHeight: CGFloat
  let lineSpacing: CGFloat
  let fontSize: CGFloat
  /// Immer gerenderte Zeilen (Mitte ± Puffer); sichtbar nur der Container-Ausschnitt.
  let renderedLineCount: Int

  var linesBeforeCenter: Int { (renderedLineCount - 1) / 2 }
  var rowStride: CGFloat { slotHeight + lineSpacing }
  /// Volle Stack-Höhe — kann größer als der sichtbare Viewport sein (Clipping).
  var stackHeight: CGFloat {
    CGFloat(renderedLineCount) * slotHeight
      + CGFloat(max(0, renderedLineCount - 1)) * lineSpacing
  }

  var transcriptFont: Font { .system(size: fontSize, weight: .bold) }
}

enum PlayerTeleprompterMetrics {
  /// Schriftgröße: so viele Zeilen passen in die kompakte Kartenhöhe.
  static let collapsedVisibleLineCount = 9
  /// Immer gerendert (Mitte ±10); Expand zeigt mehr durch größeren Container + Clip.
  static let renderedLinesBeforeCenter = 10
  static var renderedLineCount: Int { renderedLinesBeforeCenter * 2 + 1 }
  /// Innenabstand Text ↔ Kartenrand.
  static let cardContentPadding: CGFloat = 14
  static let defaultLineSpacing: CGFloat = 0
  /// Zeilenhöhe für .bold (sonst wird Text im Slot abgeschnitten).
  static let lineHeightFactor: CGFloat = 1.22
  /// Gegenüber der Karten-Fit-Berechnung etwas kleiner.
  static let fontSizeReduction: CGFloat = 4
  static let defaultFontSize: CGFloat = 24
  static let minFontSize: CGFloat = 14
  static let maxFontSize: CGFloat = 34
  static let fontSizeStep: CGFloat = 2
  static let fontSizeStorageKey = "abstand_teleprompter_font_size"
  /// Zeilen außerhalb des aktiven Absatzes (symmetrisch ausgeblendet).
  static let inactiveLineTextOpacity: CGFloat = 0.32
  /// Übrige Zeilen des aktiven Absatzes — zwischen aktiver Zeile und Rest.
  static let activeParagraphLineTextOpacity: CGFloat = 0.58
  /// Noch nicht gesprochene Wörter der aktiven Zeile; gesprochene stehen in voller Tinte.
  /// Nur Deckkraft, kein Gewichtswechsel — die Zeilenbreite darf sich nicht ändern.
  static let upcomingWordTextOpacity: CGFloat = 0.72

  static func clampFontSize(_ size: CGFloat) -> CGFloat {
    min(maxFontSize, max(minFontSize, size))
  }

  static func savedFontSize() -> CGFloat? {
    let d = UserDefaults.standard
    guard d.object(forKey: fontSizeStorageKey) != nil else { return nil }
    return clampFontSize(CGFloat(d.double(forKey: fontSizeStorageKey)))
  }

  static func persistFontSize(_ size: CGFloat) {
    UserDefaults.standard.set(Double(clampFontSize(size)), forKey: fontSizeStorageKey)
  }

  /// Automatische Schriftgröße aus Kartenbreite (9 Zeilen Referenz).
  static func autoFontSize(sizingViewportHeight: CGFloat) -> CGFloat {
    let lineSpacing = defaultLineSpacing
    let sizingCount = CGFloat(collapsedVisibleLineCount)
    let gaps = sizingCount - 1
    let fitSize: CGFloat
    if sizingViewportHeight > gaps * lineSpacing {
      fitSize = (sizingViewportHeight - gaps * lineSpacing) / (sizingCount * lineHeightFactor)
    } else {
      fitSize = defaultFontSize + fontSizeReduction
    }
    return clampFontSize(fitSize - fontSizeReduction)
  }

  static var defaultLayout: PlayerTeleprompterLayout {
    layout(sizingViewportHeight: 300)
  }

  /// Nutzer-Schriftgröße schlägt Auto-Fit; persistiert in UserDefaults.
  static func layout(sizingViewportHeight: CGFloat, userFontSize: CGFloat? = nil) -> PlayerTeleprompterLayout {
    let lineSpacing = defaultLineSpacing
    let resolvedSize: CGFloat
    if let userFontSize {
      resolvedSize = clampFontSize(userFontSize)
    } else if let saved = savedFontSize() {
      resolvedSize = saved
    } else {
      resolvedSize = autoFontSize(sizingViewportHeight: sizingViewportHeight)
    }
    let fontSize = resolvedSize
    let slotHeight = ceil(fontSize * lineHeightFactor)
    return PlayerTeleprompterLayout(
      slotHeight: slotHeight,
      lineSpacing: lineSpacing,
      fontSize: fontSize,
      renderedLineCount: renderedLineCount
    )
  }

  /// +/- am Player: aktuelle Größe (gespeichert oder Auto) anpassen und cachen.
  static func bumpFontSize(
    delta: CGFloat,
    sizingViewportHeight: CGFloat,
    storedFontSize: CGFloat?
  ) -> CGFloat {
    let current = storedFontSize.map(clampFontSize) ?? autoFontSize(sizingViewportHeight: sizingViewportHeight)
    let next = clampFontSize(current + delta)
    persistFontSize(next)
    return next
  }

  /// Zeichen pro Teleprompter-Zeile aus verfügbarer Breite.
  static func characterLimit(forContentWidth width: CGFloat, layout: PlayerTeleprompterLayout) -> Int {
    guard width > 1 else { return 42 }
    let charWidth = layout.fontSize * 0.56
    return max(12, Int(floor(width / charWidth)))
  }
}

/// Freies Blättern im Teleprompter: `line` ist die Zeile (mit Bruchteil) in der Mitte. Solange das
/// gilt, folgt der Text nicht der Wiedergabe.
struct PlayerTeleprompterBrowse: Equatable {
  enum Motion: Equatable {
    case resting
    /// Auslaufen nach dem Loslassen (Zeilen pro Sekunde).
    case coasting(since: Date, velocity: Double)
    /// Zurück zur Wiedergabe gleiten.
    case returning(since: Date)
  }

  var line: Double
  var motion: Motion = .resting

  /// Abklingzeit des Auslaufens — wie bei den Listen des Systems.
  static let coastTimeConstant: Double = 0.325
  static let returnDuration: Double = 0.35
  /// So lange nach der letzten Berührung bleibt der Text stehen, dann folgt er wieder.
  static let idleSeconds: Double = 10

  var isMoving: Bool { motion != .resting }

  /// Dauer, bis vom Auslaufen nur noch ein Hundertstel einer Zeile übrig ist.
  static func coastDuration(velocity: Double) -> Double {
    coastTimeConstant * log(max(1, abs(velocity) * coastTimeConstant / 0.01))
  }

  /// Läuft der Text noch sichtbar aus? Das kaum merkliche Ende zählt nicht, sonst verschluckt es
  /// ein Antippen.
  func isCoastingVisibly(at date: Date) -> Bool {
    guard case .coasting(let since, let velocity) = motion else { return false }
    let t = max(0, date.timeIntervalSince(since))
    return abs(velocity) * exp(-t / Self.coastTimeConstant) > 2
  }

  /// Zeile in der Mitte zum Zeitpunkt `date`; `live` = Zeile der Wiedergabe.
  func position(at date: Date, live: Double, lineCount: Int) -> Double {
    switch motion {
    case .resting:
      return Self.clamped(line, lineCount: lineCount)
    case .coasting(let since, let velocity):
      let t = max(0, date.timeIntervalSince(since))
      let travel = velocity * Self.coastTimeConstant * (1 - exp(-t / Self.coastTimeConstant))
      return Self.clamped(line + travel, lineCount: lineCount)
    case .returning(let since):
      let x = min(1, max(0, date.timeIntervalSince(since) / Self.returnDuration))
      return line + (live - line) * x * x * (3 - 2 * x)
    }
  }

  static func clamped(_ line: Double, lineCount: Int) -> Double {
    min(Double(max(0, lineCount - 1)), max(0, line))
  }
}

// MARK: - View

struct PlayerLiveTranscriptPanelView: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.appearanceThemeRevision) private var themeRevision
  @ObservedObject var player: PlaybackController
  @ObservedObject var transcription: PlayerLiveTranscriptionController
  /// Volle Kartenhöhe/-breite (Cover 1:1); sonst Standardmaße.
  var viewportSize: CGSize?
  /// Gespeicherte Nutzer-Schriftgröße (nil = Auto-Fit bzw. noch kein Override).
  var userFontSize: CGFloat?

  /// Nutzer blättert frei; `nil` = der Text folgt der Wiedergabe.
  @State private var browse: PlayerTeleprompterBrowse?
  /// Zeile in der Mitte zu Beginn der laufenden Ziehbewegung.
  @State private var dragStartLine: Double?
  @GestureState private var isDragging = false
  /// Zeit der Zeile in der Mitte — hält die Stelle, wenn sich der Zeilenumbruch ändert.
  @State private var browseAnchorTime: Double?
  @State private var browseTask: Task<Void, Never>?
  /// In der Pause steht der Bildtakt still; ein Sprung zeichnet trotzdem neu.
  @State private var seekRevision = 0

  private var livePlaybackTime: Double { player.liveGlobalPlaybackPosition }

  private var teleprompterLayout: PlayerTeleprompterLayout {
    guard let viewportSize, viewportSize.height > 0 else {
      return PlayerTeleprompterMetrics.defaultLayout
    }
    // Schrift wie im quadratischen Cover (Breite), Stack höher als Viewport → Clip zeigt mehr im Expand.
    let sizingHeight = max(viewportSize.width, 1)
    return PlayerTeleprompterMetrics.layout(
      sizingViewportHeight: sizingHeight,
      userFontSize: userFontSize
    )
  }

  var body: some View {
    let _ = themeRevision
    let _ = seekRevision
    return ZStack {
      if showsTeleprompterContent {
        // Pro Frame direkt die Player-Zeit — keine eigene Uhr, keine Extrapolation (Nachhängen).
        // In der Pause bewegt sich nichts, dann ruht auch der Bildtakt.
        TimelineView(
          .animation(minimumInterval: 1.0 / 60.0, paused: !player.isPlaying && browse?.isMoving != true)
        ) { _ in
          let displayTime = livePlaybackTime
          GeometryReader { geo in
            let layout = teleprompterLayout
            // Aktive Zeile (Mitte des Stacks) immer auf Viewport-Mitte — auch beim Start.
            let activeLineCenterY =
              CGFloat(layout.linesBeforeCenter) * layout.rowStride + layout.slotHeight / 2
            let yOffset = geo.size.height * 0.5 - activeLineCenterY

            teleprompterStack(at: displayTime)
              .frame(width: geo.size.width, alignment: .leading)
              .offset(y: yOffset)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .clipped()
        // Nur der sichtbare Ausschnitt nimmt Berührungen an, nicht die abgeschnittenen Zeilen.
        .contentShape(Rectangle())
        .simultaneousGesture(browseGesture)
        .accessibilityScrollAction(scrollForAccessibility)
        .background(SwipeToCloseExclusionArea())
        .background {
          GeometryReader { geo in
            Color.clear
              .onAppear { syncTeleprompterLayout(fromWidth: geo.size.width) }
              .onChange(of: geo.size.width) { _, width in
                syncTeleprompterLayout(fromWidth: width)
              }
          }
        }
      }

      if showsLoadingOverlay {
        teleprompterLoadingOverlay
      }

      if showsErrorOverlay, let error = transcription.errorMessage {
        teleprompterErrorOverlay(message: error, retry: restartSession)
      }

      if showsStalledOverlay {
        teleprompterErrorOverlay(
          message: PlayerLiveTranscriptionError.transcriptionProgressStalled.localizedDescription,
          retry: transcription.retryCurrentSpot)
      }

      if showsTeleprompterContent, let browse, !isReturning(browse) {
        backToPlaybackButton
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
          .transition(.opacity)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .sensoryFeedback(.selection, trigger: transcription.wordLookupSelection?.word.id) { _, new in new != nil }
    .onAppear {
      player.syncGlobalPositionFromPlayer()
      syncTeleprompterLayout()
    }
    .onDisappear { endBrowsing() }
    .onChange(of: transcription.isTeleprompterModeActive) { _, active in
      endBrowsing()
      if active { syncTeleprompterLayout() }
    }
    .onReceive(player.seekDidOccur) { seekRevision &+= 1 }
    .onChange(of: transcription.linesRevision) { _, _ in keepBrowsedSpot() }
    .onChange(of: isDragging) { _, dragging in
      // Auch wenn das System die Bewegung abbricht (dann kommt kein `onEnded`).
      if !dragging { dragStartLine = nil }
    }
    .onChange(of: player.isPlaying) { _, playing in
      if playing, let browse, !browse.isMoving, !isDragging { scheduleReturn() }
    }
    .onChange(of: viewportSize) { _, _ in
      syncTeleprompterLayout()
    }
    .onChange(of: userFontSize) { _, _ in
      syncTeleprompterLayout()
    }
  }

  private func syncTeleprompterLayout() {
    let width = viewportSize.map { max(0, $0.width) } ?? 0
    if width > 0 {
      transcription.updateTeleprompterContentWidth(width, layout: teleprompterLayout)
    }
  }

  private func syncTeleprompterLayout(fromWidth width: CGFloat? = nil) {
    let resolvedWidth = width ?? viewportSize.map { max(0, $0.width) } ?? 0
    if resolvedWidth > 0 {
      transcription.updateTeleprompterContentWidth(resolvedWidth, layout: teleprompterLayout)
    }
  }

  /// Fehlt der Text an der Abspielstelle, wird der alte ausgeblendet statt weiter so zu tun, als
  /// gehöre er zum Ton. Wer gerade blättert, liest ungestört weiter.
  private var showsTeleprompterContent: Bool {
    !transcription.transcriptLines.isEmpty && (transcription.spotState == .ready || browse != nil)
  }

  private var showsLoadingOverlay: Bool {
    transcription.isTeleprompterModeActive
      && !showsTeleprompterContent
      && !showsStalledOverlay
      && transcription.errorMessage == nil
  }

  private var showsStalledOverlay: Bool {
    transcription.isTeleprompterModeActive
      && !showsTeleprompterContent
      && transcription.spotState == .unavailable
      && transcription.errorMessage == nil
  }

  private var showsErrorOverlay: Bool {
    // Auch nach automatischem Modus-Ende kurz sichtbar bleiben, damit „Try again“ erreichbar ist.
    !showsTeleprompterContent && transcription.errorMessage != nil
  }

  private var teleprompterLoadingOverlay: some View {
    AbstandLabeledLoadingState(text: loadingHintText)
  }

  private func restartSession() {
    Task { @MainActor in
      await transcription.disable()
      await transcription.startTeleprompterMode(player: player)
    }
  }

  private func teleprompterErrorOverlay(message: String, retry: @escaping () -> Void) -> some View {
    VStack(spacing: AppTheme.Layout.screenPadding) {
      Text(message)
        .font(.subheadline)
        .foregroundStyle(AppTheme.danger)
        .multilineTextAlignment(.center)
      Button(String(localized: "Try again", comment: "Live transcript retry"), action: retry)
        .buttonStyle(AbstandProminentButtonStyle())
    }
    .padding(.horizontal, AppTheme.Layout.overlayPadding)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var loadingHintText: String {
    if transcription.modelDownloadProgress != nil {
      return String(localized: "Downloading speech model…", comment: "Live transcript placeholder")
    }
    if transcription.isPreparing {
      return String(localized: "Preparing transcript…", comment: "Live transcript placeholder")
    }
    return String(localized: "Transcribing audio…", comment: "Live transcript placeholder")
  }

  // MARK: Blättern

  private var browseGesture: some Gesture {
    DragGesture(minimumDistance: 8)
      .updating($isDragging) { _, dragging, _ in dragging = true }
      .onChanged { value in
        let start = dragStartLine ?? centeredLine()
        if dragStartLine == nil {
          dragStartLine = start
          browseTask?.cancel()
        }
        rest(at: start - value.translation.height / teleprompterLayout.rowStride)
      }
      .onEnded { value in
        dragStartLine = nil
        coast(velocity: -value.velocity.height / teleprompterLayout.rowStride)
      }
  }

  /// Zeile, die gerade in der Mitte steht.
  private func centeredLine() -> Double {
    let live = transcription.fractionalActiveLinePosition(at: livePlaybackTime)
    let count = transcription.transcriptLines.count
    return browse?.position(at: Date(), live: live, lineCount: count)
      ?? PlayerTeleprompterBrowse.clamped(live, lineCount: count)
  }

  private func rest(at line: Double) {
    let lines = transcription.transcriptLines
    guard !lines.isEmpty else { return }
    let clamped = PlayerTeleprompterBrowse.clamped(line, lineCount: lines.count)
    browse = PlayerTeleprompterBrowse(line: clamped)
    browseAnchorTime = lines[Int(clamped)].globalStart
  }

  private func coast(velocity: Double) {
    guard browse != nil else { return }
    guard abs(velocity) > 1 else {
      scheduleReturn()
      return
    }
    browse?.motion = .coasting(since: Date(), velocity: velocity)
    browseTask?.cancel()
    browseTask = Task { @MainActor in
      try? await Task.sleep(for: .seconds(PlayerTeleprompterBrowse.coastDuration(velocity: velocity)))
      guard !Task.isCancelled else { return }
      rest(at: centeredLine())
      scheduleReturn()
    }
  }

  /// Beim Hören kehrt der Text nach einer Weile von selbst zurück, in der Pause bleibt er stehen.
  private func scheduleReturn() {
    browseTask?.cancel()
    browseTask = Task { @MainActor in
      try? await Task.sleep(for: .seconds(PlayerTeleprompterBrowse.idleSeconds))
      guard !Task.isCancelled, player.isPlaying else { return }
      returnToPlayback()
    }
  }

  private func returnToPlayback() {
    guard browse != nil else { return }
    browse = PlayerTeleprompterBrowse(line: centeredLine(), motion: .returning(since: Date()))
    browseTask?.cancel()
    browseTask = Task { @MainActor in
      try? await Task.sleep(for: .seconds(PlayerTeleprompterBrowse.returnDuration))
      guard !Task.isCancelled else { return }
      browse = nil
      browseAnchorTime = nil
    }
  }

  private func endBrowsing() {
    browseTask?.cancel()
    browseTask = nil
    browse = nil
    browseAnchorTime = nil
    dragStartLine = nil
  }

  private func isReturning(_ browse: PlayerTeleprompterBrowse) -> Bool {
    if case .returning = browse.motion { return true }
    return false
  }

  /// Zeilen haben sich geändert (neuer Text davor, andere Schriftgröße, nächster Track): dieselbe
  /// Textstelle in der Mitte halten.
  private func keepBrowsedSpot() {
    guard let browse, !isReturning(browse), let anchor = browseAnchorTime else { return }
    let lines = transcription.transcriptLines
    guard let first = lines.first, let last = lines.last,
      anchor >= first.globalStart, anchor <= last.globalEnd
    else {
      endBrowsing()
      return
    }
    let shift = Double(transcription.activeLineIndex(at: anchor)) - floor(browse.line)
    guard shift != 0 else { return }
    self.browse?.line += shift
    if let start = dragStartLine { dragStartLine = start + shift }
  }

  private func jump(to word: PlayerTranscriptWord) {
    guard !isDragging else { return }
    // Antippen hält erst den auslaufenden Text an, wie in jeder Liste.
    if let browse, browse.isCoastingVisibly(at: Date()) {
      rest(at: centeredLine())
      scheduleReturn()
      return
    }
    if browse == nil {
      // Vom Ausgangspunkt aus zur neuen Stelle gleiten statt zu springen.
      rest(at: centeredLine())
    }
    // Eine Winzigkeit in das Wort hinein: Der Player rundet ab und stünde sonst noch auf dem vorigen.
    player.seek(global: word.globalStart + 0.01)
    returnToPlayback()
  }

  private func scrollForAccessibility(_ edge: Edge) {
    let page = Double(PlayerTeleprompterMetrics.collapsedVisibleLineCount - 1)
    switch edge {
    case .top: rest(at: centeredLine() - page)
    case .bottom: rest(at: centeredLine() + page)
    default: return
    }
    scheduleReturn()
  }

  private var backToPlaybackButton: some View {
    Button(action: returnToPlayback) {
      Label(
        String(localized: "Current position", comment: "Teleprompter: return to the spoken line"),
        systemImage: "arrow.uturn.backward")
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(model.appearancePalette.textPrimary)
        .padding(.horizontal, AppTheme.Layout.screenPadding)
        .frame(minHeight: 44)
        .background(model.appearancePalette.card, in: Capsule())
        .overlay { Capsule().strokeBorder(model.appearancePalette.textSecondary.opacity(0.42)) }
        .contentShape(Capsule())
    }
    .buttonStyle(.plain)
  }

  private func teleprompterStack(at time: Double) -> some View {
    let lines = transcription.transcriptLines
    let liveLine = transcription.fractionalActiveLinePosition(at: time)
    let fractionalLine = browse?.position(at: Date(), live: liveLine, lineCount: lines.count) ?? liveLine
    let centerIdx = Int(floor(fractionalLine))
    let progress = fractionalLine - floor(fractionalLine)
    let layout = teleprompterLayout
    let intraLineOffset = -CGFloat(progress) * layout.rowStride
    let paragraphs = transcription.transcriptParagraphIndices
    // Zeile und Wort: jeweils das letzte mit Start ≤ t — in Pausen bleibt die Markierung stehen.
    let wordHit = transcription.activeWordHit(at: time)
    let activeLineIndex =
      wordHit?.lineIndex ?? (lines.isEmpty ? centerIdx : transcription.activeLineIndex(at: time))
    let activeParagraph = paragraphs.indices.contains(activeLineIndex) ? paragraphs[activeLineIndex] : nil
    // Nur der Start des aktiven Worts geht in die Zeile ein — die Zeile ändert sich damit nur beim
    // Wortwechsel, nicht pro Frame.
    let spokenThroughStart = wordHit?.word.globalStart ?? -Double.infinity

    return VStack(alignment: .leading, spacing: layout.lineSpacing) {
      // Kennung ist die Zeile selbst, nicht ihr Platz auf dem Bildschirm: Sonst tauscht jeder
      // Zeilenwechsel die Wörter unter dem Finger aus und langes Drücken bricht beim Mitlaufen ab.
      ForEach(
        (centerIdx - layout.linesBeforeCenter)...(centerIdx + layout.linesBeforeCenter), id: \.self
      ) { lineIndex in
        Group {
          if lineIndex >= 0, lineIndex < lines.count {
            lineText(
              lines[lineIndex],
              emphasis: lineIndex == activeLineIndex
                ? .activeLine(spokenThroughStart: spokenThroughStart)
                : (paragraphs.indices.contains(lineIndex) && paragraphs[lineIndex] == activeParagraph
                  ? .activeParagraph : .inactive),
              layout: layout,
              lookupSelection: transcription.wordLookupSelection
            )
          } else {
            Text(" ")
              .font(layout.transcriptFont)
              .foregroundStyle(.clear)
          }
        }
        .frame(height: layout.slotHeight, alignment: .center)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .offset(y: intraLineOffset)
    .compositingGroup()
  }

  private func selectWordForLookup(_ word: PlayerTranscriptWord) {
    guard !word.isWhitespaceOnly, !isDragging else { return }
    let term = PlayerTranscriptWordLookup.normalizedTerm(from: word.text)
    guard !term.isEmpty else { return }
    transcription.wordLookupSelection = PlayerTranscriptWordLookupSelection(
      word: word,
      term: term,
      sourceLocale: transcription.transcriptionLocale
    )
  }

  @ViewBuilder
  private func lineText(
    _ line: PlayerTranscriptLine,
    emphasis: TeleprompterLineEmphasis,
    layout: PlayerTeleprompterLayout,
    lookupSelection: PlayerTranscriptWordLookupSelection?
  ) -> some View {
    HStack(spacing: 0) {
      ForEach(line.words) { word in
        let isSelected = lookupSelection?.word.id == word.id
        if word.isWhitespaceOnly {
          Text(word.text)
            .font(layout.transcriptFont)
            .foregroundStyle(.clear)
        } else {
          Text(word.text)
            .font(layout.transcriptFont)
            .foregroundStyle(wordColor(word, emphasis: emphasis, isSelected: isSelected))
            .underline(isSelected, color: AppTheme.accent)
            // Auch der Abstand zwischen den Zeilen trifft das nächste Wort.
            .contentShape(Rectangle().inset(by: -layout.lineSpacing / 2))
            .onTapGesture { jump(to: word) }
            // Der Text läuft unter dem ruhenden Finger weiter — das zählt sonst als Bewegung.
            .onLongPressGesture(minimumDuration: 0.4, maximumDistance: layout.rowStride * 2) {
              selectWordForLookup(word)
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(
              String(localized: "Plays from this word", comment: "Teleprompter word tap"))
            .accessibilityAction { jump(to: word) }
            .accessibilityAction(
              named: Text(String(localized: "Look up or translate this word", comment: "Teleprompter word action"))
            ) { selectWordForLookup(word) }
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .lineLimit(1)
  }

  private func wordColor(
    _ word: PlayerTranscriptWord,
    emphasis: TeleprompterLineEmphasis,
    isSelected: Bool
  ) -> Color {
    if isSelected { return AppTheme.accent }
    let opacity: CGFloat
    switch emphasis {
    case .activeLine(let spokenThroughStart):
      opacity = word.globalStart <= spokenThroughStart
        ? 1 : PlayerTeleprompterMetrics.upcomingWordTextOpacity
    case .activeParagraph:
      opacity = PlayerTeleprompterMetrics.activeParagraphLineTextOpacity
    case .inactive:
      opacity = PlayerTeleprompterMetrics.inactiveLineTextOpacity
    }
    return model.appearancePalette.textPrimary.opacity(opacity)
  }
}

/// Markierungsstufe einer Teleprompter-Zeile: aktive Zeile (Wörter bis zum aktiven in voller
/// Tinte), übrige Zeilen des aktiven Absatzes, Rest.
private enum TeleprompterLineEmphasis: Equatable {
  case activeLine(spokenThroughStart: Double)
  case activeParagraph
  case inactive
}
