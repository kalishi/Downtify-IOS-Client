import Combine
import CryptoKit
import Foundation

struct PlaybackListen: Codable, Equatable {
    let trackID: String
    let playID: UUID
    let playedAt: Date

    enum CodingKeys: String, CodingKey {
        case trackID = "track_id"
        case playID = "play_id"
        case playedAt = "played_at"
    }
}

struct PlaybackListenProgress: Codable, Equatable {
    let id: UUID
    let started: Date
    var elapsed: TimeInterval = 0
    var enqueued = false

    init(id: UUID = UUID(), started: Date = Date()) {
        self.id = id
        self.started = started
    }

    mutating func add(_ delta: TimeInterval) {
        if delta > 0, delta <= 2 { elapsed += delta }
    }

    func qualifies(duration: TimeInterval?) -> Bool {
        elapsed >= min((duration ?? 480) / 2, 240)
    }
}

struct PlaybackActivity: Encodable {
    enum State: String, Encodable { case playing, paused, stopped }

    struct Track: Encodable, Equatable {
        let trackID: String
        let title: String
        let artist: String
        let album: String
        let duration: TimeInterval?

        enum CodingKeys: String, CodingKey {
            case trackID = "track_id"
            case title, artist, album, duration
        }
    }

    /// The library songs in play order, so another player of the account can pick them up.
    struct Queue: Encodable, Equatable {
        /// The server keeps this many songs.
        static let limit = 500
        static let history = 50
        let items: [Track]
        let index: Int

        init?(order: [PlaybackQueueEntry], currentID: UUID?) {
            let songs = order.compactMap { entry in entry.item.libraryTrack.map { (id: entry.id, track: $0) } }
            guard let current = songs.firstIndex(where: { $0.id == currentID }) else { return nil }
            let start = max(0, min(current - Self.history, songs.count - Self.limit))
            items = songs[start..<min(songs.count, start + Self.limit)].map {
                Track(trackID: $0.track.id, title: $0.track.title, artist: $0.track.artist, album: $0.track.album,
                      duration: $0.track.duration > 0 ? $0.track.duration : nil)
            }
            index = current - start
        }
    }

    let player: UUID
    let state: State
    let track: Track?
    let position: TimeInterval
    /// Left out when the server already has it: a report without a queue keeps the last one.
    var queue: Queue?
}

/// One of the account's players, as the server last heard from it.
struct RemotePlayback: Decodable, Equatable, Identifiable {
    struct Song: Decodable, Equatable {
        let trackID: String?
        let title: String?
        let artist: String?

        enum CodingKeys: String, CodingKey {
            case trackID = "track_id"
            case title, artist
        }
    }

    struct Queue: Decodable, Equatable {
        let items: [Song]
        let index: Int
    }

    struct Plan: Equatable {
        let tracks: [LibraryTrack]
        let index: Int
        let position: TimeInterval
    }

    let id: String
    let client: String
    let track: Song
    let paused: Bool
    let position: TimeInterval
    let queue: Queue?
    let current: Bool

    /// What this device can play of it: the songs its own library knows, from where that player is.
    func plan(in library: [LibraryTrack]) -> Plan? {
        let songs = queue?.items ?? []
        let wanted = Set((songs + [track]).compactMap(\.trackID))
        let known = Dictionary(library.lazy.filter { wanted.contains($0.id) }.map { ($0.id, $0) },
                               uniquingKeysWith: { first, _ in first })
        func find(_ song: Song) -> LibraryTrack? { song.trackID.flatMap { known[$0] } }

        guard let playing = find(track) else {
            // The song itself is not here: start with the one that follows it.
            let tracks = songs.compactMap(find)
            guard let queue, !tracks.isEmpty else { return nil }
            let before = songs.prefix(max(0, queue.index)).compactMap(find).count
            return Plan(tracks: tracks, index: before < tracks.count ? before : 0, position: 0)
        }
        guard let queue, songs.indices.contains(queue.index), songs[queue.index].trackID == track.trackID else {
            return Plan(tracks: [playing], index: 0, position: position)
        }
        return Plan(tracks: songs.compactMap(find), index: songs.prefix(queue.index).compactMap(find).count,
                    position: position)
    }
}

