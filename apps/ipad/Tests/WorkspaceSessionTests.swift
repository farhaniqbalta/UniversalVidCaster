import XCTest
import Combine
@testable import MediaInput

@MainActor private final class FakeCastClient: WorkspaceCastClient {
    var workspaceState = WorkspaceCastState(connected: true)
    let changes = PassthroughSubject<Void, Never>()
    var workspaceChanges: AnyPublisher<Void, Never> { changes.eraseToAnyPublisher() }
    var loads: [(url: String, mime: String, subtitle: String, fmp4: Bool)] = []
    var starts: [String] = []
    var rates: [Double] = []
    var volumes: [Double] = []
    var mutes: [Bool] = []
    var seeks: [Double] = []
    var actions: [String] = []
    var stopResult = false
    var disconnectResult = true
    func load(url: String, mime: String, start: String, title: String, live: Bool, hlsFMP4: Bool, subtitleURL: String, subtitleLanguage: String) {
        loads.append((url, mime, subtitleURL, hlsFMP4)); starts.append(start)
    }
    func control(_ action: String) { actions.append(action) }
    func setPlaybackRate(_ rate: Double) { rates.append(rate) }
    func setVolume(_ volume: Double) { volumes.append(volume) }
    func setMuted(_ muted: Bool) { mutes.append(muted) }
    func seek(_ text: String) { seeks.append(Double(text)!) }
    func disconnect() -> Bool { actions.append("disconnect"); return disconnectResult }
    func relaunch(then: @escaping () -> Void) -> Bool { actions.append("relaunch"); then(); return true }
    func stopForEnding() async -> Bool { actions.append("stop"); return stopResult }
    func foreground() { actions.append("foreground"); workspaceState.lastStatusAt = nil; workspaceState.playback = "UNKNOWN" }
    func background() { actions.append("background"); workspaceState.lastStatusAt = nil; workspaceState.playback = "UNKNOWN" }
}

@MainActor private final class FakeHostClient: WorkspaceHostClient {
    var workspaceState = WorkspaceHostState()
    let changes = PassthroughSubject<Void, Never>()
    var workspaceChanges: AnyPublisher<Void, Never> { changes.eraseToAnyPublisher() }
    var prepared: [String] = []
    var failure = false
    var cleared = false
    var suspend = false
    var continuation: CheckedContinuation<URL, Error>?
    let result = URL(string: "http://192.168.1.8:1234/hls/session/master.m3u8")!
    var preparedMaxHeights: [Int?] = []
    func prepare(_ original: String, maxHeight: Int?) async throws -> URL {
        prepared.append(original); preparedMaxHeights.append(maxHeight)
        if failure { throw InputError("Preparation failed.") }
        if suspend { return try await withCheckedThrowingContinuation { continuation = $0 } }
        workspaceState.hosting = true
        return result
    }
    func clear() { cleared = true; workspaceState.hosting = false }
    func phaseChanged(active: Bool) { }
}

final class WorkspaceSessionTests: XCTestCase {
    @MainActor func testResumeReloadsLastVideoAtLastTVPositionAfterTVDropsIt() async {
        let cast = FakeCastClient()
        let session = WorkspaceSession(cast: cast, host: FakeHostClient())
        session.draft.url = "https://media.test/video.mp4"
        await session.load()
        XCTAssertEqual(cast.loads.count, 1); XCTAssertTrue(session.hasResumable)
        cast.workspaceState.hasMedia = true; cast.workspaceState.position = 83.6
        cast.changes.send(); await Task.yield(); try? await Task.sleep(nanoseconds: 50_000_000)
        // TV remote Home: receiver may still report media while hidden.
        session.draft.url = "https://media.test/other.mp4" // edits to the draft must not change what resumes
        session.resumeOnTV()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(cast.actions.last, "relaunch")
        XCTAssertEqual(cast.loads.map(\.url), ["https://media.test/video.mp4", "https://media.test/video.mp4"])
        XCTAssertEqual(cast.starts.last, "83.0")
        await session.endCasting()
        XCTAssertFalse(session.hasResumable)
    }

