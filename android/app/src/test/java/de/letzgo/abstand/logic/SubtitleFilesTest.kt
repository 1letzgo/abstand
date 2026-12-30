package de.letzgo.abstand.logic

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SubtitleFilesTest {
    private fun file(ino: String, path: String) = """{"ino":"$ino","metadata":{"filename":"${path.substringAfterLast('/')}","relPath":"$path"}}"""

    private fun book(audio: List<String>, library: List<String>): JsonObject {
        val tracks = audio.mapIndexed { i, p -> """{"index":${i + 1},"ino":"a$i","metadata":{"filename":"${p.substringAfterLast('/')}","relPath":"$p"}}""" }
        val files = library.mapIndexed { i, p -> file("s$i", p) }
        return Json.parseToJsonElement("""{"media":{"audioFiles":[${tracks.joinToString()}],"tracks":[${tracks.joinToString()}]},"libraryFiles":[${files.joinToString()}]}""") as JsonObject
    }

    private fun pairs(item: JsonObject, language: String? = null) = SubtitleFiles.matches(item, null, language).map { it.trackIndex to it.ino }

    @Test fun matchesByNameAcrossFolders() {
        val item = book(listOf("CD1/01.mp3", "CD2/01.mp3", "CD2/02.mp3"), listOf("CD2/01.srt", "CD1/01.srt", "subs/02.VTT", "cover.jpg"))
        assertEquals(listOf(1 to "s1", 2 to "s0", 3 to "s2"), pairs(item))
    }

    @Test fun sameNameOnlyWhenItIsUnambiguous() {
        assertEquals(emptyList<Any>(), pairs(book(listOf("CD1/01.mp3", "CD2/01.mp3"), listOf("subs/01.srt"))))
    }

    @Test fun prefersExactNameThenBookLanguage() {
        val names = listOf("Buch.en.srt", "Buch.de.srt")
        assertEquals(listOf(1 to "s1"), pairs(book(listOf("Buch.m4b"), names), "de-DE"))
        assertEquals(listOf(1 to "s2"), pairs(book(listOf("Buch.m4b"), names + "Buch.lrc"), "de"))
    }

    @Test fun singleFileBookTakesAnySubtitleButSeveralTracksDoNot() {
        assertEquals(listOf(1 to "s0"), pairs(book(listOf("Buch.m4b"), listOf("Untertitel.srt"))))
        assertEquals(emptyList<Any>(), pairs(book(listOf("1.mp3", "2.mp3"), listOf("Untertitel.srt"))))
    }

    @Test fun podcastEpisodeOnlyByName() {
        val item = Json.parseToJsonElement(
            """{"media":{"episodes":[{"id":"e1","audioFile":{"ino":"1","metadata":{"filename":"Eins.mp3"}}},{"id":"e2","audioFile":{"ino":"2","metadata":{"filename":"Zwei.mp3"}}}]},
            "libraryFiles":[${file("s1", "Eins.vtt")}]}""",
        ) as JsonObject
        assertEquals("s1", SubtitleFiles.matches(item, "e1").single().ino)
        assertTrue(SubtitleFiles.matches(item, "e2").isEmpty())
    }

    @Test fun readsSrtWithWindowsLinesAndTags() {
        val cues = SubtitleFiles.parse("\uFEFF1\r\n00:00:01,000 --> 00:00:03,000\r\n<i>Hallo</i> du\r\nda\r\n\r\n2\r\n01:00:04,500 --> 01:00:05,000\r\nEnde\r\n", "srt")
        assertEquals(listOf(1.0, 3604.5), cues.map { it.start })
        val words = SubtitleFiles.words(cues)
        assertEquals(listOf("Hallo", "du", "da", "Ende"), words.map { it.t })
        assertEquals(3.0, words[2].e, 0.001)
        assertTrue(words.zipWithNext().all { (a, b) -> a.e <= b.s + 0.001 })
    }

    @Test fun readsVttHeaderNotesAndWordTimes() {
        val cues = SubtitleFiles.parse("WEBVTT\n\nNOTE Hinweis\n\nSTYLE\n::cue{}\n\nintro\n00:01.000 --> 00:03.000 align:start\n<v Anna>Guten <00:02.500>Tag &amp; Hallo", "vtt")
        val words = SubtitleFiles.words(cues)
        assertEquals(listOf("Guten", "Tag", "&", "Hallo"), words.map { it.t })
        assertEquals(2.5, words[1].s, 0.001)
    }

    @Test fun readsLrcWithOffsetAndRepeatedLines() {
        val cues = SubtitleFiles.parse("[ar:Wer]\n[offset:+500]\n[00:01.50][00:10.50]Refrain\n[00:03.50]\n[00:05.50]<00:05.50>Zeile", "lrc")
        assertEquals(listOf(1.0 to 3.0, 5.0 to 10.0, 10.0 to 15.0), cues.map { it.start to it.end })
        assertEquals(listOf("Refrain", "Zeile", "Refrain"), SubtitleFiles.words(cues).map { it.t })
    }

    @Test fun transcriptCoversTheWholeTrack() {
        val cues = SubtitleFiles.parse("00:00:10.000 --> 00:00:12.000\nText", "vtt")
        val cache = SubtitleFiles.transcript(cues, 0, "subtitles", 600.0)!!
        assertNull(cache.firstUncoveredTime(0.0, 600.0))
        assertTrue(cache.isOnsetRefined)
        assertNull(SubtitleFiles.transcript(SubtitleFiles.parse("kein Untertitel", "srt"), 0, "subtitles", 600.0))
    }
}