struct PlaybackReportAPI {
    var transport: any HTTPDataLoading = ConnectionHTTPTransport()

    func verifiedClient(for session: DeviceSession) async throws -> (APIClient, ServerAddress) {
        let address = try ServerAddress(session.baseAddress)
        guard !address.usesInsecureHTTP || session.allowsInsecureHTTP else { throw PlaybackFailure.insecureAddress }
        let client = APIClient(session: transport, allowsInsecureRequests: session.allowsInsecureHTTP)
        let server = try await client.serverInfo(at: address)
        try Task.checkCancellation()
        guard server.serverID == session.serverID else { throw PlaybackFailure.differentServer }
        return (client, address)
    }

    func post(_ body: some Encodable, path: String, session: DeviceSession) async throws {
        let (client, address) = try await verifiedClient(for: session)
        var request = URLRequest(url: address.url(for: path), timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        request.httpBody = try encoder.encode(body)
        _ = try await client.send(request, to: address)
    }

    /// The account's players heard from lately. Empty on servers without this endpoint.
    func sessions(player: UUID, session: DeviceSession) async throws -> [RemotePlayback] {
        let (client, address) = try await verifiedClient(for: session)
        guard var components = URLComponents(url: address.url(for: "/api/playback/sessions"),
                                             resolvingAgainstBaseURL: false) else { throw APIError.invalidAddress }
        components.queryItems = [URLQueryItem(name: "player", value: player.uuidString)]
        guard let url = components.url else { throw APIError.invalidAddress }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            return try JSONDecoder().decode([RemotePlayback].self, from: await client.send(request, to: address))
        } catch APIError.httpStatus(404, _) {
            return []
        }
    }
}

struct PlaybackListenOutbox {
    let root: URL

    static func applicationSupport() -> Self {
        let root = URL.applicationSupportDirectory.appending(path: "PlaybackListens", directoryHint: .isDirectory)
        return Self(root: root)
    }

