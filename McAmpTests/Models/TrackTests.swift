import Testing
import Foundation
@testable import McAmp

@MainActor
@Suite("Track")
struct TrackTests {

    private func fixtureURL(file: StaticString = #filePath) -> URL {
        // #filePath → .../McAmpTests/Models/TrackTests.swift
        URL(fileURLWithPath: "\(file)")
            .deletingLastPathComponent()   // McAmpTests/Models
            .deletingLastPathComponent()   // McAmpTests
            .appendingPathComponent("Fixtures/sample.m4a")
    }

    @Test func fromURL_parsesMetadataTags() async {
        let track = await Track.fromURL(fixtureURL())
        #expect(track.title == "McAmp Fixture Title")
        #expect(track.artist == "McAmp Fixture Artist")
        #expect(track.album == "McAmp Fixture Album")
        #expect(track.genre == "Electronic")
    }

    @Test func fromURL_parsesAudioFormat() async {
        let track = await Track.fromURL(fixtureURL())
        #expect(track.channels == 2)
        #expect(track.sampleRate == 44_100)
        #expect(track.duration > 0.3)
        #expect(track.duration < 0.8)
    }

    @Test func fromURL_unreadableFile_fallsBackToFilename() async {
        let bogus = URL(fileURLWithPath: "/tmp/nonexistent-\(UUID().uuidString).m4a")
        let track = await Track.fromURL(bogus)
        #expect(track.title == bogus.deletingPathExtension().lastPathComponent)
        #expect(track.duration == 0)
    }

    @Test func fromSMB_whenTheShareCannotBeMounted_fallsBackToTheSmbURL() async {
        // .invalid is reserved (RFC 6761) — the mount attempt fails fast.
        let smbURL = URL(string: "smb://nosuchhost-package.invalid/musik/track.mp3")!
        let track = await Track.fromSMB(smbURL)
        // With no mount, the smb URL stays the track's only address.
        #expect(track.url == smbURL)
        #expect(track.smbURL == smbURL)
        #expect(track.title == "track")
        #expect(track.artist == "Unknown Artist")
        #expect(track.duration == 0)
    }

    @Test func displayTitle_formatsArtistAndTitle() {
        let track = Track(url: URL(fileURLWithPath: "/tmp/x.m4a"),
                          title: "Song", artist: "Band", album: "", duration: 0)
        #expect(track.displayTitle == "Band - Song")
    }

    @Test func displayTitle_withoutArtist_returnsTitleOnly() {
        let track = Track(url: URL(fileURLWithPath: "/tmp/x.m4a"),
                          title: "Song", artist: "Unknown Artist", album: "", duration: 0)
        #expect(track.displayTitle == "Song")
    }

    @Test func formattedDuration_minutesAndSeconds() {
        let track = Track(url: URL(fileURLWithPath: "/tmp/x.m4a"),
                          title: "", artist: "", album: "", duration: 125)
        #expect(track.formattedDuration == "2:05")
    }

    @Test func isCueVirtualFalseByDefault() {
        let t = Track(url: URL(fileURLWithPath: "/tmp/x.flac"),
                      title: "x", artist: "", album: "", duration: 1)
        #expect(t.cueStart == nil)
        #expect(t.cueEnd == nil)
        #expect(t.isCueVirtual == false)
    }

    @Test func isCueVirtualTrueWhenCueStartSet() {
        var t = Track(url: URL(fileURLWithPath: "/tmp/x.flac"),
                      title: "x", artist: "", album: "", duration: 30)
        t.cueStart = 10
        t.cueEnd = 40
        #expect(t.isCueVirtual == true)
    }

    @Test func codableRoundTripPreservesCueRange() throws {
        var t = Track(url: URL(fileURLWithPath: "/tmp/x.flac"),
                      title: "x", artist: "", album: "", duration: 30)
        t.cueStart = 10.5
        t.cueEnd = 40.25
        let data = try JSONEncoder().encode(t)
        let decoded = try JSONDecoder().decode(Track.self, from: data)
        #expect(decoded.cueStart == 10.5)
        #expect(decoded.cueEnd == 40.25)
    }
}
