import Foundation

private enum Constants {
    static let catalogPollSeconds = 1
    static let localProbeLifetime: Duration = .seconds(1)
    static let announcementLifetime: Duration = .seconds(3)
    static let protocolVersion: UInt32 = 2
    static let loopbackAddress = "127.0.0.1"
    static let maxLocalProbes = 128
    static let gameNameBytes = 1...32
}

struct DiscoveredGame: Identifiable {
    let id: GameDirectory<Snakes_V2_GameAnnouncement>.Key
    let announcement: Snakes_V2_GameAnnouncement
    let isCourseServer: Bool
    let isOwnGame: Bool
}

final class CourseCatalog {

    private let queue = DispatchQueue(label: "snakes.course-catalog")
    private let update: ([DiscoveredGame], Bool) -> Void
    private var transport: UDPTransport?
    private weak var session: CourseSession?
    private var server: Endpoint?
    private var timer: DispatchSourceTimer?
    private var entries = GameDirectory<Snakes_V2_GameAnnouncement>()
    private var ownGameKey: DiscoveredGame.ID?
    private var localProbes: [Endpoint: ContinuousClock.Instant] = [:]
    private var confirmedLocal: [Endpoint: ContinuousClock.Instant] = [:]
    private var lastReply: ContinuousClock.Instant?
    private var resolvingServer = false
    private var sequence: Int64 = 0

    init(update: @escaping ([DiscoveredGame], Bool) -> Void) {
        self.update = update
    }

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            openTransport()
            let ticker = DispatchSource.makeTimerSource(queue: queue)
            ticker.schedule(deadline: .now(), repeating: .seconds(Constants.catalogPollSeconds))
            ticker.setEventHandler { [weak self] in self?.poll() }
            timer = ticker
            ticker.resume()
        }
    }
    
    //переключаю на сокет игровой сессии, когда начинаю играть, и обратно, когда выход
    func useSession(_ session: CourseSession?, start: (() -> Void)? = nil) {
        queue.async { [self] in
            self.session = session

            if session != nil { transport = nil }
            else if timer != nil {
                if let ownGameKey { entries.remove(ownGameKey) }
                ownGameKey = nil
                openTransport()
                publish(at: .now)
            }

            start?()
        }
    }

    //получение объявлений
    func observe(_ bytes: Data, from endpoint: Endpoint, multicast: Bool, ownGame: Bool = false) {
        queue.async { [weak self] in
            guard let self, self.timer != nil else { return }
            self.receive(bytes, from: endpoint, multicast: multicast, ownGame: ownGame)
        }
    }

    private func openTransport() {
        guard transport == nil, session == nil else { return }

        transport = try? UDPTransport(queue: queue) { [weak self] data, endpoint, multicast in
            guard let self else { return }
            let key = multicast ? self.transport?.catalogueEndpoint(for: endpoint) ?? endpoint : endpoint
            self.receive(data, from: key, multicast: multicast)
        }
    }

    func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            transport = nil
            server = nil
            lastReply = nil
            entries = GameDirectory()
            ownGameKey = nil
            localProbes.removeAll()
            confirmedLocal.removeAll()
        }
    }

    //проверка актуальности списка игр
    private func poll() {
        let now = ContinuousClock.now

        localProbes = localProbes.filter { now - $0.value < Constants.localProbeLifetime }
        confirmedLocal = confirmedLocal.filter { now - $0.value < Constants.announcementLifetime }

        publish(at: now)

        if server == nil, !resolvingServer {
            resolvingServer = true

            DispatchQueue.global(qos: .utility).async { [weak self] in
                let endpoint = try? CourseSession.resolveServer()

                self?.queue.async { [weak self] in
                    guard let self else { return }
                    self.resolvingServer = false
                    if self.timer != nil { self.server = endpoint }
                }
            }
        }

        if let server { discover(at: server) }
    }
    
    //отправка запроса какие игры есть
    private func discover(at endpoint: Endpoint) {
        var request = Snakes_V2_GameMessage()
        request.protocolVersion = Constants.protocolVersion
        sequence += 1
        request.msgSeq = sequence
        request.discover = .init()

        guard let data = try? Envelope.encode(request) else { return }

        if let session { session.requestCatalog(at: endpoint, bytes: data) }
        else { try? transport?.send(data, to: endpoint) }
    }

    //получение объявлений + добавл их в каталог
    private func receive(_ data: Data, from endpoint: Endpoint, multicast: Bool, ownGame: Bool = false) {
        guard multicast || endpoint == server || localProbes[endpoint] != nil,
              let message = try? Envelope.decode(data),
              case let .announcement(announcement) = message.type else { return }

        let now = ContinuousClock.now

        if !multicast, endpoint == server {
            lastReply = now
        } else if !multicast {
            localProbes.removeValue(forKey: endpoint)
            confirmedLocal[endpoint] = now
        } else if endpoint.address == Constants.loopbackAddress, !ownGame, confirmedLocal[endpoint] == nil {
            // A proxy may loop our multicast back with a different source port.
            // Only add that local port if the real listener answers a unicast Discover.
            if localProbes[endpoint] == nil, localProbes.count < Constants.maxLocalProbes {
                localProbes[endpoint] = now
                discover(at: endpoint)
            }
            return
        } else if endpoint.address == Constants.loopbackAddress, !ownGame {
            confirmedLocal[endpoint] = now
        }

        for game in announcement.games where Constants.gameNameBytes.contains(game.gameName.utf8.count) {
            let key = DiscoveredGame.ID(game: game.gameName, master: endpoint)
            if ownGame { ownGameKey = key }
            entries.observe(game, key: key, at: now)
        }

        publish(at: now)
    }

    //обновление каталога
    private func publish(at now: ContinuousClock.Instant) {
        let games = entries.active(at: now).map { key, announcement in
            DiscoveredGame(id: key, announcement: announcement, isCourseServer: key.master == server,
                           isOwnGame: key == ownGameKey)
        }.sorted {
            if $0.id.game != $1.id.game {
                return $0.id.game.localizedStandardCompare($1.id.game) == .orderedAscending
            }
            return ($0.id.master.address, $0.id.master.port) < ($1.id.master.address, $1.id.master.port)
        }

        update(games, lastReply.map { now - $0 < Constants.announcementLifetime } ?? false)
    }
}