    func insert(_ report: PlaybackListen, for scope: LibraryScope) throws {
        let folder = directory(for: scope)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var root = root
        var resources = URLResourceValues()
        resources.isExcludedFromBackup = true
        try root.setResourceValues(resources)
        let file = folder.appending(path: report.playID.uuidString).appendingPathExtension("json")
        try JSONEncoder().encode(report).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func pending(for scope: LibraryScope) throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: directory(for: scope), includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    func report(at file: URL) throws -> PlaybackListen {
        try JSONDecoder().decode(PlaybackListen.self, from: Data(contentsOf: file))
    }

    func acknowledge(_ file: URL) throws {
        try FileManager.default.removeItem(at: file)
    }

    func removeAll() throws {
        do {
            try FileManager.default.removeItem(at: root)
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }

    private func directory(for scope: LibraryScope) -> URL {
        let key = "\(scope.serverID.utf8.count):\(scope.serverID)\(scope.account)"
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appending(path: digest, directoryHint: .isDirectory)
    }
}

@MainActor
final class PlaybackReporting {
    private let outbox: PlaybackListenOutbox
    private let api: PlaybackReportAPI
    /// How the server knows this player among the account's others.
    let player: UUID
    private let verifySession: (DeviceSession) async -> Void
    private var session: DeviceSession?
    private var online = false
    private var listenTask: Task<Void, Never>?
    private var listenRetry: Task<Void, Never>?
    private var retryDelay: TimeInterval = 1
    private var activityTask: Task<Void, Never>?
    private var pendingActivity: PlaybackActivity?
    private var endingActivity: (session: DeviceSession, snapshot: PlaybackActivity)?
    private var lastActivity: PlaybackActivity?
    private var lastActivityTime: TimeInterval = 0
    /// The queue the server has; nil when it may have dropped it.
    private var sentQueue: PlaybackActivity.Queue?

    init(outbox: PlaybackListenOutbox = .applicationSupport(), api: PlaybackReportAPI = PlaybackReportAPI(),
         defaults: UserDefaults = .standard, verifySession: @escaping (DeviceSession) async -> Void = { _ in }) {
        self.verifySession = verifySession
        self.outbox = outbox
        self.api = api
        let key = "playback.installID"
        player = defaults.string(forKey: key).flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults.set(player.uuidString, forKey: key)
    }

    deinit {
        listenTask?.cancel()
        listenRetry?.cancel()
        activityTask?.cancel()
    }

    func update(session: DeviceSession?, online: Bool) {
        guard self.session != session || self.online != online else { return }
        let sessionChanged = self.session != session
        if sessionChanged, self.online, online, let previous = self.session,
           let lastActivity, lastActivity.state != .stopped || pendingActivity?.state == .stopped {
            let stop = PlaybackActivity(player: player, state: .stopped, track: nil, position: 0)
            endingActivity = (previous, stop)
        }
        self.session = session
        self.online = online
        pendingActivity = nil
        if sessionChanged { lastActivity = nil }
        sentQueue = nil
        if !online {
            endingActivity = nil
            activityTask?.cancel()
        }
        lastActivityTime = -.infinity
        listenRetry?.cancel()
        listenRetry = nil
        retryDelay = 1
        // Keep the in-flight send serialized across session changes until its transport returns.
        listenTask?.cancel()
        flush()
        sendActivity()
    }

    func enqueue(_ report: PlaybackListen, for scope: LibraryScope) throws {
        try outbox.insert(report, for: scope)
        flush()
    }

    func publish(state: PlaybackActivity.State, track: LibraryTrack?, duration: TimeInterval?, position: TimeInterval,
                 queue: @autoclosure () -> PlaybackActivity.Queue? = nil) {
        guard online, session != nil else { return }
        let changed = lastActivity?.state != state || lastActivity?.track?.trackID != track?.id
        let now = ProcessInfo.processInfo.systemUptime
        if lastActivity == nil, state != .playing { return }
        if state == .paused, lastActivity?.track?.trackID != track?.id { return }
        guard changed || lastActivityTime == -.infinity
                || (state == .playing && now - lastActivityTime >= 30) else { return }
        // The server forgets a player it has not heard from for a while, so only heartbeats may leave the queue out.
        let queue = queue()
        let snapshot = PlaybackActivity(player: player, state: state, track: track.map {
            .init(trackID: $0.id, title: $0.title, artist: $0.artist, album: $0.album, duration: duration)
        }, position: position, queue: changed || queue != sentQueue ? queue : nil)
        lastActivity = snapshot
        lastActivityTime = now
        pendingActivity = snapshot
        sendActivity()
    }

    private func flush() {
        guard listenTask == nil, listenRetry == nil, online, let session else { return }
        let scope = LibraryScope(serverID: session.serverID, username: session.username, deviceID: session.deviceID)
        listenTask = Task { [weak self] in
            guard let self else { return }
            var retry: TimeInterval?
            var acknowledged = false
            defer {
                listenTask = nil
                if Task.isCancelled {
                    flush()
                } else if let retry {
                    scheduleRetry(after: retry)
                } else if acknowledged {
                    retryDelay = 1
                    flush()
                }
            }
            do {
                for file in try outbox.pending(for: scope) {
                    try Task.checkCancellation()
                    guard let report = try? outbox.report(at: file) else { continue }
                    do {
                        try await api.post(report, path: "/api/discover/listens", session: session)
                        try outbox.acknowledge(file)
                        acknowledged = true
                    } catch is CancellationError {
                        return
                    } catch APIError.httpStatus(let status, let after) {
                        if status == 429 || status >= 500 {
                            let serverDelay = after.flatMap { $0.isFinite ? min(86_400, $0) : nil } ?? 0
                            retry = max(retryDelay, serverDelay)
                            return
                        }
                        // Retain rejected rows for recovery, while allowing other listens to upload.
                        retry = max(retry ?? 0, 300)
                        if status == 401 {
                            if !Task.isCancelled { await verifySession(session) }
                            return
                        }
                    } catch {
                        retry = retryDelay
                        return
                    }
                }
            } catch {
                retry = retryDelay
            }
        }
    }

    private func scheduleRetry(after delay: TimeInterval) {
        retryDelay = min(300, retryDelay * 2)
        listenRetry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.listenRetry = nil
            self?.flush()
        }
    }

    private func sendActivity() {
        guard activityTask == nil, online else { return }
        let session: DeviceSession
        let snapshot: PlaybackActivity
        if let endingActivity {
            (session, snapshot) = endingActivity
            self.endingActivity = nil
        } else {
            guard let current = self.session, let pendingActivity else { return }
            session = current
            snapshot = pendingActivity
            self.pendingActivity = nil
        }
        activityTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await api.post(snapshot, path: "/api/activity/playback", session: session)
                if self.session == session {
                    if snapshot.state == .stopped { sentQueue = nil } else if let queue = snapshot.queue { sentQueue = queue }
                }
            } catch APIError.httpStatus(401, _) {
                if !Task.isCancelled, self.session == session { await verifySession(session) }
            } catch {
                // Activity snapshots are sent online only. The next state or heartbeat supersedes them.
            }
            activityTask = nil
            sendActivity()
        }
    }
}

