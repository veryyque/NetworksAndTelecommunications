import Darwin
import Foundation

private enum Constants {
    static let joinTimeoutSeconds: UInt64 = 5
    static let noStateOrder: Int32 = -1
    static let nanosecondsPerMillisecond: UInt64 = 1_000_000
    static let joinTimeoutMs = joinTimeoutSeconds * 1000
    static let tickIntervalMs = 25
    static let serverHost = "snakes.ippolitov.me"
    static let serverPort: UInt16 = 9193
    static let joinRecoveryMs: UInt64 = 3000
    static let peerTimeoutMs: UInt64 = 1000
    static let retryMs: UInt64 = 100
    static let configPollMs: UInt64 = 500
    static let pingMs: UInt64 = 100
}

//управление участием в игре
final class CourseSession {
    enum Event { //сообщаемые события
        case snapshot(Game, Int)//игровое состояние и id локального игрока
        case notice(String)
        case disconnected(String)
    }

    struct Request { //структура для повторной отправки сообщ
        var message: Wire
        var bytes: Data
        var lastSent: UInt64
        let deadline: UInt64

        var isPing: Bool {
            if case .ping = message.type { return true }
            return false
        }

        var isStatusChange: Bool {
            if case .playerStatusChange = message.type { return true }
            return false
        }
    }

    //параметры игры
    let gameName: String
    let playerName: String
    private let playing: Bool
    private let target: Endpoint? //адрес выбранной игры, ЕСЛИ ИЗВЕСТЕН
    let needsLocalEndpointCheck: Bool

    //сетевое вз
    private let queue = DispatchQueue(label: "snakes.course-session")
    var transport: GameTransport?
    var server: Endpoint? //текущий адрес MASTER
    private var timer: DispatchSourceTimer?

    //параметры участников
    var playerID: Int32?
    var masterID: Int32?
    var addresses: [Int: Endpoint] = [:]
    var types: [Int: Snakes_V2_PlayerType] = [:]

    //надежность передачи датаграм
    var incoming = ReplyWindow()//кэш ответов на входящие сообщения
    var sequence: Int64 = 0 //счетчик сообщений
    var requests: [Int64: Request] = [:] //исходящие сооб ожидающие ACK
    private var steerSequence: Int64? //номер команды направления
    var joinSequence: Int64 = 0 //омер запроса подкл
    var leaveSequence: Int64? //номер запроса выхода

    //сост игры
    var lastGame: Game? //последнее коррект состояние
    var earlyState: Wire? //состояние пришло до подтверждения подключения
    var bufferedState: Wire.StateMsg? //временно сохр
    var config: Snakes_V2_GameConfig?
    var latestStatusSequence: Int64?
    var uncertainStatus: Snakes_V2_PlayerStatus?
    var lastOrder: Int32 = Constants.noStateOrder

    //временные парам
    var deadline: UInt64 = 0
    var lastReceived: UInt64 = 0
    var lastSent: UInt64 = 0
    private var lastDiscover: UInt64 = 0
    var stopped = false

    let notify: (Event) -> Void
    private let catalog: CourseCatalog?
    var host: LANHost?

    var handoff: (endpoint: Endpoint, sequence: Int64, sender: Int32, acknowledgement: Data)?
    var joinRecoveryUntil: UInt64?
    var triedEndpoints = Set<Endpoint>()

    typealias Wire = Snakes_V2_GameMessage
    var now: UInt64 { DispatchTime.now().uptimeNanoseconds / Constants.nanosecondsPerMillisecond }

    init(gameName: String, playerName: String, playing: Bool = true, discovered: DiscoveredGame? = nil, catalog: CourseCatalog? = nil, notify: @escaping (Event) -> Void) {
        self.gameName = gameName
        self.playerName = playerName
        self.playing = playing
        target = discovered?.id.master
        needsLocalEndpointCheck = discovered?.isCourseServer == false
        if let config = discovered?.announcement.config, Self.validConfig(config) { self.config = config }
        self.notify = notify
        self.catalog = catalog
    }

    //подключение к игре
    func start() {
        queue.async { [self] in
            do {
                server = try target ?? Self.resolveServer()
                try openTransport()
                try join()
                startTimer()
            } catch { finish(error.localizedDescription) }
        }
    }
    
    //запуск локально - я MASTER
    func startHosting(_ game: Game) {
        queue.async { [self] in
            do {
                try openTransport()
                becomeHost(game, id: GameRules.firstPlayerID)
                startTimer()
            } catch { finish(error.localizedDescription) }
        }
    }

    private func openTransport() throws {
        transport = try UDPTransport(queue: queue) { [weak self] bytes, endpoint, multicast in
            guard let self else { return }
            if multicast {
                let key = self.transport?.catalogueEndpoint(for: endpoint) ?? endpoint
                let isOwnGame = self.host != nil && self.transport?.matchesLocalEndpoint(endpoint) == true
                self.catalog?.observe(bytes, from: key, multicast: true, ownGame: isOwnGame)
            } else {
                self.catalog?.observe(bytes, from: endpoint, multicast: false)
            }
            if multicast { self.receiveRecoveryAnnouncement(bytes, from: endpoint) }
            else { self.receive(bytes, from: endpoint) }
        }
    }
    
