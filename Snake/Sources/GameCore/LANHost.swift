import Foundation

private enum Constants {
    static let noSequence: Int64 = -1
    static let leaveTimeoutMs: UInt64 = 1000
    static let peerTimeoutMs: UInt64 = 1000
    static let announcementMs: UInt64 = 1000
    static let retryMs: UInt64 = 100
    static let pingMs: UInt64 = 100
    static let maxReplyEndpoints = 128
    static let maxPendingPackets = 64
    // State, Ping, смена ведущего, назначение заместителя и передача управления.
    static let reservedSlots = 5
    static let errorLimit = maxPendingPackets - reservedSlots
}

//управление игрой со стороны МАСТЕРА
final class LANHost {
    typealias Wire = Snakes_V2_GameMessage
    private struct Peer {
        let endpoint: Endpoint
        var snapshotSourceIP: String?
        var received: UInt64
        var sent: UInt64
        var deferredRoles: [Wire.NodeRoleChangeMsg] = []
        var needsState = false
        var statusOrder: Int64 = Constants.noSequence
        var pending: [Int64: Pending] = [:]
    }
    private struct Pending { //инфо о сообщении на которое ожидается подтв
        let message: Wire
        let bytes: Data
        var sent: UInt64
    }
    private struct JoinErrors {
        var pending: [Int64: Pending] = [:]
        var lastActivity: UInt64
    }
    private enum Exit {
        case waiting(peer: Int, message: Wire.OneOf_Type, until: UInt64)
        case snapshot(peer: Int, sequence: Int64, until: UInt64) //отправка заму состояние игры
        case role(peer: Int, sequence: Int64, until: UInt64) //сообщ о назначении мастера
    }

    private(set) var game: Game
    private(set) var order: Int32
    let id: Int
    private let pendingLimit: Int
    private let transport: GameTransport
    private let notify: (CourseSession.Event) -> Void
    private let stop: (String) -> Void
    private var peers: [Int: Peer]
    private var replies: [Endpoint: ReplyWindow] = [:]
    private var types: [Int: Snakes_V2_PlayerType]
    private var rejected: [Endpoint: JoinErrors] = [:]
    private var sequence: Int64
    private var turn: UInt64
    private var lastAnnouncement: UInt64 = 0
    private var exit: Exit?

    init(game: Game, id: Int, order: Int32 = 0, sequence: Int64 = 0,
        addresses: [Int: Endpoint] = [:], types: [Int: Snakes_V2_PlayerType] = [:],
        transport: GameTransport, now: UInt64, pendingLimit: Int = Constants.maxPendingPackets,
        notify: @escaping (CourseSession.Event) -> Void, stop: @escaping (String) -> Void) {
        self.pendingLimit = min(Constants.maxPendingPackets, max(1, pendingLimit))
        self.game = game
        self.id = id
        self.order = order
        self.sequence = sequence
        self.transport = transport
        self.notify = notify
        self.stop = stop
        self.types = types
        peers = addresses.filter { $0.key != id && game.players[$0.key] != nil }
            .mapValues { Peer(endpoint: $0, received: now, sent: now) }
        for peer in peers.values { replies[peer.endpoint] = ReplyWindow() }
        turn = now + UInt64(game.interval)
    }

    // При повышении собственные команды выполняются локально до первого State.
    func applyLocalRequest(_ message: Wire) {
        switch message.type {
        case let .steer(command):
            game.steer(Self.direction(command.direction), id: id, sequence: message.msgSeq)
        case let .playerStatusChange(change):
            do { try game.setPlaying(change.status == .playing, id: id) }
            catch { notify(.notice(error.localizedDescription)) }
        case .enableGrowth:
            game.players[id]?.growthCheat = true
        default: break
        }
    }

