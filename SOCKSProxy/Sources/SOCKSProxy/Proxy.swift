import Foundation

import Darwin

final class Connection {
    private static let handshakeTimeout = 30.0
    enum Stage { case greeting, request, dns, connecting, relay, closing }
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
    var clientResumeAt = 0.0
    var remoteResumeAt = 0.0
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
    private let maxIOOperationsPerEvent = 4
    private let millisecondsPerSecond = 1000.0
    private let dnsSendRetryDelay = 0.2
    private let dnsQueueTimeout = 6.0
    private var dnsBuffer = [UInt8](repeating: 0, count: 65535)
    private var waitingDNS = Set<UInt16>()
    private var dnsIDs: [UInt16] = []
    private let hupRetryDelay = 0.05

    // Список poll меняется только для затронутых сокетов.
    private var polls: [pollfd] = []
    private var owners: [(id: Int, client: Bool)] = []
    private var positions: [Int32: Int] = [:]
    private var ready: [(fd: Int32, events: Int16, returned: Int16, id: Int, client: Bool)] = []

    private var nextTimer = Double.infinity
    private var clientIDs: [Int] = []
    private var jobIDs: [UInt16] = []

    init(port: UInt16, dnsIP: String, dnsPort: UInt16) throws {
        listener = try makeSocket(SOCK_STREAM)
        do { resolver = try makeSocket(SOCK_DGRAM) } catch { close(listener); throw error }
        do {
            var yes: Int32 = 1
            _ = setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var local = try address(listenAddress, port)
            guard withAddress(&local, { bind(listener, $0, $1) }) == 0, listen(listener, listenBacklog) == 0 else { throw systemError("listen/bind") }
            var dns = try address(dnsIP, dnsPort)
            guard withAddress(&dns, { connect(resolver, $0, $1) }) == 0 else { throw systemError("DNS connect") }
        } catch { close(listener); close(resolver); throw error }
    }
    deinit { close(listener); close(resolver) }

