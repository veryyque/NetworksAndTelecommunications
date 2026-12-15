import Foundation

private enum Constants {
    static let maxPendingPackets = 64
    static let leaveTimeoutMs: UInt64 = 1000
    static let noStateOrder: Int32 = -1
    static let validPeerPorts: ClosedRange<Int32> = 1...Int32(UInt16.max)
}

extension CourseSession {

    @discardableResult
    func send(_ type: Wire.OneOf_Type, ack: Int64? = nil, sender: Int32? = nil, receiver: Int32? = nil, reliable: Bool = true) throws -> Int64 {
        guard let transport, let server, sequence < Int64.max else {
            throw Failure("Соединение закрыто")
        }

        let next = sequence + 1
        let expired = reliable ? requests.keys.filter { next - $0 >= ReplyWindow.windowSize } : []
        if reliable, requests.count - expired.count >= Constants.maxPendingPackets {
            throw Failure("Сервер не подтвердил предыдущие запросы")
        }
        if ack == nil { sequence += 1 }

        var message = Wire()
        message.protocolVersion = Envelope.protocolVersion
        message.msgSeq = ack ?? sequence
        message.type = type

        switch type {
            case .discover: break
            case .join: message.gameName = gameName
            default:
                message.gameName = gameName
                if let sender = sender ?? playerID { message.senderID = sender }
                if let receiver = receiver ?? masterID { message.receiverID = receiver }
        }
        
        //непосредственное преобр в байты
        let bytes = try Envelope.encode(message)
        try transport.send(bytes, to: server)
        lastSent = now

        if reliable { //сохраняю сообщ для повторной отправки
            for number in expired {
                guard let old = requests.removeValue(forKey: number), number == latestStatusSequence,
                      case let .playerStatusChange(change) = old.message.type else { continue }
                uncertainStatus = change.status
            }
            if case .playerStatusChange = type {
                latestStatusSequence = message.msgSeq
                uncertainStatus = nil
            }
            let expires: UInt64
            switch type {
            case .join: expires = deadline
            case .leave: expires = now + Constants.leaveTimeoutMs
            default: expires = .max
            }
            requests[message.msgSeq] = Request(message: message, bytes: bytes, lastSent: now, deadline: expires)
        }

        return message.msgSeq
    }

    func receive(_ bytes: Data, from endpoint: Endpoint) {
        guard !stopped, let message = try? Envelope.decode(bytes), let type = message.type else { return }

        if let host {
            if let handoff, endpoint == handoff.endpoint, message.gameName == gameName,
               message.msgSeq == handoff.sequence, message.senderID == handoff.sender,
               message.receiverID == Int32(host.id), case .nodeRoleChange = type {
                try? transport?.send(handoff.acknowledgement, to: endpoint)
            } else {
                host.receive(message, from: endpoint, now: now)
            }
            return
        }

        if endpoint != server {
            acceptNewMaster(message, from: endpoint)
            return
        }

        if case let .announcement(catalog) = type {
            if config == nil, let game = catalog.games.first(where: { $0.gameName == gameName }),
               Self.validConfig(game.config) {
                config = game.config
                publish()
            }
            return
        }

        guard message.gameName == gameName else { return }

        if playerID == nil {
            if case .ack = type, message.msgSeq == joinSequence, message.hasSenderID,
               message.senderID > 0, message.hasReceiverID,
               message.receiverID > 0 {

                guard case .join = requests[joinSequence]?.message.type else { return }
                guard matchesEarlyIdentity(message) else { return }
                joinRecoveryUntil = nil
                masterID = message.senderID
                playerID = message.receiverID
                requests.removeValue(forKey: joinSequence)
                lastReceived = now

                bufferedState = earlyState?.state

                earlyState = nil
                publish()

            } else if case let .error(error) = type, error.requestSeq == joinSequence,
                      case .join = requests[joinSequence]?.message.type {
                _ = try? send(.ack(.init()), ack: message.msgSeq, receiver: message.hasSenderID ? message.senderID : nil, reliable: false)
                finish(error.errorMessage)
            } else {
                receiveBeforeJoinAck(message)
            }
            return
        }

        guard message.hasSenderID, message.senderID == masterID, message.hasReceiverID,
              message.receiverID == playerID else { return }

        if case .ack = type {
            guard requests.removeValue(forKey: message.msgSeq) != nil else { return }
            lastReceived = now
            if message.msgSeq == leaveSequence { finish("") }
            return
        }

        switch incoming.lookup(message.msgSeq) {
        case let .cached(data):
            lastReceived = now
            try? transport?.send(data, to: endpoint)
            lastSent = now
            return
        case .expired: return
        case .new: break
        }

        switch type {
        case let .state(state):
            guard state.state.stateOrder >= 0 else { return }

            if let config, state.state.stateOrder > lastOrder,
               makeGame(config: config, state: state.state) == nil { return }

            acknowledge(message)

            if state.state.stateOrder > max(lastOrder, bufferedState?.state.stateOrder ?? Constants.noStateOrder) {
                bufferedState = state
                publish()
            }

        case .ping:
            acknowledge(message)

        case let .nodeRoleChange(role):
            guard role.hasSenderRole || role.hasReceiverRole, role.stateOrder >= 0 else { return }
            acknowledge(message)

            if role.hasReceiverRole, role.receiverRole == .deputy,
               !role.hasSenderRole || role.senderRole == .master,
               role.stateOrder > lastOrder, role.stateOrder > (deputyOrder ?? Constants.noStateOrder) {
                deputyOrder = role.stateOrder
                if let playerID, var game = lastGame {
                    applyDeputyRole(to: &game, id: Int(playerID))
                    lastGame = game
                    notify(.snapshot(game, Int(playerID)))
                }
            }

            if role.hasSenderRole, role.senderRole == .normal, role.hasReceiverRole,
               role.receiverRole == .master, lastOrder < Int32.max, role.stateOrder == lastOrder + 1,
               let playerID, lastGame?.players[Int(playerID)]?.role == .deputy {
                saveHandoffAck(message, from: endpoint)
                promote()
            }

        case let .error(error):
            acknowledge(message)
            guard requests[error.requestSeq]?.isStatusChange == true else { return }
            requests.removeValue(forKey: error.requestSeq)
            notify(.notice(error.errorMessage))

        default: break
        }
    }

