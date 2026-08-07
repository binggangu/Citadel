import NIO
@preconcurrency import NIOSSH
import Logging
import NIOConcurrencyHelpers

final class SSHClientInboundChannelHandler: Sendable {
    typealias TCPIPForwardHandler = @Sendable (Channel, SSHChannelType.ForwardedTCPIP) -> EventLoopFuture<Void>
    let forwardedTCPIPHosts = NIOLockedValueBox(
        [SSHRemotePortForward: TCPIPForwardHandler]()
    )

    init() {}

    enum HandleRegistrationResult: Error {
        case success
        case alreadyRegistered
    }

    nonisolated func registerForwardedTCPIP(host: String, port: Int, handler: @escaping TCPIPForwardHandler) -> HandleRegistrationResult {
        let bound = SSHRemotePortForward(
            host: host,
            boundPort: port
        )
        return forwardedTCPIPHosts.withLockedValue { hosts in
            if hosts.keys.contains(bound) {
                return .alreadyRegistered
            }
            hosts[bound] = handler
            return .success
        }
    }

    nonisolated func unregisterForwardedTCPIP(host: String, port: Int) {
        let bound = SSHRemotePortForward(
            host: host,
            boundPort: port
        )
        forwardedTCPIPHosts.withLockedValue { hosts in
            _ = hosts.removeValue(forKey: bound)
        }
    }

    nonisolated func handleChannel(channel: Channel, channelType: SSHChannelType) -> EventLoopFuture<Void> {
        switch channelType {
        case .session:
            return channel.eventLoop.makeFailedFuture(CitadelError.unsupported)
        case .directTCPIP:
            return channel.eventLoop.makeFailedFuture(CitadelError.unsupported)
        case .forwardedTCPIP(let forwardedTCPIP):
            return forwardedTCPIPHosts.withLockedValue { hosts in
                let bound = SSHRemotePortForward(
                    host: forwardedTCPIP.listeningHost,
                    boundPort: forwardedTCPIP.listeningPort
                )
                guard let host = hosts[bound] else {
                    return channel.eventLoop.makeFailedFuture(CitadelError.channelCreationFailed)
                }

                return host(channel, forwardedTCPIP)
            }
        }
    }
}

final class ClientHandshakeHandler: ChannelInboundHandler, Sendable {
    typealias InboundIn = Any

    private let promise: EventLoopPromise<Void>
    /// 登录闸机定时器（可选）：nil 表示不安排超时——调用方（如应用层自己的
    /// 建连竞速）已覆盖整体预算时，库层不再额外设限。定时器在裁决落定后取消，
    /// 不让 promise 被定时器闭包多持有到超时点。
    private let timeoutTask: NIOLockedValueBox<Scheduled<Void>?>
    let logger = Logger(label: "nl.orlandos.citadel.handshake")

    /// A future that will be fulfilled when the handshake is complete.
    public var authenticated: EventLoopFuture<Void> {
        promise.futureResult
    }

    init(eventLoop: EventLoop, loginTimeout: TimeAmount?) {
        let promise = eventLoop.makePromise(of: Void.self)
        self.promise = promise
        self.timeoutTask = NIOLockedValueBox(nil)

        if let loginTimeout {
            let task = eventLoop.scheduleTask(deadline: .now() + loginTimeout) {
                promise.fail(ChannelError.connectTimeout(loginTimeout))
            }
            timeoutTask.withLockedValue { $0 = task }
        }
    }