    func remove(_ c: Connection) {
        if let id = c.dnsID { removeDNS(id); c.dnsID = nil }
        watch(c.client, 0)
        if c.remote >= 0 { watch(c.remote, 0) }
        clients.removeValue(forKey: c.id)
        watchListener()
    }
    func fail(_ c: Connection, _ rep: UInt8) {
        if let id = c.dnsID { removeDNS(id); c.dnsID = nil }
        if c.remote >= 0 { watch(c.remote, 0); close(c.remote); c.remote = -1 }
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
        connectNext(c)
    }
    private func connectNext(_ c: Connection, error: Int32 = EHOSTUNREACH) {
        if c.remote >= 0 { watch(c.remote, 0); close(c.remote); c.remote = -1 }
        var lastError = error
        while c.nextAddress < c.addresses.count && now() < c.connectEnd {
            let ip = c.addresses[c.nextAddress]
            c.nextAddress += 1
            do {
                c.remote = try makeSocket(SOCK_STREAM)
                var a = try address(ip.map(String.init).joined(separator: "."), c.port)
                let result = withAddress(&a) { connect(c.remote, $0, $1) }
                if result == 0 { connected(c); return }
                lastError = errno
                if lastError == EINPROGRESS {
                    c.stage = .connecting
                    // Общие 15 секунд делятся между адресами: молчащий IP не занимает весь срок.
                    c.deadline = min(c.connectEnd, now() + connectTimeout / Double(c.addresses.count))
                    refresh(c)
                    return
                }
                close(c.remote); c.remote = -1
            } catch {
                lastError = errno
                if c.remote >= 0 { close(c.remote); c.remote = -1 }
            }
        }
        fail(c, code(lastError))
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
                    sendDNS(nextDNS)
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

    func sendDNS(_ id: UInt16) {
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
            if error == EAGAIN || error == EWOULDBLOCK {
                waitingDNS.insert(id)
                return
            }
            switch error {
            case EACCES, EPERM, EBADF, ENOTSOCK, EINVAL, EMSGSIZE, EAFNOSUPPORT:
                if let c = clients[job.clientID] { fail(c, 4) }
            default:
                // В том числе EINTR: следующий вызов по таймеру, а не немедленный POLLOUT.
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
            guard let job = jobs[id], let c = clients[job.clientID] else { continue }
            // Парсер читает исходную память. Копии всей датаграммы больше нет.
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

    private func watch(_ fd: Int32, _ events: Int16, _ id: Int = -1, _ client: Bool = false) {
        if let index = positions[fd] {
            if events != 0 { polls[index].events = events; return }
            let last = polls.count - 1
            polls.swapAt(index, last); owners.swapAt(index, last)
            positions[polls[index].fd] = index
            polls.removeLast(); owners.removeLast(); positions.removeValue(forKey: fd)
        } else if events != 0 {
            positions[fd] = polls.count
            polls.append(pollfd(fd: fd, events: events, revents: 0))
            owners.append((id, client))
        }
    }
    private func watchListener() {
        watch(listener, clients.count < maxClients && now() >= acceptAfter ? Int16(POLLIN) : 0)
    }
    private func refresh(_ c: Connection) {
        guard clients[c.id] != nil else { return }
        if c.stage != .relay && c.stage != .dns { nextTimer = min(nextTimer, c.deadline) }
        if c.clientResumeAt > 0 { nextTimer = min(nextTimer, c.clientResumeAt) }
        if c.remoteResumeAt > 0 { nextTimer = min(nextTimer, c.remoteResumeAt) }
        var events: Int16 = 0
        if c.stage != .closing && !c.clientEOF && c.upstream.free > 0 { events |= Int16(POLLIN) }
        if c.downstream.count > 0 { events |= Int16(POLLOUT) }
        watch(c.client, c.clientResumeAt > now() ? 0 : events, c.id, true)
        if c.remote >= 0 {
            events = 0
            if c.stage == .connecting { events = Int16(POLLOUT) }
            else if c.stage == .relay {
                if !c.remoteEOF && c.downstream.free > 0 { events |= Int16(POLLIN) }
                if c.upstream.count > 0 { events |= Int16(POLLOUT) }
            }
            watch(c.remote, c.remoteResumeAt > now() ? 0 : events, c.id)
        }
    }
    private func updateDNS(_ id: UInt16) {
        if let job = jobs[id] {
            let time = !job.queued ? job.deadline : waitingDNS.contains(id)
                ? job.queueDeadline : min(job.queueDeadline, job.sendRetryAt)
            nextTimer = min(nextTimer, time)
        }
        watch(resolver, Int16(POLLIN) | (waitingDNS.isEmpty ? 0 : Int16(POLLOUT)))
    }
    private func removeDNS(_ id: UInt16) {
        jobs.removeValue(forKey: id)
        waitingDNS.remove(id)
        watch(resolver, Int16(POLLIN) | (waitingDNS.isEmpty ? 0 : Int16(POLLOUT)))
    }
    func timers() {
        let time = now()
        guard time >= nextTimer else { return } // До ближайшего срока коллекции не обходим.
        nextTimer = .infinity
        if acceptAfter > time { nextTimer = acceptAfter }
        watchListener()

        clientIDs.removeAll(keepingCapacity: true)
        clientIDs.append(contentsOf: clients.keys)
        for id in clientIDs {
            guard let c = clients[id] else { continue }
            if c.clientResumeAt <= time { c.clientResumeAt = 0 }
            if c.remoteResumeAt <= time { c.remoteResumeAt = 0 }
            if c.stage != .relay && c.stage != .dns && c.deadline <= time {
                if c.stage == .connecting { connectNext(c, error: ETIMEDOUT) }
                else { remove(c) }
            }
            refresh(c) // Обновляем готовность и запоминаем ближайшие сроки.
        }

        jobIDs.removeAll(keepingCapacity: true)
        jobIDs.append(contentsOf: jobs.keys)
        for id in jobIDs {
            guard var job = jobs[id], let c = clients[job.clientID] else { continue }
            if job.queued {
                if job.queueDeadline <= time { fail(c, 4) }
                else if job.sendRetryAt <= time && !waitingDNS.contains(id) { sendDNS(id) }
            } else if job.deadline <= time {
                if job.attempts == maxDNSAttempts { fail(c, 4) }
                else {
                    job.queued = true
                    job.sendRetryAt = time
                    job.queueDeadline = time + dnsQueueTimeout
                    jobs[id] = job
                    sendDNS(id)
                }
            }
            updateDNS(id)
        }
    }
    func run() throws {
        watchListener()
        watch(resolver, Int16(POLLIN))
        while true {
            timers()
            let timeout: Int32 = nextTimer.isFinite
            ? Int32(min(Double(Int32.max), max(1, ((nextTimer - now()) * millisecondsPerSecond).rounded(.up))))
                : -1
            let result = polls.withUnsafeMutableBufferPointer { poll($0.baseAddress, nfds_t($0.count), timeout) }
            if result < 0 { if errno == EINTR { continue }; throw systemError("poll") }
            ready.removeAll(keepingCapacity: true)
            var remaining = result
            for index in polls.indices where polls[index].revents != 0 {
                let p = polls[index], owner = owners[index]
                ready.append((p.fd, p.events, p.revents, owner.id, owner.client))
                remaining -= 1
                if remaining == 0 { break }
            }
            for event in ready {
                if event.fd == listener { acceptClients(); continue }
                if event.fd == resolver {
                    if event.returned & Int16(POLLIN | POLLERR) != 0 { readDNS() }
                    if event.returned & Int16(POLLOUT) != 0 {
                        dnsIDs.removeAll(keepingCapacity: true)
                        dnsIDs.append(contentsOf: waitingDNS)
                        for id in dnsIDs { sendDNS(id) }
                    }
                    continue
                }
                guard let c = clients[event.id], event.fd == (event.client ? c.client : c.remote) else { continue }
                if !event.client && c.stage == .connecting {
                    var error: Int32 = 0, length = socklen_t(MemoryLayout<Int32>.size)
                    if getsockopt(c.remote, SOL_SOCKET, SO_ERROR, &error, &length) != 0 { error = errno }
                    if error != 0 { connectNext(c, error: error) } else { connected(c) }
                } else {
                    if event.returned & Int16(POLLNVAL | POLLERR) != 0 { remove(c); continue }
                    let hungUp = event.returned & Int16(POLLHUP) != 0
                    let input = event.client ? c.upstream : c.downstream
                    let output = event.client ? c.downstream : c.upstream
                    let beforeRead = input.count, beforeWrite = output.count
                    if (event.returned & Int16(POLLIN) != 0 || hungUp) && event.events & Int16(POLLIN) != 0 {
                        read(c, client: event.client)
                    }
                    guard clients[c.id] != nil else { continue }
                    if event.returned & Int16(POLLOUT) != 0 || (hungUp && event.events & Int16(POLLOUT) != 0) {
                        write(c, client: event.client)
                    }
                    guard clients[c.id] != nil else { continue }
                    let eof = event.client ? c.clientEOF : c.remoteEOF
                    if hungUp && input.count == beforeRead && output.count == beforeWrite && (!eof || output.count > 0) {
                        let resumeAt = now() + hupRetryDelay
                        if event.client { c.clientResumeAt = resumeAt } else { c.remoteResumeAt = resumeAt }
                    }
                }
                finish(c)
                refresh(c)
            }
        }
    }
}