    @MainActor func testRepeatedSafariImportSignalsOnlySuccessfulDraftUpdatesWhileDisconnected() {
        let cast = FakeCastClient(); cast.workspaceState.connected = false
        let host = FakeHostClient()
        let session = WorkspaceSession(cast: cast, host: host)
        let raw = #"{"type":"universal-vidcaster.handoff","version":1,"video":{"url":"https://media.test/master.json?t=secret&pm=browser","method":"prepare-on-ipad","startSeconds":0},"subtitle":{"url":"https://media.test/captions.vtt?token=secret","language":"und"}}"#
        XCTAssertTrue(session.importSafariTransfer(raw))
        XCTAssertTrue(session.importSafariTransfer(raw))
        XCTAssertEqual(session.successfulImportRevision, 2)
        XCTAssertTrue(session.draft.prepareOnIPad)
        XCTAssertEqual(session.draft.language, "und")
        XCTAssertFalse(session.importSafariTransfer("invalid"))
        XCTAssertEqual(session.successfulImportRevision, 2)
        XCTAssertTrue(cast.loads.isEmpty); XCTAssertTrue(cast.actions.isEmpty)
        XCTAssertTrue(host.prepared.isEmpty); XCTAssertFalse(host.cleared)
    }

    @MainActor func testMediaVolumeRequiresMediaAndKeepsReceiverValues() {
        let cast = FakeCastClient()
        cast.workspaceState.canChangeVolume = true; cast.workspaceState.canMute = true
        cast.workspaceState.volume = 0.3
        let session = WorkspaceSession(cast: cast, host: FakeHostClient())
        session.setVolume(0.5); session.setMuted(true)
        XCTAssertTrue(cast.volumes.isEmpty); XCTAssertTrue(cast.mutes.isEmpty)
        cast.workspaceState.hasMedia = true; cast.workspaceState.lastStatusAt = Date()
        session.setVolume(0.5); session.setMuted(true)
        XCTAssertEqual(cast.volumes, [0.5]); XCTAssertEqual(cast.mutes, [true])
        XCTAssertEqual(session.cast.volume, 0.3); XCTAssertFalse(session.cast.muted)
        cast.workspaceState.connected = false
        session.setVolume(0.8); session.setMuted(false)
        XCTAssertEqual(cast.volumes, [0.5]); XCTAssertEqual(cast.mutes, [true])
    }

    @MainActor func testAppLinkOnlyImportsDraftAndPreservesPlaybackAndInvalidDraft() {
        let cast = FakeCastClient(); let host = FakeHostClient()
        cast.workspaceState.hasMedia = true
        host.workspaceState.hosting = true
        let session = WorkspaceSession(cast: cast, host: host)
        session.draft.includeSubtitle = true; session.draft.subtitleURL = "https://old.test/en.vtt"
        let raw = #"{"type":"universal-vidcaster.handoff","version":1,"video":{"url":"https://media.test/a.mp4","method":"direct","startSeconds":0}}"#
        var parts = URLComponents(); parts.scheme = "universalvidcaster"; parts.host = "import"; parts.fragment = raw
        XCTAssertTrue(session.importSafariURL(parts.url!))
        XCTAssertEqual(session.successfulImportRevision, 1)
        XCTAssertEqual(session.draft.url, "https://media.test/a.mp4")
        XCTAssertFalse(session.draft.includeSubtitle)
        XCTAssertTrue(cast.loads.isEmpty); XCTAssertTrue(cast.actions.isEmpty)
        XCTAssertTrue(session.host.hosting); XCTAssertTrue(session.cast.hasMedia)
        XCTAssertFalse(session.importSafariURL(URL(string: "universalvidcaster://import#invalid")!))
        XCTAssertEqual(session.successfulImportRevision, 1)
        XCTAssertEqual(session.draft.url, "https://media.test/a.mp4")
        cast.workspaceState.busy = true
        XCTAssertFalse(session.importSafariURL(parts.url!))
        XCTAssertEqual(session.successfulImportRevision, 1)
        XCTAssertTrue(cast.loads.isEmpty)
    }

