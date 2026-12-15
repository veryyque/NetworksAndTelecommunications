import Foundation

import Darwin

final class Connection {
    private static let handshakeTimeout = 30.0
    enum Stage { case greeting, request, dns, connectQueued, connecting, relay, closing }
    let id: Int
    let client: Int32
    var remote: Int32 = -1
    var stage = Stage.greeting
    let upstream = ByteBuffer(), downstream = ByteBuffer() //клиент-> сервер, сервер -> клиент
    var clientEOF = false, remoteEOF = false
    var clientShutdown = false, remoteShutdown = false
    var deadline = now() + Connection.handshakeTimeout
    var port: UInt16 = 0
    var dnsID: UInt16?
    var addresses: [[UInt8]] = []
    var nextAddress = 0
    var connectEnd = 0.0
    init(_ id: Int, _ client: Int32) { self.id = id; self.client = client }
    deinit { close(client); if remote >= 0 { close(remote) } }
}
struct DNSJob {
    let clientID: Int
    let name: String
    let packet: [UInt8]
    var attempts = 0
    var deadline = Double.infinity //ожидание ответа только после сенд
    var queued = true
    var sendRetryAt = now()
    var queueDeadline = now() + 6
}

final class Proxy {
    let listener: Int32, resolver: Int32 //TCP сокет и общий UDP для DNS
    var clients: [Int: Connection] = [:]
    var jobs: [UInt16: DNSJob] = [:]
    var nextID = 0
    var nextDNS = UInt16(truncatingIfNeeded: arc4random())
    var acceptAfter = 0.0
    let dnsTimeout = 2.0
    let maxClients = 512
    private let listenAddress = "127.0.0.1"
    private let listenBacklog: Int32 = 128
    private let connectTimeout = 15.0
    private let closingTimeout = 2.0
    private let maxDNSAttempts = 3
    private let acceptRetryDelay = 0.2
    private let maxAcceptsPerEvent = 64
    private let maxDNSReadsPerEvent = 64
    private let maxDNSWritesPerEvent = 64
    private let maxIOOperationsPerEvent = 4
    private let maxConnectAttemptsPerIteration = 16
    private let dnsSendRetryDelay = 0.2
    private let dnsQueueTimeout = 6.0
    private var dnsBuffer = [UInt8](repeating: 0, count: 65535)
    private var waitingDNS = Set<UInt16>()
    private var dnsIDs: [UInt16] = []
    private struct Watch {
        let token: UInt64
        let id: Int
        let client: Bool
        let read: Bool
        let write: Bool
    }
    private let eventQueue: Int32
    private var watches: [Int32: Watch] = [:]
    private var nextWatchToken: UInt64 = 0
    private var watchError: Error?
    private var ready = [kevent64_s](repeating: kevent64_s(), count: 256)

    private var nextTimer = Double.infinity
    private var clientIDs: [Int] = []
    private var jobIDs: [UInt16] = []
    private var pendingConnects: [Int] = []

    init(port: UInt16, dnsIP: String, dnsPort: UInt16) throws {
        listener = try makeSocket(SOCK_STREAM)
        do { resolver = try makeSocket(SOCK_DGRAM) } catch { close(listener); throw error }
        do {
            var yes: Int32 = 1
            _ = setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var local = try address(listenAddress, port)
            guard withAddress(&local, { [listener] in bind(listener, $0, $1) }) == 0, listen(listener, listenBacklog) == 0 else { throw systemError("listen/bind") }
            var dns = try address(dnsIP, dnsPort)
            guard withAddress(&dns, { [resolver] in connect(resolver, $0, $1) }) == 0 else { throw systemError("DNS connect") }
            eventQueue = kqueue()
            guard eventQueue >= 0 else { throw systemError("kqueue") }
            _ = fcntl(eventQueue, F_SETFD, FD_CLOEXEC)
        } catch { close(listener); close(resolver); throw error }
    }
    deinit { close(eventQueue); close(listener); close(resolver) }