    func start(now: UInt64, inherited: Bool = false) {
        publish(now: now, changed: inherited)
        if inherited {
            for peer in peers.keys {
                var role = Wire.NodeRoleChangeMsg()
                role.senderRole = .master
                role.stateOrder = order
                sendRole(role, to: peer, now: now)
            }
            notifyDeputy(now: now)
        }
        announce(now: now)
    }

    
    func steer(_ direction: Direction) {
        guard exit == nil else { return }
        guard let seq = nextSequence() else { return }
        game.steer(direction, id: id, sequence: seq)
    }

    func enableGrowth(for player: Int, now: UInt64) {
        guard exit == nil, game.players[player] != nil, game.players[player]?.growthCheat != true else { return }
        game.players[player]?.growthCheat = true
        publish(now: now)
    }

    func changeStatus(_ playing: Bool, now: UInt64) {
        guard exit == nil else { return }
        do {
            let changed = game.players[id]?.body.isEmpty == playing
            try game.setPlaying(playing, id: id)
            if changed { publish(now: now) }
        } catch { notify(.notice(error.localizedDescription)) }
    }

    func leave(now: UInt64) {
        guard exit == nil else { return }
        guard let deputy, peers[deputy] != nil, order < Int32.max else { stop(""); return }
        sendHandoff(.state(state()), to: deputy, until: now + Constants.leaveTimeoutMs, now: now)
    }

    private func sendHandoff(_ message: Wire.OneOf_Type, to peer: Int, until: UInt64, now: UInt64) {
        guard let seq = send(message, to: peer, now: now) else {
            exit = .waiting(peer: peer, message: message, until: until)
            return
        }
        if case .state = message {
            exit = .snapshot(peer: peer, sequence: seq, until: until)
        } else {
            exit = .role(peer: peer, sequence: seq, until: until)
        }
    }

    func tick(now: UInt64) {
        if let exit {
            switch exit {
            case let .waiting(peer, message, until):
                guard now < until else { stop(""); return }
                sendHandoff(message, to: peer, until: until, now: now)
            case let .snapshot(_, _, until), let .role(_, _, until):
                if now >= until { stop(""); return }
            }
        } else {
            let expired = peers.filter { now - $0.value.received >= Constants.peerTimeoutMs }.map(\.key)
            if !expired.isEmpty {
                let previous = deputy
                for peer in expired { remove(peer) }
                publish(now: now)
                if deputy != previous { notifyDeputy(now: now) }
            }
            if now >= turn {
                turn = now + UInt64(game.interval)
                game.tick()
                publish(now: now)
            }
            if now - lastAnnouncement >= Constants.announcementMs { announce(now: now) }

        }
        
        for (endpoint, errors) in rejected {
            if now - errors.lastActivity >= Constants.peerTimeoutMs {
                rejected.removeValue(forKey: endpoint)
                continue
            }
            for (seq, item) in errors.pending where now - item.sent >= Constants.retryMs {
                transmit(item.bytes, to: endpoint, now: now)
                rejected[endpoint]?.pending[seq]?.sent = now
            }
        }
        for peer in peers.keys {
            retryDeferred(for: peer, now: now)
            guard let current = peers[peer] else { continue }
            for (seq, var pending) in current.pending where now - pending.sent >= Constants.retryMs {
                try? transport.send(pending.bytes, to: current.endpoint)
                pending.sent = now
                peers[peer]?.pending[seq] = pending
                peers[peer]?.sent = now
            }
            if exit == nil, let sent = peers[peer]?.sent, now - sent >= Constants.pingMs {
                // При занятой очереди время отправки не меняется, следующий tick повторит попытку.
                guard send(.ping(.init()), to: peer, now: now) != nil else { continue }
            }
        }
    }
    
