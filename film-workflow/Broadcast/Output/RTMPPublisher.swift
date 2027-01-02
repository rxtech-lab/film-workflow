import Foundation
import Network

/// One publishing connection per desk. All mutable connection, protocol and
/// encoder state is confined to this queue. A reconnect always creates a
/// fresh session, handshake, timestamps and encoder (including an IDR frame).
nonisolated final class RTMPPublisher: BroadcastStreamPublisher, @unchecked Sendable {
    private enum Phase { case connecting, serverHello, echo, connect, createStream, publish, live }
    private let queue = DispatchQueue(label: "rx.broadcast.rtmp", qos: .userInitiated)
    private let destination: RTMPDestination
    private var connection: NWConnection?
    private var phase: Phase = .connecting
    private var handshake = Data()
    private var reader = RTMPReader()
    private var encoder: BroadcastStreamEncoder?
    private var streamID: UInt32 = 0
    private var stopped = false
    private var inFlight = 0
    private var received = 0
    private var acknowledged = 0
    private var window = 2_500_000
    private var retryDelay = 1
    private var acceptedAt = DispatchTime.distantFuture
    private var onState: (@Sendable (BroadcastStreamState) -> Void)?

    func makeSink() -> BroadcastFrameSink {
        BroadcastFrameSink(queue: queue, capacity: 3, overflow: {}) { [weak self] frame, submitted in
            guard let self, submitted >= acceptedAt, let encoder else { return }
            do {
                send(try encoder.encode(frame))
            } catch {
                fail("The live encoder stopped. Check that H.264 and AAC encoding are available.")
            }
        }
    }

    init(destination: RTMPDestination) throws {
        self.destination = destination
        // Validate the codecs locally before initiating either output.
        _ = try BroadcastStreamEncoder(streamID: 1)
    }

    func start(onState: @escaping @Sendable (BroadcastStreamState) -> Void) {
        queue.async { [self] in
            self.onState = onState
            connect()
        }
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            if phase == .live, let link = connection {
                // Close the published stream before closing TCP. A receiver can
                // finalize its file immediately without waiting for a timeout.
                command("FCUnpublish", 5, [.null, .string(destination.key)])
                command("deleteStream", 6, [.null, .number(Double(streamID))])
                connection = nil
                link.send(content: nil, contentContext: .finalMessage, isComplete: true,
                          completion: .contentProcessed { _ in link.cancel() })
                queue.asyncAfter(deadline: .now() + 1) { [weak link] in link?.cancel() }
            }
            disconnect()
        }
    }

    private func connect() {
        guard !stopped, let port = NWEndpoint.Port(rawValue: destination.port) else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        tcp.connectionDropTime = 5
        let parameters = NWParameters(tls: destination.tls ? NWProtocolTLS.Options() : nil, tcp: tcp)
        let link = NWConnection(host: NWEndpoint.Host(destination.host), port: port, using: parameters)
        connection = link
        phase = .connecting
        link.stateUpdateHandler = { [weak self, weak link] state in
            guard let self, let link, link === connection else { return }
            switch state {
            case .ready: hello()
            case .waiting, .failed, .cancelled: reconnect()
            default: break
            }
        }
        link.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 15) { [weak self, weak link] in
            guard let self, let link, link === connection, phase != .live else { return }
            reconnect()
        }
    }

    private func disconnect() {
        connection?.cancel()
        connection = nil
        encoder = nil
        acceptedAt = .distantFuture
        reader = RTMPReader()
        handshake = Data()
        inFlight = 0
        received = 0
        acknowledged = 0
        window = 2_500_000
    }

    private func reconnect() {
        guard !stopped, connection != nil else { return }
        disconnect()
        onState?(.reconnecting)
        queue.asyncAfter(deadline: .now() + .seconds(retryDelay)) { [weak self] in self?.connect() }
        retryDelay = min(8, retryDelay * 2)
    }

    private func fail(_ message: String) {
        stopped = true
        disconnect()
        onState?(.failed(message))
    }

    private func send(_ bytes: Data) {
        guard let connection else { return }
        // Never accumulate an unbounded TCP backlog. A new publish is safer
        // than dropping dependent H.264 packets or replaying old footage.
        guard inFlight < 20 else { return reconnect() }
        inFlight += 1
        connection.send(content: bytes, completion: .contentProcessed { [weak self, weak connection] error in
            guard let self, let connection, connection === self.connection else { return }
            inFlight -= 1
            if error != nil { reconnect() }
        })
    }

    private func hello() {
        phase = .serverHello
        var c0c1 = Data([3])
        c0c1.append(Data(count: 8))
        c0c1.append(contentsOf: (0..<1528).map { _ in UInt8.random(in: .min ... .max) })
        send(c0c1)
        receive()
    }

    private func receive() {
        guard let connection else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { [weak self, weak connection] data, _, done, error in
            guard let self, let connection, connection === self.connection else { return }
            if let data {
                do { try handle(data) }
                catch { return fail("The server returned an invalid RTMP response. Check your destination.") }
            }
            guard connection === self.connection else { return }
            if done || error != nil { return reconnect() }
            receive()
        }
    }

    private func handle(_ data: Data) throws {
        received += data.count
        if phase == .serverHello || phase == .echo {
            handshake.append(data)
            if phase == .serverHello {
                guard handshake.count >= 1537 else { return }
                guard handshake.first == 3 else { return fail("The destination did not accept RTMP.") }
                send(Data(handshake.dropFirst().prefix(1536))) // C2 echoes S1
                handshake.removeFirst(1537)
                phase = .echo
            }
            guard handshake.count >= 1536 else { return }
            reader.append(Data(handshake.dropFirst(1536)))
            handshake = Data()
            var size = Data()
            size.appendBE(UInt32(RTMPWire.chunkSize))
            send(RTMPWire.message(size, type: 1, channel: 2))
            phase = .connect
            command("connect", 1, [.object([
                "app": .string(destination.app), "tcUrl": .string(destination.url),
                "flashVer": .string("FMLE/3.0 (compatible; FlowcyCut)"),
                "type": .string("nonprivate"), "objectEncoding": .number(0),
                "audioCodecs": .number(1024), "videoCodecs": .number(128)
            ])])
        } else {
            reader.append(data)
        }
        while connection != nil, let (type, payload) = try reader.next() {
            switch type {
            case 4 where payload.count >= 6 && payload.integer(at: 0, count: 2) == 6:
                send(RTMPWire.message(Data([0, 7]) + payload.dropFirst(2).prefix(4), type: 4, channel: 2))
            case 5 where payload.count == 4:
                window = max(1, payload.integer(at: 0, count: 4))
            case 6 where payload.count >= 4:
                send(RTMPWire.message(Data(payload.prefix(4)), type: 5, channel: 2))
            case 17, 20:
                handleCommand(type == 17 ? Data(payload.dropFirst()) : payload)
            default: break
            }
        }
        if received - acknowledged >= window {
            var bytes = Data()
            bytes.appendBE(UInt32(truncatingIfNeeded: received))
            send(RTMPWire.message(bytes, type: 3, channel: 2))
            acknowledged = received
        }
    }

    private func command(_ name: String, _ id: Double, _ arguments: [AMF0], stream: UInt32 = 0) {
        let payload = AMF0.encode([.string(name), .number(id)] + arguments)
        send(RTMPWire.message(payload, type: 20, channel: stream == 0 ? 3 : 5, stream: stream))
    }

    private func handleCommand(_ payload: Data) {
        guard let reply = AMF0.reply(payload) else { return }
        switch reply.name {
        case "_result" where reply.transaction == 1 && phase == .connect:
            // Legacy FMLE preparation commands are optional for some servers.
            command("releaseStream", 2, [.null, .string(destination.key)])
            command("FCPublish", 3, [.null, .string(destination.key)])
            command("createStream", 4, [.null])
            phase = .createStream
        case "_result" where reply.transaction == 4 && phase == .createStream:
            guard let id = reply.stream, id > 0 else { return fail("Cannot create a stream at this destination.") }
            streamID = id
            command("publish", 0, [.null, .string(destination.key), .string("live")], stream: id)
            phase = .publish
        case "_error" where reply.transaction != 2 && reply.transaction != 3:
            fail("Stream rejected. Check the destination and stream key.")
        case "onStatus":
            switch reply.status {
            case .started where phase == .publish:
                do { encoder = try BroadcastStreamEncoder(streamID: streamID) }
                catch { return fail("Cannot start the H.264 or AAC encoder on this device.") }
                retryDelay = 1
                acceptedAt = .now()
                phase = .live
                onState?(.live)
            case .rejected:
                fail("Stream rejected. Check the destination and stream key.")
            case .stopped:
                reconnect()
            default: break
            }
        default: break
        }
    }
}