    @MainActor func testMediaAdjustmentsValidateAndKeepReceiverTruth() {
        let cast = FakeCastClient()
        cast.workspaceState.hasMedia = true
        cast.workspaceState.lastStatusAt = Date()
        cast.workspaceState.canChangeRate = true
        cast.workspaceState.canChangeVolume = true
        cast.workspaceState.canMute = true
        let session = WorkspaceSession(cast: cast, host: FakeHostClient())
        session.setPlaybackRate(1.5); session.setPlaybackRate(2)
        session.setPlaybackRate(.nan); session.setPlaybackRate(3)
        session.setVolume(0.4); session.setVolume(-1); session.setVolume(2); session.setVolume(.nan)
        session.setMuted(true)
        XCTAssertEqual(cast.rates, [1.5, 2]); XCTAssertEqual(cast.volumes, [0.4]); XCTAssertEqual(cast.mutes, [true])
        XCTAssertEqual(session.cast.playbackRate, 1)
        XCTAssertEqual(session.cast.volume, 0)
        XCTAssertFalse(session.cast.muted)
        cast.workspaceState.canChangeRate = false
        cast.workspaceState.canChangeVolume = false
        cast.workspaceState.canMute = false
        session.setPlaybackRate(1); session.setVolume(0.8); session.setMuted(false)
        XCTAssertEqual(cast.rates.count, 2); XCTAssertEqual(cast.volumes.count, 1); XCTAssertEqual(cast.mutes.count, 1)
    }
    @MainActor func testMediaAdjustmentsRequireActiveFreshIdleClient() {
        let cast = FakeCastClient()
        cast.workspaceState.hasMedia = true
        cast.workspaceState.canChangeRate = true
        cast.workspaceState.canChangeVolume = true
        cast.workspaceState.canMute = true
        let session = WorkspaceSession(cast: cast, host: FakeHostClient())
        func attempt() { session.setPlaybackRate(2); session.setVolume(1); session.setMuted(true) }
        attempt() // No receiver status yet.
        cast.workspaceState.lastStatusAt = Date(); cast.workspaceState.busy = true; attempt()
        cast.workspaceState.busy = false; cast.workspaceState.connected = false; attempt()
        cast.workspaceState.connected = true; cast.workspaceState.hasMedia = false; attempt()
        cast.workspaceState.hasMedia = true; session.setActive(false); attempt()
        XCTAssertTrue(cast.rates.isEmpty); XCTAssertTrue(cast.volumes.isEmpty); XCTAssertTrue(cast.mutes.isEmpty)
    }