    //разрешаю каталогу игр отправлять запросы чз транспорт сессии
    func requestCatalog(at endpoint: Endpoint, bytes: Data) {
        queue.async { [weak self] in
            try? self?.transport?.send(bytes, to: endpoint)
        }
    }

    func join() throws {
        if let server { triedEndpoints.insert(server) }
        var payload = Wire.JoinMsg()
        payload.gameName = gameName
        payload.playerType = .human
        payload.playerName = playerName
        payload.requestedStatus = playing ? .playing : .viewing
        deadline = now + Constants.joinTimeoutMs
        joinSequence = try send(.join(payload))
        if let server { print("Join #\(joinSequence) отправлен на \(server.address):\(server.port)") }
    }

    func retryJoin(at endpoint: Endpoint) throws {
        guard let transport, let original = requests[joinSequence],
              case .join = original.message.type else { throw Failure("Исходный Join потерян") }
        let time = now
        guard playerID == nil, time < deadline else { return }
        // Повторный Join использует общий пятисекундный тайм-аут.
        triedEndpoints.insert(endpoint)
        server = endpoint
        incoming = ReplyWindow()
        earlyState = nil
        bufferedState = nil
        joinRecoveryUntil = nil
        try transport.send(original.bytes, to: endpoint)
        lastSent = time
        requests[joinSequence] = Request(message: original.message, bytes: original.bytes,
                                         lastSent: time, deadline: deadline)
    }

    private func startTimer() {
        let ticker = DispatchSource.makeTimerSource(queue: queue)
        ticker.schedule(deadline: .now(), repeating: .milliseconds(Constants.tickIntervalMs))
        ticker.setEventHandler { [weak self] in
            guard let self else { return }
            if let host = self.host { host.tick(now: self.now) }
            else { self.maintainConnection() }
        }
        timer = ticker
        ticker.resume()
    }

    func enableGrowth() {
        queue.async { [self] in
            if let host { host.enableGrowth(for: host.id, now: now); return }
            guard let playerID, leaveSequence == nil,
                  lastGame?.players[Int(playerID)]?.growthCheat == false else { return }
            do { try send(.enableGrowth(.init())) }
            catch { notify(.notice(error.localizedDescription)) }
        }
    }

    func steer(_ direction: Direction) {
        queue.async { [self] in
            if let host {
                guard host.game.players[host.id]?.body.isEmpty == false else { return }
                host.steer(direction)
                return
            }
            guard let playerID, leaveSequence == nil,
                  lastGame?.players[Int(playerID)]?.body.isEmpty == false else { return }
            var command = Wire.SteerMsg()
            command.direction = LANHost.wireDirection(direction)
            if let steerSequence { requests.removeValue(forKey: steerSequence) }
            steerSequence = try? send(.steer(command))
        }
    }

    func changeStatus(playing: Bool) {
        queue.async { [self] in
            if let host { host.changeStatus(playing, now: now); return }
            guard playerID != nil, leaveSequence == nil else { return }
            var status = Wire.PlayerStatusChangeMsg()
            status.status = playing ? .playing : .viewing
            do { try send(.playerStatusChange(status)) }
            catch { notify(.notice(error.localizedDescription)) }
        }
    }

    func leave() {
        queue.async { [self] in
            guard !stopped, leaveSequence == nil else { return }
            if let host { host.leave(now: now); return }
            guard playerID != nil else { finish(""); return }
            do { leaveSequence = try send(.leave(.init())) }
            catch { finish(error.localizedDescription) }
        }
    }
    
    //опр айпи сервера
    static func resolveServer() throws -> Endpoint {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var addresses: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(Constants.serverHost, String(Constants.serverPort), &hints, &addresses) == 0,
              let addresses, let address = addresses.pointee.ai_addr
        else { throw Failure("Не удалось найти IPv4-адрес сервера курса") }

        defer { freeaddrinfo(addresses) }

        var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard getnameinfo(address, addresses.pointee.ai_addrlen, &host, socklen_t(host.count),
                          nil, 0, NI_NUMERICHOST) == 0
        else { throw Failure("Не удалось прочитать IPv4-адрес сервера курса") }

        return Endpoint(address: String(cString: host), port: Constants.serverPort)
    }
    
    //создаю ведущего
    private func becomeHost(_ game: Game, id: Int, inherited: Bool = false) {
        guard let transport else { return }
        let baseOrder = inherited ? lastOrder : 0
        let host = LANHost(game: game, id: id, order: baseOrder, sequence: sequence,
                           addresses: addresses, types: types, transport: transport, now: now,
                           notify: notify, stop: { [weak self] in self?.finish($0) })
        self.host = host
        if inherited {
            for number in requests.keys.sorted() {
                guard let request = requests[number] else { continue }
                if request.isStatusChange && number != latestStatusSequence { continue }
                host.applyLocalRequest(request.message)
            }
        }
        requests.removeAll()
        host.start(now: now, inherited: inherited)
    }