    private func cancelTimeout() {
        timeoutTask.withLockedValue { task in
            task?.cancel()
            task = nil
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent {
            cancelTimeout()
            self.promise.succeed(())
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        cancelTimeout()
        self.promise.fail(error)
    }

    deinit {
        struct Disconnected: Error {}
        cancelTimeout()
        self.promise.fail(Disconnected())
    }
}

public struct SSHClientSettings: Sendable {
    public var host: String
    public var port: Int
    public var authenticationMethod: @Sendable () -> SSHAuthenticationMethod
    public var hostKeyValidator: SSHHostKeyValidator
    public var algorithms: SSHAlgorithms = SSHAlgorithms()
    public var protocolOptions: Set<SSHProtocolOption> = []
    public var group: EventLoopGroup = MultiThreadedEventLoopGroup.singleton
    internal var channelHandlers: [ChannelHandler & Sendable] = []
    public var connectTimeout: TimeAmount = .seconds(30)
    /// 登录（TCP+KEX+主机密钥裁决+认证）总时限。默认 10 秒保持上游历史行为；
    /// 传 nil 则不安排库层闸机——适用于调用方已有自己的建连超时竞速
    ///（尤其主机密钥裁决需要等待用户交互确认的场景，10 秒硬上限会提前
    /// 宣判失败并在裁决迟到时产生无主的已认证连接）。
    public var loginTimeout: TimeAmount? = .seconds(10)

    public init(
        host: String,
        port: Int = 22,
        authenticationMethod: @Sendable @escaping () -> SSHAuthenticationMethod,
        hostKeyValidator: SSHHostKeyValidator
    ) {
        self.host = host
        self.port = port
        self.authenticationMethod = authenticationMethod
        self.hostKeyValidator = hostKeyValidator
    }
}

final class SSHClientSession: Sendable {
    let channel: Channel
    let sshHandler: NIOLoopBoundBox<NIOSSHHandler>
    let inboundChannelHandler: SSHClientInboundChannelHandler
    
    init(channel: Channel, inboundChannelHandler: SSHClientInboundChannelHandler, sshHandler: NIOSSHHandler) {
        self.channel = channel
        self.inboundChannelHandler = inboundChannelHandler
        self.sshHandler = NIOLoopBoundBox(sshHandler, eventLoop: channel.eventLoop)
    }
    
    /// Creates a new SSH session on the given channel. This allows you to use an existing channel for the SSH session.
    /// - authenticationMethod: The authentication method to use, see `SSHAuthenticationMethod`.
    /// - hostKeyValidator: The host key validator to use, see `SSHHostKeyValidator`.
    /// - algorithms: The algorithms to use, will use the default algorithms if not specified.
    /// - protocolOptions: The protocol options to use, will use the default options if not specified.
    /// - group: The event loop group to use, will use a new group with one thread if not specified.
    static func addHandlers(
        on channel: Channel,
        authenticationMethod: @escaping @Sendable @autoclosure () -> SSHAuthenticationMethod,
        inboundChannelHandler: SSHClientInboundChannelHandler,
        hostKeyValidator: SSHHostKeyValidator,
        algorithms: SSHAlgorithms = SSHAlgorithms(),
        protocolOptions: Set<SSHProtocolOption> = []
    ) -> EventLoopFuture<Void> {
        addHandlers(
            on: channel,
            inboundChannelHandler: SSHClientInboundChannelHandler(),
            settings: SSHClientSettings(
                host: "127.0.0.1",
                port: 22,
                authenticationMethod: authenticationMethod,
                hostKeyValidator: hostKeyValidator
            )
        )
    }

    /// Creates a new SSH session on the given channel. This allows you to use an existing channel for the SSH session.
    /// - channel: The channel to use for the SSH session, could be an existing TCP socket or proxy connection.
    /// - settings: The settings to use for the SSH session.
    static func addHandlers(
        on channel: Channel,
        inboundChannelHandler: SSHClientInboundChannelHandler,
        settings: SSHClientSettings
    ) -> EventLoopFuture<Void> {
        let handshakeHandler = ClientHandshakeHandler(
            eventLoop: channel.eventLoop,
            loginTimeout: settings.loginTimeout
        )
        var clientConfiguration = SSHClientConfiguration(
            userAuthDelegate: settings.authenticationMethod(),
            serverAuthDelegate: settings.hostKeyValidator
        )
        
        settings.algorithms.apply(to: &clientConfiguration)
        
        for option in settings.protocolOptions {
            option.apply(to: &clientConfiguration)
        }
        
        do {
            // Honor the documented `channelHandlers` "prehandlers that execute first":
            // they were stored on settings but never added to the pipeline, so callers
            // could not observe the channel during the handshake (e.g. wire closeFuture
            // to abort a pending interactive host key validation on connection drop).
            if !settings.channelHandlers.isEmpty {
                try channel.pipeline.syncOperations.addHandlers(settings.channelHandlers)
            }
            try channel.pipeline.syncOperations.addHandlers(
                NIOSSHHandler(
                    role: .client(clientConfiguration),
                    allocator: channel.allocator,
                    inboundChildChannelInitializer: { channel, channelType in
                        return inboundChannelHandler.handleChannel(channel: channel, channelType: channelType)
                    }
                ),
                handshakeHandler
            )
            return channel.eventLoop.makeSucceededVoidFuture()
        } catch {
            return channel.eventLoop.makeFailedFuture(error)
        }
    }

    /// Creates a new SSH session on a new channel. This will connect to the given host and port.
    /// - settings: The settings to use for the SSH session.
    static func connect(
        settings: SSHClientSettings
    ) async throws -> SSHClientSession {
        let eventLoop = settings.group.any()
        let inboundChannelHandler = SSHClientInboundChannelHandler()
        var clientConfiguration = SSHClientConfiguration(
            userAuthDelegate: settings.authenticationMethod(),
            serverAuthDelegate: settings.hostKeyValidator
        )
        
        settings.algorithms.apply(to: &clientConfiguration)
        
        for option in settings.protocolOptions {
            option.apply(to: &clientConfiguration)
        }
        
        let bootstrap = ClientBootstrap(group: eventLoop).channelInitializer { channel in
            return Self.addHandlers(on: channel, inboundChannelHandler: inboundChannelHandler, settings: settings)
        }
        .connectTimeout(settings.connectTimeout)
//        .channelOption(ChannelOptions.autoRead, value: true)
        .channelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1)
        .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
        
        return try await bootstrap.connect(host: settings.host, port: settings.port).flatMap { channel in
            channel.pipeline.handler(type: ClientHandshakeHandler.self).flatMap { handshakeHandler in
                handshakeHandler.authenticated
            }.flatMap {
                channel.pipeline.handler(type: NIOSSHHandler.self)
            }.map { sshHandler in
                SSHClientSession(channel: channel, inboundChannelHandler: inboundChannelHandler, sshHandler: sshHandler)
            }.flatMapError { error in
                // 握手/认证失败（loginTimeout 闸机、主机密钥被拒、认证失败等）时
                // 关闭通道：此前失败路径不关闭 channel，TCP 连接与管道残留直至
                // 对端回收；若主机密钥裁决迟到使握手在后台完成认证，更会泄漏
                // 一条无主的已认证连接
                channel.close(promise: nil)
                return channel.eventLoop.makeFailedFuture(error)
            }
        }.get()
    }
    
    /// Creates a new SSH session on a new channel. This will connect to the given host and port.
    /// - Parameters:
    ///  - host: The host to connect to.
    /// - port: The port to connect to.
    /// - authenticationMethod: The authentication method to use, see `SSHAuthenticationMethod`.
    /// - hostKeyValidator: The host key validator to use, see `SSHHostKeyValidator`.
    /// - algorithms: The algorithms to use, will use the default algorithms if not specified.
    /// - protocolOptions: The protocol options to use, will use the default options if not specified.
    /// - group: The event loop group to use, will use a new group with one thread if not specified.
    /// - channelHandlers: Pass in an array of channel prehandlers that execute first. Default empty array
    /// - connectTimeout: Pass in the time before the connection times out. Default 30 seconds.
    /// - loginTimeout: Pass in the time before the login (handshake + authentication) times out. Default 10 seconds. Pass nil to disable the login timeout entirely.
    static func connect(
        host: String,
        port: Int = 22,
        authenticationMethod: @Sendable @escaping @autoclosure () -> SSHAuthenticationMethod,
        hostKeyValidator: SSHHostKeyValidator,
        algorithms: SSHAlgorithms = SSHAlgorithms(),
        protocolOptions: Set<SSHProtocolOption> = [],
        group: EventLoopGroup = MultiThreadedEventLoopGroup.singleton,
        channelHandlers: [ChannelHandler] = [],
        connectTimeout: TimeAmount = .seconds(30),
        loginTimeout: TimeAmount? = .seconds(10)
    ) async throws -> SSHClientSession {
        var settings = SSHClientSettings(
            host: host,
            port: port,
            authenticationMethod: authenticationMethod,
            hostKeyValidator: hostKeyValidator
        )

        settings.algorithms = algorithms
        settings.protocolOptions = protocolOptions
        settings.group = group
        settings.channelHandlers = channelHandlers
        settings.connectTimeout = connectTimeout
        settings.loginTimeout = loginTimeout

        return try await connect(
            settings: settings
        )
    }
}

public struct InvalidHostKey: Error, Equatable {}

/// A host key validator that can be used to validate an SSH host key. This can be used to validate the host key against a set of trusted keys, or to accept any key.
public struct SSHHostKeyValidator: NIOSSHClientServerAuthenticationDelegate, Sendable {
    private enum Method {
        case trustedKeys(Set<NIOSSHPublicKey>)
        case acceptAnything
        case custom(NIOSSHClientServerAuthenticationDelegate)
    }
    