    //обработка десериализованного сообщения
    func receive(_ message: Wire, from endpoint: Endpoint, now: UInt64) {
        if case .discover = message.type {
            if exit == nil { announce(to: endpoint, now: now) }
            return
        }
        guard message.gameName == game.name, let type = message.type else { return }
        if case .ack = type {
            guard let peer = authenticated(message, endpoint), peers[peer]?.pending[message.msgSeq] != nil else {
                if !message.hasSenderID, message.hasReceiverID, message.receiverID == Int32(id),
                    rejected[endpoint]?.pending.removeValue(forKey: message.msgSeq) != nil {
                    rejected[endpoint]?.lastActivity = now
                    if rejected[endpoint]?.pending.isEmpty == true { rejected.removeValue(forKey: endpoint) }
                }
                return
            }
            peers[peer]?.received = now
            peers[peer]?.pending.removeValue(forKey: message.msgSeq)
            handleExitAck(peer: peer, sequence: message.msgSeq, now: now)
            return
        }

        switch replies[endpoint]?.lookup(message.msgSeq) ?? .new {
        case let .cached(bytes):
            if !message.hasSenderID {
                guard case .join = type else { return }
            } else if authenticated(message, endpoint) == nil {
                guard case .leave = type, message.hasReceiverID, message.receiverID == Int32(id),
                    let cached = try? Envelope.decode(bytes), cached.receiverID == message.senderID else { return }
            }
            if let peer = authenticated(message, endpoint) { peers[peer]?.received = now }
            rejected[endpoint]?.lastActivity = now
            transmit(bytes, to: endpoint, now: now)
            return
        case .expired: return
        case .new: break
        }

        if case let .join(join) = type {
            guard exit == nil, !message.hasSenderID, join.gameName == game.name else { return }
            joinPlayer(join, request: message, endpoint: endpoint, now: now)
            return
        }
        guard let peer = authenticated(message, endpoint) else { return }
        if exit != nil {
            if case .ping = type { acknowledge(message, endpoint: endpoint, id: peer, now: now) }
            return
        }
        switch type {
        case .ping:
            acknowledge(message, endpoint: endpoint, id: peer, now: now)
        case .enableGrowth:
            enableGrowth(for: peer, now: now)
            acknowledge(message, endpoint: endpoint, id: peer, now: now)
        case let .steer(command):
            if game.players[peer]?.body.isEmpty == false {
                game.steer(Self.direction(command.direction), id: peer, sequence: message.msgSeq)
            }
            acknowledge(message, endpoint: endpoint, id: peer, now: now)
        case let .playerStatusChange(status):
            if let previous = peers[peer]?.statusOrder, message.msgSeq > previous {
                let playing = status.status == .playing
                let changed = game.players[peer]?.body.isEmpty == playing
                do {
                    try game.setPlaying(playing, id: peer)
                    acknowledge(message, endpoint: endpoint, id: peer, now: now)
                    if changed { publish(now: now) }
                    else { sendState(state(), to: peer, now: now) }
                } catch {
                    // Пока нет места для Error, повтор запроса должен пройти обработку заново.
                    guard reject(message, reason: error.localizedDescription, endpoint: endpoint,
                                 peer: peer, now: now) else { return }
                }
                peers[peer]?.statusOrder = message.msgSeq
            } else {
                acknowledge(message, endpoint: endpoint, id: peer, now: now)
            }
        case .leave:
            acknowledge(message, endpoint: endpoint, id: peer, now: now)
            let previous = deputy
            remove(peer)
            publish(now: now)
            if previous != deputy { notifyDeputy(now: now) }
        default: return
        }
        peers[peer]?.received = now
    }

    private func joinPlayer(_ join: Wire.JoinMsg, request: Wire, endpoint: Endpoint, now: UInt64) {
        guard GameRules.playerNameBytes.contains(join.playerName.utf8.count) else { return }
        if let existing = peers.first(where: { $0.value.endpoint == endpoint })?.key {
            peers[existing]?.received = now
            acknowledge(request, endpoint: endpoint, id: existing, now: now)
            sendState(state(), to: existing, now: now)
            return
        }
        
        guard replies[endpoint] != nil || replies.count < Constants.maxReplyEndpoints else { return }
        if replies[endpoint] == nil { replies[endpoint] = ReplyWindow() }
        let previous = deputy
        do {
            let id = try game.join(name: join.playerName, playing: join.requestedStatus == .playing)
            peers[id] = Peer(endpoint: endpoint, received: now, sent: now)
            types[id] = join.playerType
            acknowledge(request, endpoint: endpoint, id: id, now: now)
            announce(to: endpoint, now: now)
            publish(now: now)
            if previous != deputy { notifyDeputy(now: now) }
        } catch {
            guard reject(request, reason: error.localizedDescription, endpoint: endpoint,
                         peer: nil, now: now) else { return }
        }
    }