/// Continues on this device what another player of the account plays, and pauses here when another one takes over.
@MainActor
final class PlaybackHandoff: ObservableObject {
    /// Another player with songs this device can play, while nothing plays here.
    @Published private(set) var offer: RemotePlayback?
    @Published private(set) var isResuming = false
    /// A short message about the last handoff.
    @Published private(set) var notice: String?

    private let playback: PlaybackController
    private let player: UUID
    private let api: PlaybackReportAPI
    private let events: any LibraryEventStreaming
    private let sessionUpdates: @Sendable () async throws -> AsyncStream<DeviceSession?>
    private let library: @MainActor () -> [LibraryTrack]
    private let retryDelay: Duration
    private let noticeTime: Duration
    private var session: DeviceSession?
    private var others: [RemotePlayback] = []
    private var dismissed: Set<String> = []
    private var isForeground = true
    private var observation: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var refreshAgain = false
    private var expiry: Task<Void, Never>?
    private var listener: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?
    private var playbackChanges: AnyCancellable?

    init(playback: PlaybackController, player: UUID, api: PlaybackReportAPI = PlaybackReportAPI(),
         events: any LibraryEventStreaming,
         sessionUpdates: @escaping @Sendable () async throws -> AsyncStream<DeviceSession?>,
         library: @escaping @MainActor () -> [LibraryTrack],
         retryDelay: Duration = .seconds(30), noticeTime: Duration = .seconds(6)) {
        self.playback = playback
        self.player = player
        self.api = api
        self.events = events
        self.sessionUpdates = sessionUpdates
        self.library = library
        self.retryDelay = retryDelay
        self.noticeTime = noticeTime
    }

