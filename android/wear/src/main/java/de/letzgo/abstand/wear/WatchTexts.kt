package de.letzgo.abstand.wear

import java.util.Locale

/** Wie `l10n/` der Handy-App: der englische Text ist der Schlüssel, daneben gibt es nur Deutsch. */
fun tr(english: String, vararg args: Any?): String {
    val text = if (Locale.getDefault().language == "de") WatchTexts.german[english] ?: english else english
    return if (args.isEmpty()) text else String.format(Locale.getDefault(), text, *args)
}

internal object WatchTexts {
    val german = mapOf(
        "Now playing" to "Läuft gerade",
        "Continue listening" to "Weiterhören",
        "On this watch" to "Auf der Uhr",
        "Downloaded on your phone" to "Auf dem Handy geladen",
        "Phone not reachable" to "Handy nicht erreichbar",
        "Titles on this watch still play." to "Titel auf der Uhr laufen trotzdem.",
        "Open abstand on your phone and sign in." to "Öffne abstand auf dem Handy und melde dich an.",
        "Nothing here yet. Start a title on your phone." to "Noch nichts da. Starte einen Titel auf dem Handy.",
        "Connecting to your phone…" to "Verbinde mit dem Handy …",
        "%1\$s left" to "noch %1\$s",
        "%1\$d h %2\$d min" to "%1\$d Std. %2\$d Min.",
        "%1\$d min" to "%1\$d Min.",
        "Play on phone" to "Auf dem Handy abspielen",
        "Play on watch" to "Auf der Uhr abspielen",
        "Download to watch" to "Auf die Uhr laden",
        "Cancel download" to "Laden abbrechen",
        "Remove from watch" to "Von der Uhr löschen",
        "Tap again to remove" to "Zum Löschen nochmal tippen",
        "Waiting" to "Wartet",
        "Loading on your phone first" to "Lädt zuerst auf dem Handy",
        "Copying: %1\$d %%" to "Wird kopiert: %1\$d %%",
        "Not enough space on the watch" to "Zu wenig Platz auf der Uhr",
        "Your phone can’t provide this title right now" to "Das Handy kann den Titel gerade nicht liefern",
        "Connection interrupted. Try again." to "Verbindung unterbrochen. Versuch es nochmal.",
        "Your phone couldn’t start this title" to "Das Handy konnte den Titel nicht starten",
        "Play" to "Abspielen",
        "Pause" to "Pause",
        "Back %1\$d seconds" to "%1\$d Sekunden zurück",
        "Forward %1\$d seconds" to "%1\$d Sekunden vor",
        "Speed" to "Tempo",
        "Phone" to "Handy",
        "Watch" to "Uhr",
        "Downloads" to "Downloads",
    )
}