    private func authenticated(_ message: Wire, _ endpoint: Endpoint) -> Int? {
        let peer = Int(message.senderID)
        guard message.hasSenderID, message.hasReceiverID, message.receiverID == Int32(id),
            peers[peer]?.endpoint == endpoint else { return nil }
        return peer
    }

    private var deputy: Int? { game.players.first(where: { $0.value.role == .deputy })?.key }

    private func remove(_ peer: Int) {
        game.leave(peer)
        peers.removeValue(forKey: peer)
        types.removeValue(forKey: peer)
    }
    
    //передача полномочий ведущего
    private func handleExitAck(peer: Int, sequence: Int64, now: UInt64) {
        switch exit {
        case let .snapshot(deputy, expected, until) where peer == deputy && sequence == expected:
            var role = Wire.NodeRoleChangeMsg()
            role.senderRole = .normal
            role.receiverRole = .master
            role.stateOrder = order + 1
            sendHandoff(.nodeRoleChange(role), to: deputy, until: until, now: now)
        case let .role(deputy, expected, _) where peer == deputy && sequence == expected:
            stop("")
        default: break
        }
    }
    
    
    private func notifyDeputy(now: UInt64) {
        guard let deputy else { return }
        var role = Wire.NodeRoleChangeMsg()
        role.receiverRole = .deputy
        role.stateOrder = order
        sendRole(role, to: deputy, now: now)
    }

    private func sendState(_ snapshot: Wire.StateMsg, to peer: Int, now: UInt64) {
        let number = send(.state(snapshot), to: peer, now: now)
        peers[peer]?.needsState = number == nil
    }

    private func sendRole(_ role: Wire.NodeRoleChangeMsg, to peer: Int, now: UInt64) {
        guard send(.nodeRoleChange(role), to: peer, now: now) != nil else {
            peers[peer]?.deferredRoles.append(role)
            return
        }
    }

    private func retryDeferred(for peer: Int, now: UInt64) {
        // До первой отправки у уведомления ещё нет msg_seq.
        while let role = peers[peer]?.deferredRoles.first {
            guard send(.nodeRoleChange(role), to: peer, now: now) != nil else { return }
            peers[peer]?.deferredRoles.removeFirst()
        }
        if exit == nil, peers[peer]?.needsState == true {
            sendState(state(), to: peer, now: now)
        }
    }

    private func nextSequence() -> Int64? {
        guard sequence < Int64.max else { stop("Исчерпан счётчик сообщений"); return nil }
        sequence += 1
        return sequence
    }

    private func packet(_ type: Wire.OneOf_Type, sequence: Int64, peer: Int?) -> Wire {
        var message = Wire()
        message.protocolVersion = Envelope.protocolVersion
        message.msgSeq = sequence
        message.type = type
        if case .announcement = type { return message }
        message.gameName = game.name
        message.senderID = Int32(id)
        if let peer { message.receiverID = Int32(peer) }
        return message
    }