    private func failoverPeer(_ id: Int32?, at endpoint: Endpoint? = nil) -> String {
        let key = id.map { Int($0) }
        let role = key.flatMap { lastGame?.players[$0]?.role.rawValue } ?? "?"
        let address = endpoint ?? key.flatMap { addresses[$0] }
        let peer = address.map { "\($0.address):\($0.port)" } ?? "?"
        return "id=\(id.map { String($0) } ?? "?") role=\(role) endpoint=\(peer)"
    }

    func switchMaster(id: Int32, endpoint: Endpoint) {
        print("[FAILOVER] switchMaster: я {\(failoverPeer(playerID))}, прежний MASTER {\(failoverPeer(masterID, at: server))}, новый MASTER {\(failoverPeer(id, at: endpoint))}; роли по последнему State")
        server = endpoint
        masterID = id
        incoming = ReplyWindow()
        lastReceived = now
        bufferedState = nil
        for (seq, var request) in requests {
            request.message.receiverID = id
            guard let bytes = try? Envelope.encode(request.message) else { continue }
            request.bytes = bytes
            request.lastSent = now
            try? transport?.send(bytes, to: endpoint)
            requests[seq] = request
        }
    }

    func promote() {
        print("[FAILOVER] promote: кандидат {\(failoverPeer(playerID))}, прежний MASTER {\(failoverPeer(masterID, at: server))}, сохранённое поле=\(lastGame != nil)")
        guard var game = lastGame, let playerID, let masterID else {
            finish("Нет сохранённого состояния для смены ведущего")
            return
        }
        print("[FAILOVER] promote: принимаю роль MASTER, id=\(playerID)")
        guard leaveSequence == nil else { finish(""); return }
        game.leave(Int(masterID))
        becomeHost(game, id: Int(playerID), inherited: true)
    }

    private func masterTimedOut() {
        print("[FAILOVER] masterTimedOut: я {\(failoverPeer(playerID))}, истёк тайм-аут MASTER {\(failoverPeer(masterID, at: server))}, stateOrder=\(lastOrder)")
        guard let playerID, let game = lastGame,
              let deputy = game.players.first(where: { $0.value.role == .deputy })?.key else {
            finish("Связь с ведущим потеряна")
            return
        }
        print("[FAILOVER] masterTimedOut: заместитель {\(failoverPeer(Int32(deputy)))}")
        if deputy == Int(playerID) { promote(); return }
        guard let endpoint = addresses[deputy], masterID != Int32(deputy) else {
            if addresses[deputy] == nil {
                print("[FAILOVER] Заместитель недоступен: в addresses нет IP и порта для DEPUTY id=\(deputy)")
            }
            if masterID == Int32(deputy) {
                print("[FAILOVER] Заместитель недоступен: DEPUTY id=\(deputy) уже выбран ведущим, тайм-аут истёк снова")
            }
            finish("Заместитель недоступен")
            return
        }
        switchMaster(id: Int32(deputy), endpoint: endpoint)
    }

    func maintainConnection() {
        guard let transport, let server else { return }
        let time = now
        if stopped { return }

        // Подключение подтверждено после ACK на Join и получения конфигурации.
        let awaitingJoin = playerID == nil || config == nil
        if awaitingJoin, time >= deadline {
            finish("Ведущий не прислал подтверждение Join или параметры игры за \(Constants.joinTimeoutSeconds) секунд")
            return
        }

        // Последние три секунды общего тайм-аута ищем новый адрес игры.
        // Пока он не найден, продолжаем повторно отправлять исходный Join.
        if playerID == nil, target != nil, triedEndpoints.count == 1,
           joinRecoveryUntil == nil, time < deadline,
           deadline - time <= Constants.joinRecoveryMs {
            joinRecoveryUntil = deadline
        }

        if let leaveSequence, requests[leaveSequence]?.deadline ?? 0 <= time {
            finish("")
            return
        }

        if !awaitingJoin, time - lastReceived >= Constants.peerTimeoutMs {
            if leaveSequence != nil { finish("") } else { masterTimedOut() }
            return
        }

        for (number, var request) in requests {
            if time >= request.deadline {
                requests.removeValue(forKey: number)
            } else if time - request.lastSent >= Constants.retryMs {
                if (try? transport.send(request.bytes, to: server)) != nil {
                    request.lastSent = time
                    lastSent = time
                    requests[number] = request
                }
            }
        }

        if leaveSequence == nil, config == nil, time - lastDiscover >= Constants.configPollMs {
            _ = try? send(.discover(.init()), reliable: false)
            lastDiscover = time
        }

        if playerID != nil, leaveSequence == nil {
            if now - lastSent >= Constants.pingMs, !requests.values.contains(where: { $0.isPing }) {
                _ = try? send(.ping(.init()))
            }
        }
    }

    func finish(_ message: String) {
        guard !stopped else { return }
        stopped = true
        earlyState = nil
        bufferedState = nil
        timer?.cancel()
        timer = nil
        transport = nil
        host = nil
        requests.removeAll()
        notify(.disconnected(message))
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ description: String) { errorDescription = description }
    }
}
