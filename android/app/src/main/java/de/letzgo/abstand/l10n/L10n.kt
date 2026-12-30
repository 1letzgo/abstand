package de.letzgo.abstand.l10n

import java.util.Locale

/**
 * iOS: `Localizable.xcstrings` — der englische Text ist zugleich der Schlüssel. Ohne deutsche
 * Fassung (oder bei anderer Gerätesprache) bleibt der englische Text stehen.
 *
 * Platzhalter wie bei `String.format`: `tr("Remove %1\$s?", title)`.
 */
fun tr(english: String, vararg args: Any?): String {
    val text = if (L10n.isGerman) GermanTexts.table[english] ?: english else english
    return if (args.isEmpty()) text else String.format(Locale.getDefault(), text, *args)
}

/**
 * Merkt einen Text für die Übersetzung vor, ohne ihn schon zu übersetzen (Enum-Einträge und Tabellen
 * entstehen nur einmal je Prozess; ihr Getter ruft dann [tr] mit diesem Schlüssel).
 */
fun trKey(english: String): String = english

/** Ein- und Mehrzahl: `trCount(3, "%d book", "%d books")`. */
fun trCount(count: Int, one: String, other: String): String = tr(if (count == 1) one else other, count)

object L10n {
    /** Tests setzen die Sprache fest; sonst entscheidet die App-Sprache (Systemeinstellung je App). */
    @Volatile
    var overrideLanguage: String? = null

    /** Für ausgeschriebene Wochentage und Monate in Texten, die nur Deutsch oder Englisch kennen. */
    val locale: Locale get() = if (isGerman) Locale.GERMANY else Locale.US

    val isGerman: Boolean get() = (overrideLanguage ?: Locale.getDefault().language) == "de"
}
