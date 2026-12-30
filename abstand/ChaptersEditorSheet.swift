import SwiftUI

private enum ChapterPreviewRowMetrics {
  /// Feste Breite der Kapitel-Indexspalte (rechtsbündige Nummerierung).
  static let indexColumnWidth: CGFloat = 24
}

/// Kapitel-Editor-Sheet: Audible-Kapitel-Lookup via Audnexus (`GET /api/search/chapters`),
/// Vorschau inkl. „Branding entfernen"-Option, Apply via `POST /api/items/:id/chapters`.
/// Vollständige Übernahme von Zeiten + Titeln (keine manuelle Einzeledit). Admin/Root-only.
/// Chrome (Sektionen, Karten, Felder): `MetadataSheetComponents` — gleiche Sprache wie Buch-Detail.
struct ChaptersEditorSheet: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.dismiss) private var dismiss

  let itemId: String
  /// ASIN aus Buch-Metadaten (Prefill).
  let currentASIN: String?
  /// Medien-Gesamtdauer in Sekunden — Fallback für das `end` des letzten Kapitels.
  let mediaDuration: Double?
  /// Buchsprache aus den Metadaten — Vorauswahl der Audible-Region.
  var bookLanguage: String?

  // Lookup-State
  @State private var asinInput: String = ""
  @State private var region: String = "us"
  /// Nur einmal vorwählen: eine spätere Auswahl des Nutzers darf `onAppear` nicht überschreiben.
  @State private var didPreselectRegion = false
  @State private var response: ABSAudibleChaptersResponse?
  @State private var isSearching = false
  @State private var lookupError: String?

  // Apply-State
  @State private var removeBranding = false
  @State private var isApplying = false
  @State private var applyError: String?

  /// Verfügbare Audible-Regionen (Lowercase für API, Display uppercase).
  private let regions: [(value: String, label: String)] = [
    ("us", "US"), ("gb", "UK"), ("de", "DE"), ("ca", "CA"), ("au", "AU"),
    ("fr", "FR"), ("jp", "JP"), ("it", "IT"), ("in", "IN"), ("es", "ES"),
  ]

  private var palette: AppColorPalette { model.appearancePalette }

  var body: some View {
    NavigationStack {
      MetadataSheetScrollScreen {
        lookupSection
        resultsSection
      }
      .navigationTitle(String(localized: "Edit chapters.sheet", defaultValue: "Edit chapters", comment: "Sheet title, keep it short: shares the bar with two buttons"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        if response?.chapters.isEmpty == false {
          ToolbarItem(placement: .confirmationAction) {
            Button("Apply") { Task { await applyChapters() } }
              .disabled(isApplying)
          }
        }
      }
      .onAppear { prefetchASIN() }
      .alert("Apply failed", isPresented: applyErrorAlertPresented) {
        Button("OK", role: .cancel) { applyError = nil }
      } message: {
        Text(applyError ?? "")
      }
    }
    .presentationDetents([.large])
  }

  private var applyErrorAlertPresented: Binding<Bool> {
    Binding(
      get: { applyError != nil },
      set: { if !$0 { applyError = nil } }
    )
  }

  // MARK: Lookup

  @ViewBuilder
  private var lookupSection: some View {
    MetadataSheetSection(title: String(localized: "Lookup")) {
      MetadataSheetCard {
        MetadataSheetTextField(
          title: String(localized: "Audible ASIN"),
          text: $asinInput,
          placeholder: String(localized: "e.g. B08XYZ1234"),
          autocapitalization: .characters,
          disablesAutocorrection: true,
          submitLabel: .search,
          onSubmit: { Task { await runLookup() } }
        )
        MetadataSheetMenuPicker(
          title: String(localized: "Region"),
          selection: $region,
          options: regions.map { (id: $0.value, label: $0.label) }
        )
        MetadataSheetSearchButton(
          isEnabled: !asinInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isSearching
        ) {
          Task { await runLookup() }
        }
      }
    }
  }

  // MARK: Results

  @ViewBuilder
  private var resultsSection: some View {
    if isSearching {
      AbstandLoadingSpinner()
    } else if let lookupError {
      MetadataSheetSection(title: String(localized: "Chapters")) {
        MetadataSheetCard {
          AbstandInlineNotice(text: lookupError, isError: true)
        }
      }
    } else if let serverError = response?.error {
      MetadataSheetSection(title: String(localized: "Chapters")) {
        MetadataSheetCard {
          AbstandInlineNotice(text: serverError, isError: true)
        }
      }
    } else if let resp = response, !resp.chapters.isEmpty {
      resultsPreview(resp)
    } else {
      emptyState
    }
  }

  @ViewBuilder
  private var emptyState: some View {
    ContentUnavailableView(
      "Fetch chapters",
      systemImage: "list.bullet.below.rectangle",
      description: Text("Enter an Audible ASIN to fetch chapter timings for this book.")
    )
    .padding(.top, AppTheme.Layout.sectionSpacing)
  }

  @ViewBuilder
  private func resultsPreview(_ resp: ABSAudibleChaptersResponse) -> some View {
    MetadataSheetSection(title: String(localized: "Chapters")) {
      // Branding-Toggle nur relevant, wenn der Server Branding-Dauern liefert.
      if resp.brandIntroDurationMs != nil || resp.brandOutroDurationMs != nil {
        MetadataSheetCard {
          MetadataSheetToggleRow(
            title: String(localized: "Remove branding"),
            subtitle: String(localized: "Strip Audible intro/outro from chapter timings."),
            isOn: $removeBranding
          )
        }
      }

      MetadataSheetCard(spacing: AppTheme.Layout.withinSectionSpacing) {
        Text(previewChapters.count == 1 ? "1 chapter" : "\(previewChapters.count) chapters")
          .font(.caption.weight(.medium))
          .foregroundStyle(palette.textSecondary)

        LazyVStack(spacing: 0) {
          ForEach(Array(previewChapters.enumerated()), id: \.offset) { idx, ch in
            VStack(alignment: .leading, spacing: 0) {
              HStack(alignment: .top, spacing: AppTheme.Layout.withinSectionSpacing) {
                Text("\(idx + 1)")
                  .font(.caption.monospacedDigit())
                  .foregroundStyle(palette.textSecondary)
                  .frame(width: ChapterPreviewRowMetrics.indexColumnWidth, alignment: .leading)
                VStack(alignment: .leading, spacing: AppTheme.Layout.hairlineSpacing) {
                  Text(ch.title.isEmpty ? String(localized: "Chapter \(idx + 1)") : ch.title)
                    .font(.subheadline)
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(2)
                  Text("\(formatPlaybackTime(ch.start)) – \(formatPlaybackTime(ch.end))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(palette.textSecondary)
                }
                Spacer(minLength: 0)
              }
              .padding(.vertical, AppTheme.Layout.rowVerticalPadding)
              if idx < previewChapters.count - 1 {
                MetadataSheetCardDivider()
              }
            }
          }
        }
      }
    }
  }

  // MARK: Derived chapters (inkl. Branding-Entfernung)

  /// Die für Vorschau/Apply bestimmten Kapitel — ggf. um Audible-Branding bereinigt.
  private var previewChapters: [(title: String, start: Double, end: Double)] {
    guard let resp = response else { return [] }
    let raw = resp.chapters.sorted { $0.start < $1.start }
    guard !raw.isEmpty else { return [] }

    // Gesamtlaufzeit: bevorzugt `runtimeLengthSec`, Fallback auf `mediaDuration`.
    let total = resp.runtimeLengthSec ?? mediaDuration ?? 0
    let introSec = (resp.brandIntroDurationMs ?? 0) / 1000.0
    let outroSec = (resp.brandOutroDurationMs ?? 0) / 1000.0

    var entries: [(title: String, start: Double, end: Double)] = []
    for (i, ch) in raw.enumerated() {
      var start = ch.start
      var end: Double
      if i + 1 < raw.count {
        end = raw[i + 1].start
      } else {
        // Letztes Kapitel: bis Gesamtlaufzeit bzw. start+length.
        end = total > 0 ? total : (ch.start + ch.length)
      }
      if removeBranding {
        start = max(0, start - introSec)
        end = max(start, end - introSec)
      }
      entries.append((ch.title, start, end))
    }

    // Branding entfernen: evtl. trailing Kapitel das nur aus Outro besteht, wegfallen.
    if removeBranding && outroSec > 0, var last = entries.last {
      let lastLen = last.end - last.start
      if lastLen <= outroSec {
        entries.removeLast()
      } else {
        last.end = max(last.start, last.end - outroSec)
        entries[entries.count - 1] = last
      }
    }
    return entries
  }

  // MARK: Actions

  private func prefetchASIN() {
    if asinInput.isEmpty {
      asinInput = currentASIN ?? ""
    }
    if !didPreselectRegion {
      didPreselectRegion = true
      if let preselected = Self.audibleRegion(forLanguage: bookLanguage),
        regions.contains(where: { $0.value == preselected })
      {
        region = preselected
      }
    }
  }

  /// Audible betreibt je Region einen eigenen Katalog — die Kapitel eines deutschen Hörbuchs
  /// liegen nur im DE-Store. Die Buchsprache ist der beste Hinweis darauf, den die Metadaten
  /// hergeben. ABS speichert `language` als Freitext („German", „de", „en-GB"), deshalb wird
  /// tolerant geparst; ohne Treffer bleibt es bei der bisherigen Vorgabe US.
  static func audibleRegion(forLanguage raw: String?) -> String? {
    let value =
      raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    guard !value.isEmpty else { return nil }
    let parts = value
      .components(separatedBy: CharacterSet(charactersIn: "-_ "))
      .filter { !$0.isEmpty }
    guard let language = parts.first else { return nil }
    // Regionale Variante zuerst: „en-GB" gehört in den UK-Store, nicht in den US-Store.
    if parts.count > 1, let country = countryRegions[parts[1]] { return country }
    return languageRegions[language]
  }

  private static let languageRegions: [String: String] = [
    "en": "us", "eng": "us", "english": "us",
    "de": "de", "deu": "de", "ger": "de", "german": "de", "deutsch": "de",
    "fr": "fr", "fra": "fr", "fre": "fr", "french": "fr", "francais": "fr", "français": "fr",
    "it": "it", "ita": "it", "italian": "it", "italiano": "it",
    "es": "es", "spa": "es", "spanish": "es", "espanol": "es", "español": "es",
    "ja": "jp", "jpn": "jp", "japanese": "jp",
  ]

  /// Länderkürzel, für die Audible einen eigenen Store betreibt (aus der Regionsliste oben).
  private static let countryRegions: [String: String] = [
    "us": "us", "gb": "gb", "uk": "gb", "de": "de", "ca": "ca",
    "au": "au", "fr": "fr", "jp": "jp", "it": "it", "in": "in", "es": "es",
  ]

  private func runLookup() async {
    let asin = asinInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !asin.isEmpty else { return }
    isSearching = true
    lookupError = nil
    response = nil
    do {
      let resp = try await model.searchAudibleChapters(asin: asin, region: region)
      response = resp
    } catch is CancellationError {
      // Stille — bspw. Sheet schließt.
    } catch {
      lookupError = error.localizedDescription
    }
    isSearching = false
  }

  private func applyChapters() async {
    let entries = previewChapters
    guard !entries.isEmpty else { return }
    isApplying = true
    defer { isApplying = false }

    let payload = entries.enumerated().map { idx, ch in
      ABSItemChaptersPayload.Chapter(
        id: idx,
        start: ch.start,
        end: ch.end,
        title: ch.title
      )
    }
    if let failure = await model.applyItemChapters(itemId: itemId, chapters: payload) {
      applyError = failure.isEmpty ? String(localized: "Could not apply the chapters. Check your connection and permissions.") : failure
    } else {
      dismiss()
    }
  }
}