    private func saveHandoffAck(_ message: Wire, from endpoint: Endpoint) {
        if let data = acknowledgement(for: message) {
            handoff = (endpoint, message.msgSeq, message.senderID, data)
        }
    }

    func receiveRecoveryAnnouncement(_ bytes: Data, from endpoint: Endpoint) {
        guard joinRecoveryUntil != nil, !triedEndpoints.contains(endpoint),
              let message = try? Envelope.decode(bytes), case let .announcement(list) = message.type,
              let advertised = list.games.first(where: { $0.gameName == gameName }),
              Self.validConfig(advertised.config) else { return }

        config = advertised.config
        do { try retryJoin(at: endpoint) } catch { finish(error.localizedDescription) }
    }

    private func acceptNewMaster(_ message: Wire, from endpoint: Endpoint) {
        guard let playerID, message.gameName == gameName, message.hasReceiverID,
              message.receiverID == playerID, message.hasSenderID,
              addresses[Int(message.senderID)] == endpoint,
              lastGame?.players[Int(message.senderID)]?.role == .deputy,
              case let .nodeRoleChange(role) = message.type, role.hasSenderRole,
              role.senderRole == .master, role.stateOrder > lastOrder else { return }

        switchMaster(id: message.senderID, endpoint: endpoint)
        acknowledge(message)
    }

    private func matchesEarlyIdentity(_ message: Wire) -> Bool {
        guard let earlyState else { return true }
        return message.senderID == earlyState.senderID && message.receiverID == earlyState.receiverID
    }

    private func receiveBeforeJoinAck(_ message: Wire) {
        guard message.hasSenderID, message.hasReceiverID, message.senderID > 0,
              message.receiverID > 0, matchesEarlyIdentity(message) else { return }

        switch message.type {
        case let .state(snapshot):
            let players = snapshot.state.players.players

            guard snapshot.state.stateOrder >= 0,
                  players.contains(where: { $0.id == message.senderID && $0.role == .master }),
                  let player = players.first(where: { $0.id == message.receiverID && $0.name == playerName }),
                  player.hasIpAddress, player.hasPort, Constants.validPeerPorts.contains(player.port),
                  Self.validIPv4(player.ipAddress),
                  !needsLocalEndpointCheck || transport?.matchesLocalEndpoint(
                    Endpoint(address: player.ipAddress, port: UInt16(player.port))
                  ) == true
            else { return }

            if snapshot.state.stateOrder > (earlyState?.state.state.stateOrder ?? Constants.noStateOrder) {
                earlyState = message
            }

        case .ping:
            guard earlyState != nil else { return }

        default: return
        }

        _ = try? send(.ack(.init()), ack: message.msgSeq, sender: message.receiverID,
                      receiver: message.senderID, reliable: false)
    }

    private func acknowledge(_ message: Wire) {
        guard let server, let data = acknowledgement(for: message) else { return }
        incoming.commit(message.msgSeq, response: data)
        lastReceived = now
        lastSent = now
        try? transport?.send(data, to: server)
    }
    
    //создаю сообщ ACK
    private func acknowledgement(for message: Wire) -> Data? {
        var ack = Wire()
        ack.protocolVersion = Envelope.protocolVersion
        ack.msgSeq = message.msgSeq
        ack.gameName = gameName
        ack.senderID = message.receiverID
        ack.receiverID = message.senderID
        ack.ack = .init()
        return try? Envelope.encode(ack)
    }
}
