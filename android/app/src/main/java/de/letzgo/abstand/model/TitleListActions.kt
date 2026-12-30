package de.letzgo.abstand.model

import de.letzgo.abstand.data.AbsPlaylist
import de.letzgo.abstand.downloads.DownloadManager
import de.letzgo.abstand.ui.permissions.NotificationPermission
import kotlinx.coroutines.launch

/** Reine Regeln für „ganze Liste“: Playlist, Sammlung oder Reihe laden und einreihen. */
object TitleListLogic {
    /** Hörbare Titel ohne Doppelte in Listenreihenfolge; Beendetes fällt weg, außer alles ist beendet. */
    fun wanted(titles: List<AbsPlaylist.Item>, isFinished: (String) -> Boolean): List<AbsPlaylist.Item> {
        val audible = audible(titles)
        return audible.filter { !isFinished(it.id) }.ifEmpty { audible }
    }

    fun audible(titles: List<AbsPlaylist.Item>): List<AbsPlaylist.Item> =
        titles.filter { it !is AbsPlaylist.Item.Book || it.book.isPlayableAudiobook }.distinctBy { it.id }

    /** Was davon noch zu laden ist: weder auf dem Gerät noch schon unterwegs. */
    fun toDownload(
        titles: List<AbsPlaylist.Item>,
        isFinished: (String) -> Boolean,
        isDownloaded: (AbsPlaylist.Item) -> Boolean,
        isDownloading: (AbsPlaylist.Item) -> Boolean,
    ): List<AbsPlaylist.Item> = wanted(titles, isFinished).filter { !isDownloaded(it) && !isDownloading(it) }
}

/** iOS: Laden und Einreihen einer ganzen Playlist, Sammlung oder Reihe. */
class TitleListActions(private val model: AppModel) {
    private val downloads get() = model.player.downloads

    /** Speicher-IDs, unter denen der Titel auf dem Gerät liegen kann. */
    private fun downloadedStorageIds(title: AbsPlaylist.Item, ids: Set<String> = downloads.downloadedIds.value): List<String> = when (title) {
        is AbsPlaylist.Item.Book -> ids.filter { it == title.book.id || it.startsWith("${title.book.id}-") }
        is AbsPlaylist.Item.Episode -> listOf(DownloadManager.podcastEpisodeOfflineStorageId(title.episode)).filter { it in ids }
    }

    private fun storageId(title: AbsPlaylist.Item): String = when (title) {
        is AbsPlaylist.Item.Book -> title.book.id
        is AbsPlaylist.Item.Episode -> DownloadManager.podcastEpisodeOfflineStorageId(title.episode)
    }

    fun toDownload(titles: List<AbsPlaylist.Item>): List<AbsPlaylist.Item> = TitleListLogic.toDownload(
        titles,
        isFinished = model.progress::isLocallyMarkedFinished,
        isDownloaded = { downloadedStorageIds(it).isNotEmpty() },
        isDownloading = { DownloadManager.isActiveOrQueued(storageId(it)) },
    )

    fun downloaded(titles: List<AbsPlaylist.Item>): List<AbsPlaylist.Item> {
        val ids = downloads.downloadedIds.value
        return titles.filter { downloadedStorageIds(it, ids).isNotEmpty() }
    }

    /** In Listenreihenfolge einreihen; angehaltene Downloads laufen mit weiter. */
    fun download(titles: List<AbsPlaylist.Item>) {
        if (titles.isEmpty()) return
        NotificationPermission.requestIfNeeded(model.appContext)
        titles.forEach { title ->
            when (title) {
                is AbsPlaylist.Item.Book -> model.catalog.startDownload(title.book)
                is AbsPlaylist.Item.Episode -> DownloadManager.startDownloadPodcastEpisode(
                    title.episode, title.episode.libraryId ?: model.session.resolvedPodcastLibraryId(),
                )
            }
        }
        DownloadManager.resumeQueue()
    }

    fun removeDownloads(titles: List<AbsPlaylist.Item>) {
        titles.flatMap { downloadedStorageIds(it) }.distinct().forEach(downloads::removeLocalDownload)
    }

    private fun toQueue(titles: List<AbsPlaylist.Item>): List<UpNextItem> =
        TitleListLogic.wanted(titles, model.progress::isLocallyMarkedFinished).map(UpNextItem::of)

    /** Anzahl der Titel, die jetzt vorn warten. */
    fun playNext(titles: List<AbsPlaylist.Item>): Int = model.upNext.playNext(toQueue(titles))

    /** Anzahl der Titel, die jetzt am Ende warten. */
    fun append(titles: List<AbsPlaylist.Item>): Int = model.upNext.append(toQueue(titles))
}