    func start() {
        guard observation == nil else { return }
        playbackChanges = playback.nowPlaying.$isPlaying.combineLatest(playback.nowPlaying.$currentID)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateOffer()
                self?.listenInBackground()
            }
        observation = Task { [weak self, sessionUpdates] in
            guard let updates = try? await sessionUpdates() else { return }
            for await next in updates {
                guard !Task.isCancelled else { return }
                self?.setSession(next)
            }
        }
    }

    func setSession(_ next: DeviceSession?) {
        guard session != next else { return }
        session = next
        others = []
        dismissed = []
        refreshTask?.cancel()
        refreshTask = nil
        refreshAgain = false
        expiry?.cancel()
        listener?.cancel()
        listener = nil
        updateOffer()
        listenInBackground()
    }

    /// The library socket only runs in the foreground. While music plays in the background this follows takeovers itself.
    func setForeground(_ foreground: Bool) {
        guard isForeground != foreground else { return }
        isForeground = foreground
        if foreground {
            listener?.cancel()
            listener = nil
        } else {
            expiry?.cancel()
            listenInBackground()
        }
    }

    func receive(_ event: LibraryLiveEvent, for eventSession: DeviceSession) {
        guard session == eventSession else { return }
        switch event {
        case .connected:
            refresh()
        case .playbackChanged(let id):
            if !id.hasSuffix(":\(player.uuidString)") { refresh() }
        case .playbackTransferred(let source, let device):
            guard source == player.uuidString else { refresh(); return }
            guard playback.podcast == nil, playback.nowPlaying.isPlaying else { return }
            playback.pause()
            show(String(localized: "Playback moved to \(device)"))
        case .libraryChanged, .collectionsChanged, .musicPolicyChanged, .downloadQueueChanged:
            break
        }
    }

    /// Songs that just arrived may make another player's queue playable here.
    func libraryDidChange() { updateOffer() }

    func dismissOffer() {
        guard let offer else { return }
        dismissed.insert(offer.id)
        updateOffer()
    }

    /// Plays the offered songs here from where the other player is now, then asks it to pause.
    func resume() async {
        guard let offer, let session, !isResuming else { return }
        isResuming = true
        defer { isResuming = false }
        do {
            let latest = try await api.sessions(player: player, session: session)
            guard self.session == session else { return }
            setOthers(latest)
            guard let source = others.first(where: { $0.id == offer.id }), let plan = source.plan(in: library()) else {
                show(String(localized: "That playback is no longer available."))
                return
            }
            playback.resume(plan.tracks, startingAt: plan.index, at: plan.position)
            // It may have gone quiet meanwhile: then there is nothing left to pause.
            try? await api.post(["id": source.id], path: "/api/playback/transfer", session: session)
        } catch {
            guard self.session == session else { return }
            show(String(localized: "Could not reach the server."))
        }
    }

    private func refresh() {
        guard let session else { return }
        guard refreshTask == nil else { refreshAgain = true; return }
        refreshTask = Task { [weak self, api, player] in
            let latest = try? await api.sessions(player: player, session: session)
            guard let self, !Task.isCancelled, self.session == session else { return }
            refreshTask = nil
            if let latest { setOthers(latest) }
            if refreshAgain {
                refreshAgain = false
                refresh()
            }
        }
    }

    private func setOthers(_ sessions: [RemotePlayback]) {
        others = sessions.filter { !$0.current }
        dismissed.formIntersection(others.map(\.id))
        updateOffer()
        expiry?.cancel()
        // A player that goes quiet sends no event, so look again while one is listed.
        guard isForeground, !others.isEmpty else { return }
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            self?.refresh()
        }
    }

    private func updateOffer() {
        let next = playback.nowPlaying.isPlaying ? nil : others.first { other in
            guard !dismissed.contains(other.id) else { return false }
            // Paused on the song this device has: most likely the one it just took over.
            if other.paused, let id = other.track.trackID, playback.nowPlaying.currentID == .library(id) { return false }
            return other.plan(in: library()) != nil
        }
        if offer != next { offer = next }
    }

    private var shouldListen: Bool { !isForeground && session != nil && playback.nowPlaying.isPlaying }

    private func listenInBackground() {
        guard listener == nil, shouldListen, let session else { return }
        listener = Task { [weak self, events, retryDelay] in
            while !Task.isCancelled, self?.shouldListen == true {
                if let stream = try? await events.events(for: session) {
                    do {
                        for try await event in stream {
                            guard !Task.isCancelled else { return }
                            if case .playbackTransferred(let source, _) = event, source == self?.player.uuidString {
                                self?.receive(event, for: session)
                            }
                        }
                    } catch {
                        // Connects again below while music still plays.
                    }
                }
                do { try await Task.sleep(for: retryDelay) } catch { return }
            }
            if !Task.isCancelled { self?.listener = nil }
        }
    }

    private func show(_ message: String) {
        notice = message
        noticeTask?.cancel()
        noticeTask = Task { [weak self, noticeTime] in
            do { try await Task.sleep(for: noticeTime) } catch { return }
            self?.notice = nil
        }
    }
}