    private func send(_ type: Wire.OneOf_Type, to peer: Int, now: UInt64) -> Int64? {
        guard let endpoint = peers[peer]?.endpoint else { return nil }
        guard sequence < Int64.max else { stop("Исчерпан счётчик сообщений"); return nil }
        let seq = sequence + 1
        var pending = peers[peer]?.pending ?? [:]
        pending = pending.filter { seq - $0.key < ReplyWindow.windowSize }
        switch type {
        case .state:
            pending = pending.filter { item in
                if case .state = item.value.message.type { return false }
                return true
            }
        case .ping:
            for (number, item) in pending {
                if case .ping = item.message.type { return number }
            }
        default: break
        }
        let errors = rejected[endpoint]?.pending.keys.filter { seq - $0 < ReplyWindow.windowSize }.count ?? 0
        let count = pending.count + errors
        if case .error = type, count >= Constants.errorLimit { return nil }
        guard count < pendingLimit else { return nil }
        sequence = seq
        pruneErrors(at: endpoint, sequence: seq)
        var message = packet(type, sequence: seq, peer: peer)
        if case var .state(snapshot) = type, endpoint.address != UDPTransport.loopbackAddress,
           snapshot.state.players.players.contains(where: { $0.ipAddress == UDPTransport.loopbackAddress }) {
            if peers[peer]?.snapshotSourceIP == nil {
                peers[peer]?.snapshotSourceIP = transport.sourceAddress(toward: endpoint)
            }
            if let address = peers[peer]?.snapshotSourceIP {
                for index in snapshot.state.players.players.indices where snapshot.state.players.players[index].ipAddress == UDPTransport.loopbackAddress {
                    snapshot.state.players.players[index].ipAddress = address
                }
                message.type = .state(snapshot)
            }
        }
        guard let bytes = encode(message) else { return nil }
        pending[seq] = Pending(message: message, bytes: bytes, sent: now)
        peers[peer]?.pending = pending
        peers[peer]?.sent = now
        try? transport.send(bytes, to: endpoint)
        return seq
    }

    private func encode(_ message: Wire) -> Data? {
        do { return try Envelope.encode(message) }
            catch {
            stop("Не удалось сформировать пакет v2: \(error)")
            return nil
        }
    }

    private func transmit(_ bytes: Data, to endpoint: Endpoint, now: UInt64) {
        do {
            try transport.send(bytes, to: endpoint)
            if let peer = peers.first(where: { $0.value.endpoint == endpoint })?.key {
                peers[peer]?.sent = now
            }
        } catch { return }
    }

    private func acknowledge(_ request: Wire, endpoint: Endpoint, id: Int, now: UInt64) {
        let ack = packet(.ack(.init()), sequence: request.msgSeq, peer: id)
        guard let bytes = encode(ack) else { return }
        replies[endpoint]?.commit(request.msgSeq, response: bytes)
        transmit(bytes, to: endpoint, now: now)
    }

    private func pruneErrors(at endpoint: Endpoint, sequence: Int64) {
        guard let errors = rejected[endpoint] else { return }
        let active = errors.pending.filter { sequence - $0.key < ReplyWindow.windowSize }
        if active.isEmpty { rejected.removeValue(forKey: endpoint) }
        else { rejected[endpoint]?.pending = active }
    }

    private func reject(_ request: Wire, reason: String, endpoint: Endpoint, peer: Int?, now: UInt64) -> Bool {
        var error = Wire.ErrorMsg()
        error.errorMessage = reason
        error.requestSeq = request.msgSeq
        if let peer {
            guard let seq = send(.error(error), to: peer, now: now),
                  let bytes = peers[peer]?.pending[seq]?.bytes else { return false }
            replies[endpoint]?.commit(request.msgSeq, response: bytes)
            return true
        }

        guard let seq = nextSequence() else { return false }
        pruneErrors(at: endpoint, sequence: seq)
        guard (rejected[endpoint]?.pending.count ?? 0) < Constants.errorLimit else { return false }
        let message = packet(.error(error), sequence: seq, peer: nil)
        guard let bytes = encode(message) else { return false }
        replies[endpoint]?.commit(request.msgSeq, response: bytes)
        rejected[endpoint, default: JoinErrors(lastActivity: now)].pending[seq] =
            Pending(message: message, bytes: bytes, sent: now)
        rejected[endpoint]?.lastActivity = now
        transmit(bytes, to: endpoint, now: now)
        return true
    }