    @MainActor func testImportOnlyUpdatesDraftClearsOldSubtitleAndRetainsPlayback() {
        let cast = FakeCastClient(); let host = FakeHostClient()
        cast.workspaceState.playback = "PLAYING"; cast.workspaceState.hasMedia = true
        let session = WorkspaceSession(cast: cast, host: host)
        session.draft.includeSubtitle = true; session.draft.subtitleURL = "https://old.test/a.vtt"
        XCTAssertTrue(session.importSafariTransfer(#"{"type":"universal-vidcaster.handoff","version":1,"video":{"url":"https://media.test/a.mp4","method":"direct","startSeconds":0}}"#))
        XCTAssertEqual(session.successfulImportRevision, 1)
        XCTAssertFalse(session.draft.includeSubtitle)
        XCTAssertEqual(session.cast.playback, "PLAYING")
        XCTAssertTrue(cast.loads.isEmpty); XCTAssertFalse(host.cleared)
        let draft = session.draft.url
        XCTAssertFalse(session.importSafariTransfer("private-invalid-input"))
        XCTAssertEqual(session.successfulImportRevision, 1)
        XCTAssertEqual(session.draft.url, draft)
        XCTAssertFalse(session.error?.contains("private-invalid-input") == true)
    }
    @MainActor func testDirectLoadPreservesSubtitleWithoutClaimingPlaying() async {
        let cast = FakeCastClient(); let host = FakeHostClient()
        let session = WorkspaceSession(cast: cast, host: host)
        session.draft.url = MediaInput.flower
        session.draft.includeSubtitle = true; session.draft.subtitleURL = "https://subtitle.test/a.vtt?t=own%2Btoken"; session.draft.language = "en"
        await session.load()
        XCTAssertEqual(cast.loads.first?.url, MediaInput.flower)
        XCTAssertEqual(cast.loads.first?.subtitle, session.draft.subtitleURL)
        XCTAssertTrue(host.prepared.isEmpty)
        XCTAssertEqual(session.playbackLabel, "Unknown")
        XCTAssertEqual(session.draft.url, MediaInput.flower)
    }

    @MainActor func testIPadLoadPreparesOriginalAndUsesGeneratedURL() async {
        let cast = FakeCastClient(); let host = FakeHostClient()
        let session = WorkspaceSession(cast: cast, host: host)
        let original = "https://media.test/master.json?t=private&pm=browser"
        session.draft.url = original; session.draft.prepareOnIPad = true; session.draft.maxHeight = 720
        await session.load()
        XCTAssertEqual(host.prepared, [original])
        XCTAssertEqual(host.preparedMaxHeights, [720])
        XCTAssertEqual(cast.loads.first?.url, host.result.absoluteString)
        XCTAssertEqual(cast.loads.first?.mime, "application/vnd.apple.mpegurl")
        XCTAssertEqual(cast.loads.first?.fmp4, true)
        XCTAssertEqual(session.draft.url, original)
    }

    @MainActor func testPreparationFailureRetainsInputsAndDoesNotLoad() async {
        let cast = FakeCastClient(); let host = FakeHostClient(); host.failure = true
        let session = WorkspaceSession(cast: cast, host: host)
        session.draft.url = "https://media.test/master.json?t=private&pm=browser"; session.draft.prepareOnIPad = true
        await session.load()
        XCTAssertEqual(session.error, "Preparation failed.")
        XCTAssertTrue(cast.loads.isEmpty)
        XCTAssertFalse(session.working)
        XCTAssertTrue(session.draft.url.contains("t=private"))
    }

    @MainActor func testDuplicateLoadAndLoadAfterAppLeavesAreBlocked() async {
        let cast = FakeCastClient(); let host = FakeHostClient(); host.suspend = true
        let session = WorkspaceSession(cast: cast, host: host)
        session.draft.url = "https://media.test/master.json?t=private&pm=browser"; session.draft.prepareOnIPad = true
        let first = Task { await session.load() }
        for _ in 0..<100 { if host.continuation != nil { break }; await Task.yield() }
        XCTAssertNotNil(host.continuation)
        await session.load()
        XCTAssertEqual(host.prepared.count, 1)
        session.setActive(false)
        host.continuation?.resume(returning: host.result); host.continuation = nil
        await first.value
        XCTAssertTrue(cast.loads.isEmpty)
        XCTAssertNotNil(session.error)
    }

    @MainActor func testPartialEndAndDisconnectDoNotInventReceiverState() async {
        let cast = FakeCastClient(); let host = FakeHostClient()
        cast.workspaceState.playback = "PLAYING"; cast.workspaceState.hasMedia = true; cast.workspaceState.lastStatusAt = Date()
        cast.disconnectResult = false; host.workspaceState.hosting = true
        let session = WorkspaceSession(cast: cast, host: host)
        await session.endCasting()
        XCTAssertEqual(cast.actions, ["stop", "disconnect"])
        XCTAssertTrue(host.cleared)
        XCTAssertEqual(session.cast.playback, "PLAYING")
        XCTAssertTrue(session.cast.connected)
        XCTAssertNotNil(session.error)
        XCTAssertTrue(session.endResult?.contains("not confirmed") == true)
    }

    @MainActor func testSeekingClampsAndInactiveControlsAreBlocked() {
        let cast = FakeCastClient(); let host = FakeHostClient()
        cast.workspaceState.hasMedia = true; cast.workspaceState.canSeek = true; cast.workspaceState.duration = 100
        let session = WorkspaceSession(cast: cast, host: host)
        session.seek(to: 120); session.seek(to: -15); session.seek(to: .nan)
        XCTAssertEqual(cast.seeks, [100, 0])
        session.setActive(false)
        session.control("play"); session.seek(to: 20)
        XCTAssertEqual(cast.seeks, [100, 0])
        XCTAssertFalse(cast.actions.contains("play"))
        XCTAssertEqual(session.playbackLabel, "Unknown")
    }

    @MainActor func testSkipIntervalsClampAndRespectReceiverCapabilities() {
        let cast = FakeCastClient(); let host = FakeHostClient()
        cast.workspaceState.hasMedia = true; cast.workspaceState.canSeek = true
        cast.workspaceState.position = 60; cast.workspaceState.duration = 120
        let session = WorkspaceSession(cast: cast, host: host)
        session.skip(-15); session.skip(-5); session.skip(5); session.skip(15)
        XCTAssertEqual(cast.seeks, [45, 55, 65, 75])

        cast.workspaceState.position = 3; session.setActive(true); session.skip(-5)
        cast.workspaceState.position = 118; session.setActive(true); session.skip(15)
        XCTAssertEqual(cast.seeks, [45, 55, 65, 75, 0, 120])
        cast.workspaceState.canSeek = false; session.skip(-5)
        cast.workspaceState.canSeek = true; cast.workspaceState.busy = true; session.skip(5)
        cast.workspaceState.busy = false; cast.workspaceState.connected = false; session.skip(15)
        cast.workspaceState.connected = true; session.setActive(false); session.skip(-15)
        XCTAssertEqual(cast.seeks, [45, 55, 65, 75, 0, 120])
    }

    @MainActor func testServiceUpdatesReachPresentationWithoutScreenOwnership() async {
        let cast = FakeCastClient(); let session = WorkspaceSession(cast: cast, host: FakeHostClient())
        cast.changes.send() // Like @Published: announces before the state changes.
        cast.workspaceState.playback = "PLAYING"; cast.workspaceState.lastStatusAt = Date()
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertEqual(session.playbackLabel, "Playing")
    }
}
