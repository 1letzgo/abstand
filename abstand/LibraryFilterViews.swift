import SwiftUI

/// Filter-Button neben Sort im Bücher-Katalog (nur Schnellfilter).
/// Equatable: kein Re-Render bei unrelated `AppModel`-Updates (verhindert Menü-Flackern).
struct BooksCatalogFilterToolbarMenu: View, Equatable {
  @Environment(\.themeAccent) private var themeAccent
  @Environment(\.appearanceThemeRevision) private var themeRevision
  var isActive: Bool
  var libraryCatalogQuickFilter: LibraryCatalogQuickFilter?
  var isAllFilterActive: Bool
  var onClear: () -> Void
  var onSelect: (LibraryCatalogQuickFilter) -> Void

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.isActive == rhs.isActive
      && lhs.libraryCatalogQuickFilter == rhs.libraryCatalogQuickFilter
      && lhs.isAllFilterActive == rhs.isAllFilterActive
  }

  var body: some View {
    let _ = themeRevision
    return Menu {
      filterRow(title: String(localized: "All"), systemImage: "line.3.horizontal.decrease.circle", isSelected: isAllFilterActive) {
        onClear()
      }

      filterButton(.inProgress)
      filterButton(.finished)
      filterButton(.notStarted)

      Divider()

      filterButton(.downloaded)
      // eBooks haben eine eigene Kategorie in der Leiste (nicht mehr als Filter).
    } label: {
      Image(
        systemName: isActive
          ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
      )
      .symbolRenderingMode(.monochrome)
      .foregroundStyle(isActive ? themeAccent : AppTheme.textPrimary)
    }
  }

  private func filterButton(_ filter: LibraryCatalogQuickFilter) -> some View {
    filterRow(
      title: filter.menuTitle,
      systemImage: filter.menuSystemImage,
      isSelected: libraryCatalogQuickFilter == filter
    ) {
      onSelect(filter)
    }
  }

  private func filterRow(
    title: String,
    systemImage: String,
    isSelected: Bool,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack {
        Image(systemName: systemImage)
          .symbolRenderingMode(.monochrome)
          .foregroundStyle(isSelected ? themeAccent : AppTheme.textSecondary)
        Text(title)
          .foregroundStyle(AppTheme.textPrimary)
        Spacer(minLength: AppTheme.Layout.inlineSpacing)
        if isSelected {
          Image(systemName: "checkmark")
            .font(.body.weight(.semibold))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(themeAccent)
        }
      }
    }
    .tint(AppTheme.textPrimary)
  }
}