    func remove(_ c: Connection) {
        if let id = c.dnsID { removeDNS(id); c.dnsID = nil }
        watches.removeValue(forKey: c.client)
        if c.remote >= 0 { watches.removeValue(forKey: c.remote) }
        if c.stage == .connectQueued { pendingConnects.removeAll { $0 == c.id } }
        clients.removeValue(forKey: c.id)
        watchListener()
    }
    func fail(_ c: Connection, _ rep: UInt8) {
        if let id = c.dnsID { removeDNS(id); c.dnsID = nil }
        if c.remote >= 0 { watches.removeValue(forKey: c.remote); close(c.remote); c.remote = -1 }
        c.upstream.clear()
        c.downstream.append([5, rep, 0, 1, 0, 0, 0, 0, 0, 0]) //сокс5, код ошибки, резерв поле, IPv4, нулевой адрес, нулевой порт
        c.stage = .closing; c.deadline = now() + closingTimeout
        refresh(c)
    }
    func connected(_ c: Connection) {
        var a = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(c.remote, $0, &length) }
        }
        guard ok == 0 else { fail(c, 1); return }
        let ip = withUnsafeBytes(of: a.sin_addr.s_addr) { Array($0) }
        let port = UInt16(bigEndian: a.sin_port)
        c.downstream.append([5, 0, 0, 1] + ip + [UInt8(port >> 8), UInt8(port & 255)])
        c.stage = .relay
        refresh(c)
    }
    func connectRemote(_ c: Connection, _ addresses: [[UInt8]]) {
        c.addresses = addresses
        c.nextAddress = 0
        c.connectEnd = now() + connectTimeout
        queueConnect(c, error: EHOSTUNREACH)
    }
    private func queueConnect(_ c: Connection, error: Int32) {
        if c.remote >= 0 { watches.removeValue(forKey: c.remote); close(c.remote); c.remote = -1 }
        guard c.nextAddress < c.addresses.count else { fail(c, code(error)); return }
        guard now() < c.connectEnd else { fail(c, code(ETIMEDOUT)); return }
        c.stage = .connectQueued
        pendingConnects.append(c.id)
    }
    private func startPendingConnects() {
        let batch = Array(pendingConnects.prefix(maxConnectAttemptsPerIteration))
        pendingConnects.removeFirst(batch.count)
        for id in batch {
            guard let c = clients[id], c.stage == .connectQueued else { continue }
            startConnect(c)
        }
    }
    private func startConnect(_ c: Connection) {
        guard now() < c.connectEnd else { fail(c, code(ETIMEDOUT)); return }
        let ip = c.addresses[c.nextAddress]
        c.nextAddress += 1
        do {
            c.remote = try makeSocket(SOCK_STREAM)
            var a = try address(ip.map(String.init).joined(separator: "."), c.port)
            let result = withAddress(&a) { connect(c.remote, $0, $1) }
            if result == 0 { connected(c); return }
            let error = errno
            if error == EINPROGRESS {
                c.stage = .connecting
                c.deadline = min(c.connectEnd, now() + connectTimeout / Double(c.addresses.count))
                refresh(c)
            } else {
                queueConnect(c, error: error)
            }
        } catch {
            queueConnect(c, error: (error as? ProxyError)?.errorNumber ?? EIO)
        }
    }
    func code(_ error: Int32) -> UInt8 { //перевод системной ошибки в сокс5
        switch error {
        case ECONNREFUSED: return 5
        case ENETUNREACH: return 3
        case EHOSTUNREACH, ETIMEDOUT: return 4
        case EACCES, EPERM: return 2
        default: return 1
        }
    }
    func parse(_ c: Connection) {
        let b = c.upstream
        if c.stage == .greeting {
            guard b.count >= 2 else { return }
            guard b[0] == 5 else { remove(c); return } //версия сокс и количество методов
            let size = Int(b[1]) + 2
            guard b.count >= size else { return }
            let noAuth = (2..<size).contains { b[$0] == 0 } //ищу 0х00 без аунт
            b.drop(size)
            c.downstream.append([5, noAuth ? 0 : 255])
            guard noAuth else { c.stage = .closing; c.deadline = now() + closingTimeout; b.clear(); return }
            c.stage = .request
        }
        if c.stage == .request {
            guard b.count >= 4 else { return }
            guard b[0] == 5, b[2] == 0 else { fail(c, 1); return }
            guard b[1] == 1 else { fail(c, 7); return } //ошибка манда не поддерживется
            let size: Int
            switch b[3] {
            case 1: size = 10
            case 3:
                guard b.count >= 5 else { return }
                guard b[4] > 0 else { fail(c, 4); return }
                size = 7 + Int(b[4])
            default: fail(c, 8); return
            }
            guard b.count >= size else { return }
            c.port = UInt16(b[size-2]) << 8 | UInt16(b[size-1])
            if b[3] == 1 {
                let ip = (4..<8).map { b[$0] }
                b.drop(size); connectRemote(c, [ip])
            } else {
                let bytes = (5..<(size-2)).map { b[$0] }
                b.drop(size)
                guard let name = String(bytes: bytes, encoding: .ascii) else { fail(c, 4); return }
                do {
                    repeat { nextDNS &+= 1 } while jobs[nextDNS] != nil
                    let packet = try DNS.makeQuery(id: nextDNS, name: name)
                    c.stage = .dns; c.dnsID = nextDNS
                    jobs[nextDNS] = DNSJob(clientID: c.id, name: name, packet: packet)
                    waitingDNS.insert(nextDNS)
                    updateDNS(nextDNS)
                } catch { fail(c, 4) }
            }
        }
    }
    func acceptClients() {
        for _ in 0..<maxAcceptsPerEvent {
            guard clients.count < maxClients else { return }
            let fd = accept(listener, nil, nil)
            if fd < 0 {
                if errno == EINTR { continue }
                if !wouldBlock() {
                    acceptAfter = now() + acceptRetryDelay
                    nextTimer = min(nextTimer, acceptAfter)
                    watchListener()
                }
                return
            }
            do { try configure(fd) } catch { close(fd); continue }
            nextID += 1
            let c = Connection(nextID, fd)
            clients[nextID] = c
            refresh(c)
            watchListener()
        }
    }
    func read(_ c: Connection, client: Bool) {
        let buffer = client ? c.upstream : c.downstream
        let fd = client ? c.client : c.remote
        //ставлю макс 4 попытки чтения чтобы обрабатывать остальных клиентов
        for _ in 0..<maxIOOperationsPerEvent {
            guard buffer.free > 0 else { break }
            let n = buffer.receive(fd)
            if n > 0 {
                if client { parse(c); if clients[c.id] == nil || c.stage == .closing { return } }
            } else if n == 0 {
                if client { c.clientEOF = true } else { c.remoteEOF = true }
                if c.stage == .greeting || c.stage == .request { remove(c) }
                break
            } else {
                if errno == EINTR { continue }
                if !wouldBlock() { remove(c) }
                break
            }
        }
    }
    func write(_ c: Connection, client: Bool) {
        let buffer = client ? c.downstream : c.upstream
        for _ in 0..<maxIOOperationsPerEvent {
            guard buffer.count > 0 else { break }
            let n = buffer.sendTo(client ? c.client : c.remote)
            if n < 0 {
                if errno == EINTR { continue }
                if !wouldBlock() { remove(c) }
                break
            }
            if n == 0 { break }
        }
    }
    func finish(_ c: Connection) {
        guard clients[c.id] != nil else { return }
        if c.stage == .closing {
            if c.downstream.count == 0 { remove(c) }
            return
        }
        guard c.stage == .relay else { return }
        if c.clientEOF && c.upstream.count == 0 && !c.remoteShutdown {
            guard shutdownWrite(c.remote) else { remove(c); return }
            c.remoteShutdown = true
        }
        if c.remoteEOF && c.downstream.count == 0 && !c.clientShutdown {
            guard shutdownWrite(c.client) else { remove(c); return }
            c.clientShutdown = true
        }
        if c.clientEOF && c.remoteEOF && c.upstream.count == 0 && c.downstream.count == 0 { remove(c) }
    }
    private func shutdownWrite(_ fd: Int32) -> Bool {
        for _ in 0..<maxIOOperationsPerEvent {
            if shutdown(fd, SHUT_WR) == 0 { return true }
            if errno != EINTR { return false }
        }
        return false
    }

    private func sendDNS(_ id: UInt16) {
        guard var job = jobs[id], job.queued, job.sendRetryAt <= now() else { return }
        defer { updateDNS(id) }
        guard now() < job.queueDeadline else {
            if let c = clients[job.clientID] { fail(c, 4) }
            return
        }
        let n = job.packet.withUnsafeBytes { send(resolver, $0.baseAddress, $0.count, 0) }
        if n == job.packet.count {
            job.attempts += 1
            job.deadline = now() + dnsTimeout
            job.queued = false
            waitingDNS.remove(id)
            jobs[id] = job
        } else if n < 0 {
            let error = errno
            if error == EAGAIN || error == EWOULDBLOCK { return }
            switch error {
            case EACCES, EPERM, EBADF, ENOTSOCK, EINVAL, EMSGSIZE, EAFNOSUPPORT:
                if let c = clients[job.clientID] { fail(c, 4) }
            default:
                waitingDNS.remove(id)
                job.sendRetryAt = now() + dnsSendRetryDelay
                jobs[id] = job
            }
        } else if let c = clients[job.clientID] { fail(c, 4) }
    }
    func readDNS() {
        for _ in 0..<maxDNSReadsPerEvent {
            let n = dnsBuffer.withUnsafeMutableBytes { recv(resolver, $0.baseAddress, $0.count, 0) }
            if n < 0 { if errno == EINTR { continue }; return }
            guard n >= DNS.headerSize else { continue }
            let id = UInt16(DNS.readUInt16(dnsBuffer, at: 0))
            guard let job = jobs[id], job.attempts > 0, let c = clients[job.clientID] else { continue }
            let reply = dnsBuffer.withUnsafeBufferPointer { memory in
                DNS.parseResponse(UnsafeBufferPointer(start: memory.baseAddress, count: n), expected: job.name)
            }
            guard let reply else { continue }
            removeDNS(id); c.dnsID = nil
            switch reply {
            case .addresses(let ips): connectRemote(c, ips)
            case .failure: fail(c, 4)
            }
        }
    }

    private func changeFilter(_ fd: Int32, _ filter: Int32, enabled: Bool, token: UInt64) throws {
        var change = kevent64_s()
        change.ident = UInt64(fd)
        change.filter = Int16(filter)
        change.flags = UInt16(enabled ? EV_ADD : EV_DELETE)
        change.udata = token
        while kevent64(eventQueue, &change, 1, nil, 0, 0, nil) < 0 {
            if errno == EINTR { continue }
            if !enabled && errno == ENOENT { return }
            throw systemError("kevent64 change")
        }
    }
    private func watch(_ fd: Int32, read: Bool = false, write: Bool = false,
                       id: Int = -1, client: Bool = false) throws {
        let previous = watches[fd]
        let wasReading = previous?.read ?? false
        let wasWriting = previous?.write ?? false
        guard read != wasReading || write != wasWriting else { return }
        if previous == nil { nextWatchToken += 1 }
        let token = previous?.token ?? nextWatchToken
        if read != wasReading { try changeFilter(fd, EVFILT_READ, enabled: read, token: token) }
        if write != wasWriting { try changeFilter(fd, EVFILT_WRITE, enabled: write, token: token) }
        watches[fd] = read || write ? Watch(token: token, id: id, client: client, read: read, write: write) : nil
    }
    private func watchShared(_ fd: Int32, read: Bool, write: Bool = false) {
        do {
            try watch(fd, read: read, write: write)
        } catch {
            if watchError == nil { watchError = error }
        }
    }
    private func watchListener() {
        watchShared(listener, read: clients.count < maxClients && now() >= acceptAfter)
    }
    private func refresh(_ c: Connection) {
        guard clients[c.id] != nil else { return }
        if c.stage != .relay && c.stage != .dns && c.stage != .connectQueued { nextTimer = min(nextTimer, c.deadline) }
        do {
            try watch(c.client, read: c.stage != .closing && !c.clientEOF && c.upstream.free > 0,
                      write: c.downstream.count > 0, id: c.id, client: true)
            if c.remote >= 0 {
                try watch(c.remote, read: c.stage == .relay && !c.remoteEOF && c.downstream.free > 0,
                          write: c.stage == .connecting || (c.stage == .relay && c.upstream.count > 0),
                          id: c.id)
            }
        } catch {
            remove(c)
        }
    }
    private func updateDNS(_ id: UInt16) {
        if let job = jobs[id] {
            let time = !job.queued ? job.deadline : waitingDNS.contains(id)
                ? job.queueDeadline : min(job.queueDeadline, job.sendRetryAt)
            nextTimer = min(nextTimer, time)
        }
        watchShared(resolver, read: true, write: !waitingDNS.isEmpty)
    }
    private func removeDNS(_ id: UInt16) {
        jobs.removeValue(forKey: id)
        waitingDNS.remove(id)
        watchShared(resolver, read: true, write: !waitingDNS.isEmpty)
    }
    func timers() {
        let time = now()
        guard time >= nextTimer else { return }
        nextTimer = .infinity
        if acceptAfter > time { nextTimer = acceptAfter }
        watchListener()

        clientIDs.removeAll(keepingCapacity: true)
        clientIDs.append(contentsOf: clients.keys)
        for id in clientIDs {
            guard let c = clients[id] else { continue }
            if c.stage != .relay && c.stage != .dns && c.stage != .connectQueued && c.deadline <= time {
                if c.stage == .connecting { queueConnect(c, error: ETIMEDOUT) }
                else { remove(c) }
            }
            refresh(c)
        }

        jobIDs.removeAll(keepingCapacity: true)
        jobIDs.append(contentsOf: jobs.keys)
        for id in jobIDs {
            guard var job = jobs[id], let c = clients[job.clientID] else { continue }
            if job.queued {
                if job.queueDeadline <= time { fail(c, 4) }
                else if job.sendRetryAt <= time { waitingDNS.insert(id) }
            } else if job.deadline <= time {
                if job.attempts == maxDNSAttempts { fail(c, 4) }
                else {
                    job.queued = true
                    job.sendRetryAt = time
                    job.queueDeadline = time + dnsQueueTimeout
                    jobs[id] = job
                    waitingDNS.insert(id)
                }
            }
            updateDNS(id)
        }
    }
    private func waitForEvents() -> Int32 {
        if !pendingConnects.isEmpty || nextTimer.isFinite {
            let delay = pendingConnects.isEmpty ? max(0, nextTimer - now()) : 0
            let seconds = delay.rounded(.down)
            var timeout = timespec(tv_sec: Int(seconds), tv_nsec: Int((delay - seconds) * 1_000_000_000))
            return ready.withUnsafeMutableBufferPointer {
                kevent64(eventQueue, nil, 0, $0.baseAddress, Int32($0.count), 0, &timeout)
            }
        }
        return ready.withUnsafeMutableBufferPointer {
            kevent64(eventQueue, nil, 0, $0.baseAddress, Int32($0.count), 0, nil)
        }
    }
    
    private func writeDNS() { //лимит 64 днс отправки
        dnsIDs.removeAll(keepingCapacity: true)
        dnsIDs.append(contentsOf: waitingDNS.prefix(maxDNSWritesPerEvent))
        for id in dnsIDs {
            sendDNS(id)
            if waitingDNS.contains(id) { break }
        }
    }
    
    func run() throws {
        watchListener()
        watchShared(resolver, read: true)
        while true {
            timers()
            startPendingConnects()
            if let watchError { throw watchError }
            let result = waitForEvents()
            if result < 0 { if errno == EINTR { continue }; throw systemError("kevent64 wait") }
            for index in 0..<Int(result) {
                let event = ready[index]
                let fd = Int32(event.ident)
                guard let watch = watches[fd], watch.token == event.udata else { continue }
                let reading = event.filter == Int16(EVFILT_READ)
                guard reading ? watch.read : watch.write else { continue }

                if fd == listener { acceptClients(); continue }
                if fd == resolver {
                    if reading { readDNS() } else { writeDNS() }
                    continue
                }
                guard let c = clients[watch.id], fd == (watch.client ? c.client : c.remote) else { continue }
                if !watch.client && c.stage == .connecting {
                    var error: Int32 = 0, length = socklen_t(MemoryLayout<Int32>.size)
                    if getsockopt(c.remote, SOL_SOCKET, SO_ERROR, &error, &length) != 0 { error = errno }
                    if error != 0 { queueConnect(c, error: error) } else { connected(c) }
                } else if reading {
                    read(c, client: watch.client)
                } else {
                    write(c, client: watch.client)
                }
                finish(c)
                refresh(c)
            }
        }
    }
}
