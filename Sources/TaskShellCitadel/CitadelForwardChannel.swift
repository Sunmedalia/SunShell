@preconcurrency import Citadel
import Foundation
import NIOCore
import NIOPosix
@preconcurrency import NIOSSH
import TaskShellCore

/// Converts NIOSSH child-channel `SSHChannelData` frames to/from `ByteBuffer`.
///
/// Citadel 0.12.1 installs its internal `DataToBufferCodec` on `direct-tcpip`
/// channels, but omits it when accepting server-initiated `forwarded-tcpip`
/// channels in `withRemotePortForward`. Installing this codec bridges remote
/// forwards cleanly without modifying Citadel.
private final class CitadelSSHChannelDataCodec: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    func handlerAdded(context: ChannelHandlerContext) {
        let loopBoundContext = NIOLoopBound(context, eventLoop: context.eventLoop)
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { error in
            loopBoundContext.value.fireErrorCaught(error)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let payload = unwrapInboundIn(data)
        guard case .channel = payload.type, case .byteBuffer(let buffer) = payload.data else {
            return
        }
        context.fireChannelRead(wrapInboundOut(buffer))
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buffer = unwrapOutboundIn(data)
        context.write(
            wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buffer))),
            promise: promise
        )
    }
}

/// Works around an upstream `swift-nio-ssh` state-machine bug in
/// `ChildChannelStateMachine.sendChannelEOF`: sending `close(mode: .output)`
/// after the remote peer has already sent `SSH_MSG_CHANNEL_EOF` (or
/// `SSH_MSG_CHANNEL_CLOSE`) throws `NIOSSHError.protocolViolation("Sent EOF out of sequence")`
/// and fails `channel.closeFuture`.
///
/// While the remote write half is still open, `close(mode: .output)` passes
/// through unmodified to emit `SSH_MSG_CHANNEL_EOF`. Once peer EOF or closure
/// has arrived, a subsequent `close(mode: .output)` is translated to
/// `close(mode: .all)`, which `ChildChannelStateMachine.sendChannelClose`
/// accepts from `.halfClosedRemote` / `.closedRemotely` and implies EOF per
/// RFC 4254.
private final class SSHOutboundHalfCloseGuardHandler: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = NIOAny
    typealias InboundOut = NIOAny
    typealias OutboundIn = NIOAny
    typealias OutboundOut = NIOAny

    private var receivedRemoteEOF = false
    private var sentLocalEOF = false
    private var closingAll = false

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let channelEvent = event as? ChannelEvent, channelEvent == .inputClosed {
            receivedRemoteEOF = true
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        receivedRemoteEOF = true
        context.fireChannelInactive()
    }

    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
        switch mode {
        case .output:
            if closingAll || sentLocalEOF {
                promise?.succeed(())
                return
            }
            if receivedRemoteEOF {
                closingAll = true
                context.close(mode: .all, promise: promise)
            } else {
                sentLocalEOF = true
                context.close(mode: .output, promise: promise)
            }
        case .all:
            closingAll = true
            context.close(mode: .all, promise: promise)
        case .input:
            context.close(mode: .input, promise: promise)
        }
    }
}