    private let method: Method
    
    public func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        switch method {
        case .trustedKeys(let keys):
            if keys.contains(hostKey) {
                validationCompletePromise.succeed(())
            } else {
                validationCompletePromise.fail(InvalidHostKey())
            }
        case .acceptAnything:
            validationCompletePromise.succeed(())
        case .custom(let validator):
            validator.validateHostKey(hostKey: hostKey, validationCompletePromise: validationCompletePromise)
        }
    }
    
    /// Creates a new host key validator that will validate the host key against the given set of trusted keys. If the host key is not in the set, the validation will fail.
    /// - Parameter keys: The set of trusted keys.
    public static func trustedKeys(_ keys: Set<NIOSSHPublicKey>) -> SSHHostKeyValidator {
        SSHHostKeyValidator(method: .trustedKeys(keys))
    }
    
    /// Creates a new host key validator that will accept any host key. This is not recommended for production use.
    public static func acceptAnything() -> SSHHostKeyValidator {
        SSHHostKeyValidator(method: .acceptAnything)
    }
    
    /// Creates a new host key validator that will use the given custom validator. This can be used to implement custom host key validation logic.
    public static func custom(_ validator: NIOSSHClientServerAuthenticationDelegate) -> SSHHostKeyValidator {
        SSHHostKeyValidator(method: .custom(validator))
    }
}