    private func publish(now: UInt64, changed: Bool = true) {
        if changed {
            guard order < Int32.max else { stop("Исчерпан счётчик состояния"); return }
            order += 1
        }
        notify(.snapshot(game, id))
        let snapshot = state()
        for peer in peers.keys { sendState(snapshot, to: peer, now: now) }
    }

    private func announce(to endpoint: Endpoint? = nil, now: UInt64) {
        guard let seq = nextSequence() else { return }
        var config = Snakes_V2_GameConfig()
        config.width = Int32(game.width)
        config.height = Int32(game.height)
        config.foodStatic = Int32(game.reserve)
        config.stateDelayMs = Int32(game.interval)
        var announcement = Snakes_V2_GameAnnouncement()
        announcement.gameName = game.name
        announcement.config = config
        announcement.players = players()
        var probe = Participant(name: "", role: .normal)
        announcement.canJoin = game.players.count < GameRules.maxParticipants && game.nextID < Int32.max
            && (try? game.spawn(&probe)) != nil
        var payload = Wire.AnnouncementMsg()
        payload.games = [announcement]
        guard let bytes = encode(packet(.announcement(payload), sequence: seq, peer: nil)) else { return }
        if let endpoint { transmit(bytes, to: endpoint, now: now) }
            else {
            lastAnnouncement = now
            _ = transport.announce(bytes)
        }
    }

    private func players() -> Snakes_V2_GamePlayers {
        var list = Snakes_V2_GamePlayers()
        list.players = game.players.keys.sorted().compactMap { id in
            guard let model = game.players[id] else { return nil }
            var player = Snakes_V2_GamePlayer()
            player.id = Int32(id)
            player.name = model.name
            player.growthCheat = model.growthCheat ?? false
            player.score = Int32(model.score)
            switch model.role {
            case .master: player.role = .master
            case .deputy: player.role = .deputy
            case .normal: player.role = .normal
            }
            player.type = types[id] ?? .human
            player.status = model.body.isEmpty ? .viewing : .playing
            if let endpoint = peers[id]?.endpoint {
                player.ipAddress = endpoint.address
                player.port = Int32(endpoint.port)
            }
            return player
        }
        return list
    }

    private func state() -> Wire.StateMsg {
        var message = Wire.StateMsg()
        message.state.stateOrder = order
        message.state.nextPlayerID = Int32(game.nextID)
        message.state.players = players()
        message.state.foods = game.food.map { Self.coord($0.x, $0.y) }
        message.state.snakes = game.players.compactMap { id, player in
            guard let head = player.body.first else { return nil }
            var snake = Snakes_V2_GameState.Snake()
            snake.playerID = Int32(id)
            snake.headDirection = Self.wireDirection(player.heading)
            snake.points = [Self.coord(head.x, head.y)]
            var run = Cell(0, 0)
            var direction = Cell(0, 0)
            for (from, to) in zip(player.body, player.body.dropFirst()) {
                let step = Cell(Self.unit(to.x - from.x), Self.unit(to.y - from.y))
                if step != direction, run != Cell(0, 0) {
                    snake.points.append(Self.coord(run.x, run.y))
                    run = Cell(0, 0)
                }
                direction = step
                run = Cell(run.x + step.x, run.y + step.y)
            }
            snake.points.append(Self.coord(run.x, run.y))
            return snake
        }
        return message
    }

    private static func unit(_ delta: Int) -> Int {
        abs(delta) > 1 ? -delta.signum() : delta
    }

    private static func coord(_ x: Int, _ y: Int) -> Snakes_V2_GameState.Coord {
        var point = Snakes_V2_GameState.Coord()
        if x != 0 { point.x = Int32(x) }
        if y != 0 { point.y = Int32(y) }
        return point
    }

    static func direction(_ direction: Snakes_V2_Direction) -> Direction {
        switch direction {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        }
    }

    static func wireDirection(_ direction: Direction) -> Snakes_V2_Direction {
        switch direction {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        }
    }
}