/// Native local (`-L`), remote (`-R`), and dynamic SOCKS5 (`-D`) port forward
/// running directly over a pooled Citadel `SSHClient`.
public actor CitadelForwardChannel: ForwardChannel {
    private static let socks5HandshakeTimeout = Duration.seconds(5)
    private static let maximumSOCKS5HeaderBytes = 512
    /// Enables outbound half-closure so calling `outbound.finish()` propagates
    /// TCP FIN on sockets and `SSH_MSG_CHANNEL_EOF` on NIOSSH child channels.
    private static let halfCloseConfiguration = NIOAsyncChannel<ByteBuffer, ByteBuffer>.Configuration(
        isOutboundHalfClosureEnabled: true
    )

    public nonisolated let boundPort: Int

    private let disconnectBroadcaster: CitadelDisconnectBroadcaster
    private var disconnectObserverID: UUID?
    private var runTask: Task<Void, Never>?
    private var closeListener: (@Sendable () async -> Void)?
    private var terminated = false
    private var terminationError: Error?
    private var userClosed = false
    private var terminationWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    internal static func open(
        forward: PortForward,
        client: UncheckedSSHClient,
        disconnectBroadcaster: CitadelDisconnectBroadcaster
    ) async throws -> CitadelForwardChannel {
        try OpenSSHForwardInvocation.validate(forward)
        guard client.value.isConnected else {
            throw TaskShellError.processFailed("The SSH connection is not active.")
        }
        switch forward.kind {
        case .local:
            return try await openLocalForward(
                forward: forward,
                client: client,
                disconnectBroadcaster: disconnectBroadcaster
            )
        case .remote:
            return try await openRemoteForward(
                forward: forward,
                client: client,
                disconnectBroadcaster: disconnectBroadcaster
            )
        case .dynamic:
            return try await openDynamicSOCKS5Forward(
                forward: forward,
                client: client,
                disconnectBroadcaster: disconnectBroadcaster
            )
        }
    }

    private init(
        boundPort: Int,
        disconnectBroadcaster: CitadelDisconnectBroadcaster
    ) {
        self.boundPort = boundPort
        self.disconnectBroadcaster = disconnectBroadcaster
    }

    public func waitForTermination() async throws {
        if terminated {
            if let terminationError { throw terminationError }
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if terminated {
                    if let terminationError {
                        continuation.resume(throwing: terminationError)
                    } else {
                        continuation.resume()
                    }
                } else {
                    terminationWaiters[waiterID] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelTerminationWaiter(waiterID) }
        }
    }

    public func close() async {
        userClosed = true
        if let observerID = disconnectObserverID {
            disconnectObserverID = nil
            disconnectBroadcaster.removeObserver(observerID)
        }
        let listenerCloser = closeListener
        closeListener = nil
        let activeTask = runTask
        runTask = nil
        activeTask?.cancel()
        if let listenerCloser {
            await listenerCloser()
        }
        // Wait for the forwarding task to complete cleanup — crucially, for
        // remote forwards this ensures `cancel-tcpip-forward` and Citadel's
        // inbound handler unregistration finish before callers reopen the port.
        if let activeTask {
            await activeTask.value
        }
        finishTermination(error: nil)
    }

    private func attach(
        runTask: Task<Void, Never>,
        closeListener: (@Sendable () async -> Void)?
    ) {
        self.runTask = runTask
        self.closeListener = closeListener
        self.disconnectObserverID = disconnectBroadcaster.addObserver { [weak self] in
            Task {
                await self?.handleTransportDisconnect()
            }
        }
    }

    private func handleTransportDisconnect() async {
        guard !userClosed, !terminated else { return }
        if let observerID = disconnectObserverID {
            disconnectObserverID = nil
            disconnectBroadcaster.removeObserver(observerID)
        }
        let listenerCloser = closeListener
        closeListener = nil
        let activeTask = runTask
        runTask = nil
        activeTask?.cancel()
        if let listenerCloser {
            await listenerCloser()
        }
        finishTermination(
            error: TaskShellError.processFailed("The SSH connection closed unexpectedly.")
        )
    }

    private func handleLoopExit(error: Error?) async {
        if let observerID = disconnectObserverID {
            disconnectObserverID = nil
            disconnectBroadcaster.removeObserver(observerID)
        }
        let listenerCloser = closeListener
        closeListener = nil
        runTask = nil
        if let listenerCloser {
            await listenerCloser()
        }
        if userClosed {
            finishTermination(error: nil)
        } else {
            let failure = error ?? TaskShellError.processFailed("The SSH port forward stopped unexpectedly.")
            finishTermination(error: failure)
        }
    }

    private func finishTermination(error: Error?) {
        guard !terminated else { return }
        terminated = true
        terminationError = error
        let waiters = Array(terminationWaiters.values)
        terminationWaiters.removeAll()
        for waiter in waiters {
            if let error {
                waiter.resume(throwing: error)
            } else {
                waiter.resume()
            }
        }
    }

    private func cancelTerminationWaiter(_ id: UUID) {
        terminationWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    // MARK: - Local forwarding (-L)

    private static func openLocalForward(
        forward: PortForward,
        client: UncheckedSSHClient,
        disconnectBroadcaster: CitadelDisconnectBroadcaster
    ) async throws -> CitadelForwardChannel {
        guard let targetHost = forward.targetHost, let targetPort = forward.targetPort else {
            throw ForwardValidationError.missingTarget
        }
        let bindHost = normalizeHost(forward.bindAddress)
        let normalizedTarget = normalizeHost(targetHost)
        let serverChannel = try await bindLocalListener(
            eventLoop: client.value.eventLoop,
            host: bindHost,
            port: forward.bindPort
        )
        let actualPort = serverChannel.channel.localAddress?.port ?? forward.bindPort
        let channel = CitadelForwardChannel(
            boundPort: actualPort,
            disconnectBroadcaster: disconnectBroadcaster
        )
        let task = Task { [weak channel] in
            var exitError: Error?
            do {
                try await serverChannel.executeThenClose { inbound in
                    await withDiscardingTaskGroup { group in
                        defer { group.cancelAll() }
                        do {
                            for try await accepted in inbound {
                                group.addTask {
                                    await Self.handleLocalClient(
                                        accepted,
                                        sshClient: client,
                                        targetHost: normalizedTarget,
                                        targetPort: targetPort
                                    )
                                }
                            }
                        } catch {
                            exitError = error
                        }
                    }
                }
            } catch {
                exitError = error
            }
            await channel?.handleLoopExit(error: exitError)
        }
        await channel.attach(runTask: task) {
            try? await serverChannel.channel.close()
        }
        return channel
    }

    private static func handleLocalClient(
        _ localClient: NIOAsyncChannel<ByteBuffer, ByteBuffer>,
        sshClient: UncheckedSSHClient,
        targetHost: String,
        targetPort: Int
    ) async {
        let originator = localClient.channel.remoteAddress
            ?? (try? SocketAddress(ipAddress: "127.0.0.1", port: 0))
        guard let originator else {
            try? await localClient.channel.close()
            return
        }
        do {
            let remoteChannel = try await openDirectTCPIPAsyncChannel(
                sshClient: sshClient,
                targetHost: targetHost,
                targetPort: targetPort,
                originator: originator
            )
            try await bridge(localClient, remoteChannel)
        } catch {
            try? await localClient.channel.close()
        }
    }

    // MARK: - Remote forwarding (-R)

    private static func openRemoteForward(
        forward: PortForward,
        client: UncheckedSSHClient,
        disconnectBroadcaster: CitadelDisconnectBroadcaster
    ) async throws -> CitadelForwardChannel {
        guard let targetHost = forward.targetHost, let targetPort = forward.targetPort else {
            throw ForwardValidationError.missingTarget
        }
        let bindHost = normalizeHost(forward.bindAddress)
        let normalizedTarget = normalizeHost(targetHost)

        let readiness = RemoteForwardReadiness()
        let ownerBox = ForwardChannelBox()
        let (acceptedStream, acceptedContinuation) =
            AsyncStream<NIOAsyncChannel<ByteBuffer, ByteBuffer>>.makeStream()

        // Use Citadel's lower-level `withRemotePortForward(host:port:onOpen:handleChannel:)`
        // directly so we wrap each accepted `forwarded-tcpip` SSH child channel with
        // `CitadelSSHChannelDataCodec` AND `isOutboundHalfClosureEnabled = true`.
        let task = Task {
            var exitError: Error?
            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        defer { acceptedContinuation.finish() }
                        try await client.value.withRemotePortForward(
                            host: bindHost,
                            port: forward.bindPort,
                            onOpen: { opened in
                                await readiness.succeed(boundPort: opened.boundPort)
                            },
                            handleChannel: { childChannel, _ in
                                childChannel.pipeline.addHandlers([
                                    SSHOutboundHalfCloseGuardHandler(),
                                    CitadelSSHChannelDataCodec()
                                ])
                                    .flatMapThrowing {
                                        let asyncChannel = try NIOAsyncChannel<ByteBuffer, ByteBuffer>(
                                            wrappingChannelSynchronously: childChannel,
                                            configuration: Self.halfCloseConfiguration
                                        )
                                        acceptedContinuation.yield(asyncChannel)
                                    }
                            }
                        )
                    }
                    group.addTask {
                        await withDiscardingTaskGroup { acceptGroup in
                            defer { acceptGroup.cancelAll() }
                            for await inboundClient in acceptedStream {
                                acceptGroup.addTask {
                                    await Self.handleRemoteAcceptedClient(
                                        inboundClient,
                                        localHost: normalizedTarget,
                                        localPort: targetPort
                                    )
                                }
                            }
                        }
                    }
                    defer {
                        acceptedContinuation.finish()
                        group.cancelAll()
                    }
                    try await group.next()
                }
            } catch {
                exitError = error
                await readiness.fail(error)
            }
            if let channel = await ownerBox.get() {
                await channel.handleLoopExit(error: exitError)
            }
        }

        do {
            let boundPort = try await readiness.wait()
            let channel = CitadelForwardChannel(
                boundPort: boundPort,
                disconnectBroadcaster: disconnectBroadcaster
            )
            await ownerBox.set(channel)
            await channel.attach(runTask: task, closeListener: nil)
            return channel
        } catch {
            task.cancel()
            await task.value
            throw error
        }
    }

    private static func handleRemoteAcceptedClient(
        _ inboundClient: NIOAsyncChannel<ByteBuffer, ByteBuffer>,
        localHost: String,
        localPort: Int
    ) async {
        do {
            let localChannel = try await ClientBootstrap(group: inboundClient.channel.eventLoop)
                .channelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
                .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                .connect(host: localHost, port: localPort)
                .flatMapThrowing { channel in
                    try NIOAsyncChannel<ByteBuffer, ByteBuffer>(
                        wrappingChannelSynchronously: channel,
                        configuration: Self.halfCloseConfiguration
                    )
                }
                .get()
            try await bridge(inboundClient, localChannel)
        } catch {
            try? await inboundClient.channel.close()
        }
    }

    // MARK: - Dynamic SOCKS5 forwarding (-D)

    private static func openDynamicSOCKS5Forward(
        forward: PortForward,
        client: UncheckedSSHClient,
        disconnectBroadcaster: CitadelDisconnectBroadcaster
    ) async throws -> CitadelForwardChannel {
        let bindHost = normalizeHost(forward.bindAddress)
        let serverChannel = try await bindLocalListener(
            eventLoop: client.value.eventLoop,
            host: bindHost,
            port: forward.bindPort
        )
        let actualPort = serverChannel.channel.localAddress?.port ?? forward.bindPort
        let channel = CitadelForwardChannel(
            boundPort: actualPort,
            disconnectBroadcaster: disconnectBroadcaster
        )
        let task = Task { [weak channel] in
            var exitError: Error?
            do {
                try await serverChannel.executeThenClose { inbound in
                    await withDiscardingTaskGroup { group in
                        defer { group.cancelAll() }
                        do {
                            for try await accepted in inbound {
                                group.addTask {
                                    await Self.handleSOCKS5Client(accepted, sshClient: client)
                                }
                            }
                        } catch {
                            exitError = error
                        }
                    }
                }
            } catch {
                exitError = error
            }
            await channel?.handleLoopExit(error: exitError)
        }
        await channel.attach(runTask: task) {
            try? await serverChannel.channel.close()
        }
        return channel
    }

    private static func handleSOCKS5Client(
        _ localClient: NIOAsyncChannel<ByteBuffer, ByteBuffer>,
        sshClient: UncheckedSSHClient
    ) async {
        let originator = localClient.channel.remoteAddress
            ?? (try? SocketAddress(ipAddress: "127.0.0.1", port: 0))
        guard let originator else {
            try? await localClient.channel.close()
            return
        }
        do {
            try await withTaskCancellationHandler {
                try await localClient.executeThenClose { inbound, outbound in
                    var iterator = inbound.makeAsyncIterator()
                    let channelToClose = localClient.channel
                    let watchdog = Task {
                        try? await Task.sleep(for: socks5HandshakeTimeout)
                        guard !Task.isCancelled else { return }
                        channelToClose.close(promise: nil)
                    }
                    let handshake: SOCKS5HandshakeResult?
                    do {
                        handshake = try await Self.performSOCKS5Handshake(
                            iterator: &iterator,
                            outbound: outbound
                        )
                        watchdog.cancel()
                    } catch {
                        watchdog.cancel()
                        throw error
                    }
                    guard let handshake else { return }

                    let remoteChannel: NIOAsyncChannel<ByteBuffer, ByteBuffer>
                    do {
                        remoteChannel = try await openDirectTCPIPAsyncChannel(
                            sshClient: sshClient,
                            targetHost: handshake.target.host,
                            targetPort: handshake.target.port,
                            originator: originator
                        )
                    } catch {
                        try? await outbound.write(
                            ByteBuffer(data: SOCKS5Protocol.encodeReply(status: .hostUnreachable))
                        )
                        return
                    }

                    try await outbound.write(
                        ByteBuffer(data: SOCKS5Protocol.encodeReply(status: .succeeded))
                    )

                    try await withTaskCancellationHandler {
                        try await remoteChannel.executeThenClose { remoteInbound, remoteOutbound in
                            if !handshake.trailingBytes.isEmpty {
                                try await remoteOutbound.write(ByteBuffer(data: handshake.trailingBytes))
                            }
                            let reverseCopy = Task {
                                for try await buffer in remoteInbound {
                                    try await outbound.write(buffer)
                                }
                                outbound.finish()
                            }
                            defer { reverseCopy.cancel() }
                            while let buffer = try await iterator.next() {
                                try await remoteOutbound.write(buffer)
                            }
                            remoteOutbound.finish()
                            try await reverseCopy.value
                        }
                    } onCancel: {
                        remoteChannel.channel.close(promise: nil)
                    }
                }
            } onCancel: {
                localClient.channel.close(promise: nil)
            }
        } catch {
            try? await localClient.channel.close()
        }
    }

    private struct SOCKS5HandshakeResult {
        var target: SOCKS5Protocol.Target
        var trailingBytes: Data
    }

    private static func performSOCKS5Handshake(
        iterator: inout NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator,
        outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>
    ) async throws -> SOCKS5HandshakeResult? {
        var buffer = Data()

        // Step 1: Greeting
        var greetingConsumed = 0
        greetingLoop: while true {
            switch SOCKS5Protocol.parseGreeting(buffer) {
            case .incomplete:
                guard let chunk = try await iterator.next() else { return nil }
                buffer.append(contentsOf: chunk.readableBytesView)
                if buffer.count > maximumSOCKS5HeaderBytes { return nil }
            case .invalid:
                return nil
            case .complete(let methods, let consumed):
                let selection = SOCKS5Protocol.selectNoAuthReply(methods: methods)
                try await outbound.write(ByteBuffer(data: selection.reply))
                guard selection.accepted else { return nil }
                greetingConsumed = consumed
                break greetingLoop
            }
        }
        buffer.removeFirst(greetingConsumed)

        // Step 2: CONNECT request
        while true {
            switch SOCKS5Protocol.parseConnectRequest(buffer) {
            case .incomplete:
                guard let chunk = try await iterator.next() else { return nil }
                buffer.append(contentsOf: chunk.readableBytesView)
                if buffer.count > maximumSOCKS5HeaderBytes { return nil }
            case .invalid(let status):
                try? await outbound.write(ByteBuffer(data: SOCKS5Protocol.encodeReply(status: status)))
                return nil
            case .complete(let target, let consumed):
                let trailing = Data(buffer.dropFirst(consumed))
                return SOCKS5HandshakeResult(target: target, trailingBytes: trailing)
            }
        }
    }

    // MARK: - Shared NIO helpers

    private static func bindLocalListener(
        eventLoop: EventLoop,
        host: String,
        port: Int
    ) async throws -> NIOAsyncChannel<NIOAsyncChannel<ByteBuffer, ByteBuffer>, Never> {
        try await ServerBootstrap(group: eventLoop)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .bind(host: host, port: port) { childChannel in
                childChannel.eventLoop.makeCompletedFuture {
                    try NIOAsyncChannel<ByteBuffer, ByteBuffer>(
                        wrappingChannelSynchronously: childChannel,
                        configuration: Self.halfCloseConfiguration
                    )
                }
            }
    }

    private static func openDirectTCPIPAsyncChannel(
        sshClient: UncheckedSSHClient,
        targetHost: String,
        targetPort: Int,
        originator: SocketAddress
    ) async throws -> NIOAsyncChannel<ByteBuffer, ByteBuffer> {
        let rawChannel = try await sshClient.value.createDirectTCPIPChannel(
            using: SSHChannelType.DirectTCPIP(
                targetHost: targetHost,
                targetPort: targetPort,
                originatorAddress: originator
            )
        ) { channel in
            channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).flatMap {
                channel.pipeline.addHandler(SSHOutboundHalfCloseGuardHandler())
            }
        }
        return try await rawChannel.eventLoop.submit {
            try NIOAsyncChannel<ByteBuffer, ByteBuffer>(
                wrappingChannelSynchronously: rawChannel,
                configuration: Self.halfCloseConfiguration
            )
        }.get()
    }

    private static func bridge(
        _ a: NIOAsyncChannel<ByteBuffer, ByteBuffer>,
        _ b: NIOAsyncChannel<ByteBuffer, ByteBuffer>
    ) async throws {
        try await withTaskCancellationHandler {
            try await a.executeThenClose { inboundA, outboundA in
                try await b.executeThenClose { inboundB, outboundB in
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            for try await buffer in inboundA {
                                try await outboundB.write(buffer)
                            }
                            outboundB.finish()
                        }
                        group.addTask {
                            for try await buffer in inboundB {
                                try await outboundA.write(buffer)
                            }
                            outboundA.finish()
                        }
                        try await group.waitForAll()
                    }
                }
            }
        } onCancel: {
            a.channel.close(promise: nil)
            b.channel.close(promise: nil)
        }
    }

    private static func normalizeHost(_ host: String) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]"), trimmed.count >= 2 {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }
}

private actor RemoteForwardReadiness {
    private enum State {
        case pending
        case open(Int)
        case failed(Error)
    }

    private var state = State.pending
    private var waiter: CheckedContinuation<Int, Error>?

    func succeed(boundPort: Int) {
        guard case .pending = state else { return }
        state = .open(boundPort)
        waiter?.resume(returning: boundPort)
        waiter = nil
    }

    func fail(_ error: Error) {
        guard case .pending = state else { return }
        state = .failed(error)
        waiter?.resume(throwing: error)
        waiter = nil
    }

    func wait() async throws -> Int {
        switch state {
        case .open(let port):
            return port
        case .failed(let error):
            throw error
        case .pending:
            return try await withCheckedThrowingContinuation { continuation in
                switch state {
                case .open(let port):
                    continuation.resume(returning: port)
                case .failed(let error):
                    continuation.resume(throwing: error)
                case .pending:
                    waiter = continuation
                }
            }
        }
    }
}

private actor ForwardChannelBox {
    private var channel: CitadelForwardChannel?
    func set(_ value: CitadelForwardChannel) { channel = value }
    func get() -> CitadelForwardChannel? { channel }
}
