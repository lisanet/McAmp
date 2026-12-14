import Testing
import Foundation
@testable import McAmp

@MainActor
@Suite("RadioStreamDisplay")
struct RadioStreamDisplayTests {

    // radioDisplayTitle prefers the stream (song) title and only falls back to
    // the station title when no song metadata has arrived yet.

    @Test func radioDisplayTitle_bothSet_showsStreamTitle() {
        let engine = AudioEngine()
        engine.stationTitle = "SWR3"
        engine.streamTitle = "Queen - Radio Ga Ga"
        #expect(engine.radioDisplayTitle == "Queen - Radio Ga Ga")
    }

    @Test func radioDisplayTitle_stationOnly_showsStationTitle() {
        let engine = AudioEngine()
        engine.stationTitle = "SWR3"
        engine.streamTitle = ""
        #expect(engine.radioDisplayTitle == "SWR3")
    }

    @Test func radioDisplayTitle_songOnly_showsStreamTitle() {
        let engine = AudioEngine()
        engine.stationTitle = ""
        engine.streamTitle = "Queen - Radio Ga Ga"
        #expect(engine.radioDisplayTitle == "Queen - Radio Ga Ga")
    }

    @Test func radioDisplayTitle_nothingSet_isEmpty() {
        let engine = AudioEngine()
        engine.stationTitle = ""
        engine.streamTitle = ""
        #expect(engine.radioDisplayTitle == "")
    }
}
