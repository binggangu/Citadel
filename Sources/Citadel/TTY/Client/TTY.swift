import Foundation
import Logging
import NIO
@preconcurrency import NIOSSH
import NIOConcurrencyHelpers

/// Represents an error that occurred while processing TTY standard error output
public struct TTYSTDError: Error {
    /// The error message as a raw byte buffer
    public let message: ByteBuffer
}

/// A pair of streams representing the stdout and stderr output of an executed command
public struct ExecCommandStream {
    /// An async stream of bytes representing the standard output
    public let stdout: AsyncThrowingStream<ByteBuffer, Error>
    /// An async stream of bytes representing the standard error
    public let stderr: AsyncThrowingStream<ByteBuffer, Error>
    
    struct Continuation {
        let stdout: AsyncThrowingStream<ByteBuffer, Error>.Continuation
        let stderr: AsyncThrowingStream<ByteBuffer, Error>.Continuation
        
        func onOutput(_ output: ExecCommandHandler.Output) {
            switch output {
            case .stdout(let buffer):
                stdout.yield(buffer)
            case .stderr(let buffer):
                stderr.yield(buffer)
            case .eof(let error):
                stdout.finish(throwing: error)
                stderr.finish(throwing: error)
            case .channelSuccess:
                ()
            case .exit(0):
                stdout.finish()
                stderr.finish()
            case .exit(let status):
                stdout.finish(throwing: SSHClient.CommandFailed(exitCode: status))
                stderr.finish(throwing: SSHClient.CommandFailed(exitCode: status))
            }
        }
    }
}

/// Represents the output from an executed command, either stdout or stderr data
public enum ExecCommandOutput {
    /// Standard output data as a byte buffer
    case stdout(ByteBuffer)
    /// Standard error data as a byte buffer 
    case stderr(ByteBuffer)
}

/// An async sequence that provides TTY output data
@available(macOS 15.0, *)
public struct TTYOutput: AsyncSequence {
    internal let sequence: AsyncThrowingStream<ExecCommandOutput, Error>
    internal var flowControl: TTYInboundFlowControl? = nil
    public typealias Element = ExecCommandOutput

    public struct AsyncIterator: AsyncIteratorProtocol {
        public typealias Element = ExecCommandOutput
        var iterator: AsyncThrowingStream<ExecCommandOutput, Error>.AsyncIterator
        let flowControl: TTYInboundFlowControl?

        public mutating func next() async throws -> ExecCommandOutput? {
            let output = try await iterator.next()
            switch output {
            case .stdout(let buffer), .stderr(let buffer):
                flowControl?.consumed(buffer.readableBytes)
            case nil:
                ()
            }
            return output
        }
    }

    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(iterator: sequence.makeAsyncIterator(), flowControl: flowControl)
    }
}

/// PTY 输出读取背压（Rabbit Shell 补丁⑩，2026-12-05，REMOTE_TEST_ISSUES-20261205 P1-01）。
///
/// 上游把 PTY 输出 yield 进无上限的 AsyncThrowingStream，而 NIOSSH 在数据交给通道 pipeline 后
/// 立即补发 WINDOW_ADJUST——消费方读不过来时通道窗口永不耗尽，服务器一直发，数据全部堆在内存里；
/// 8 MiB 默认窗口下 Ctrl+C 之后还要排空数秒的在途数据。这里做两件事：
/// 1. PTY 通道通告较小的接收窗口 `windowSize`（默认 1 MiB，NIOSSH 补丁 `SSHChildChannelOptions.targetWindowSize`），
///    限制 Ctrl+C 时已在路上的数据量；exec / SFTP 等其他通道仍用默认大窗口；
/// 2. 已交给流但消费方尚未取走的字节超过 `highWatermark` 时关闭子通道 autoRead，NIOSSH 不读即不释放
///    窗口、服务器随之停发；消费方取到 `lowWatermark` 以下再恢复 autoRead 并显式 read()。
/// 计数只在通道 EventLoop 上读写；消费方经 `eventLoop.execute` 回报取走的字节。
final class TTYInboundFlowControl: @unchecked Sendable {
    let windowSize: UInt32

    private var channel: Channel?
    private var watermarks: TTYInboundWatermarks

    /// 窗口 1 MiB 取自 RTT 约 320ms 链路的远程对照（seq 洪泛吞吐 / Ctrl+C 到输出停止）：
    /// 512 KiB 583～649 KiB/s / 0.39～0.76 秒，1 MiB 812 KiB/s / 0.65 秒，2 MiB 828～1037 KiB/s / 0.76～1.75 秒，
    /// 4～8 MiB 1.4～2.0 MB/s / 2.3 秒以上
    init(windowSize: UInt32 = 1024 * 1024, highWatermark: Int = 1024 * 1024, lowWatermark: Int = 256 * 1024) {
        self.windowSize = windowSize
        self.watermarks = TTYInboundWatermarks(highWatermark: highWatermark, lowWatermark: lowWatermark)
    }

    /// 通道 EventLoop 上调用：绑定通道
    func attach(_ channel: Channel) {
        channel.eventLoop.preconditionInEventLoop()
        self.channel = channel
    }

    /// 通道 EventLoop 上调用：数据已 yield 给消费方
    func received(_ bytes: Int) {
        guard let channel else { return }
        channel.eventLoop.preconditionInEventLoop()
        if watermarks.received(bytes) {
            channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
        }
    }

    /// 任意线程调用：消费方已取走数据
    func consumed(_ bytes: Int) {
        guard bytes > 0, let channel else { return }
        channel.eventLoop.execute {
            guard self.watermarks.consumed(bytes) else { return }
            channel.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
            // autoRead 只在下一次读取完成后才自动续读，暂停期间没有在途读取，必须显式发起
            channel.read()
        }
    }
}

/// `TTYInboundFlowControl` 的水位判定（纯逻辑）
struct TTYInboundWatermarks {
    let highWatermark: Int
    let lowWatermark: Int
    private(set) var bufferedBytes = 0
    private(set) var paused = false

    init(highWatermark: Int, lowWatermark: Int) {
        precondition(0 <= lowWatermark && lowWatermark < highWatermark)
        self.highWatermark = highWatermark
        self.lowWatermark = lowWatermark
    }

    /// 返回 true 表示须暂停读取
    mutating func received(_ bytes: Int) -> Bool {
        bufferedBytes += bytes
        guard !paused, bufferedBytes >= highWatermark else { return false }
        paused = true
        return true
    }

    /// 返回 true 表示须恢复读取
    mutating func consumed(_ bytes: Int) -> Bool {
        bufferedBytes = max(0, bufferedBytes - bytes)
        guard paused, bufferedBytes <= lowWatermark else { return false }
        paused = false
        return true
    }
}

/// Allows writing data to a TTY's standard input and controlling terminal properties
public struct TTYStdinWriter {
    internal let channel: Channel

    /// Write raw bytes to the TTY's standard input
    /// - Parameter buffer: The bytes to write
    public func write(_ buffer: ByteBuffer) async throws {
        try await channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buffer)))
    }

    public func changeSize(cols: Int, rows: Int, pixelWidth:Int, pixelHeight:Int) async throws {
        try await channel.triggerUserOutboundEvent(
            SSHChannelRequestEvent.WindowChangeRequest(
                terminalCharacterWidth: cols,
                terminalRowHeight: rows,
                terminalPixelWidth: pixelWidth,
                terminalPixelHeight: pixelHeight
            )
        )
    }
}

final class ExecCommandHandler: ChannelDuplexHandler, Sendable {
    enum Output {
        case channelSuccess
        case stdout(ByteBuffer)
        case stderr(ByteBuffer)
        case eof(Error?)
        case exit(Int)
    }
    
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    let logger: Logger
    let onOutput: @Sendable (Channel, Output) -> Void

    init(
        logger: Logger,
        onOutput: @escaping @Sendable (Channel, Output) -> Void
    ) {
        self.logger = logger
        self.onOutput = onOutput
    }
    
    func handlerAdded(context: ChannelHandlerContext) {
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { error in
            self.logger.debug("Failed to set allowRemoteHalfClosure: \(error)")
            context.fireErrorCaught(error)
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case is NIOSSH.ChannelSuccessEvent:
            onOutput(context.channel, .channelSuccess)
        case is NIOSSH.ChannelFailureEvent:
            onOutput(context.channel, .eof(CitadelError.channelFailure))
        case let status as SSHChannelRequestEvent.ExitStatus:
            onOutput(context.channel, .exit(status.exitStatus))
        default:
            self.logger.debug("Received unknown channel event in command handler: \(event)")
            context.fireUserInboundEventTriggered(event)
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        onOutput(context.channel, .eof(nil))
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let data = self.unwrapInboundIn(data)

        guard case .byteBuffer(let buffer) = data.data else {
            logger.error("Unable to process channelData for executed command. Data was not a ByteBuffer")
            return onOutput(context.channel, .eof(SSHExecError.invalidData))
        }
        
        switch data.type {
        case .channel:
            onOutput(context.channel, .stdout(buffer))
        case .stdErr:
            onOutput(context.channel, .stderr(buffer))
        default:
            self.logger.debug("Received channel data not known by Citadel")
            // We don't know this std channel
            ()
        }
    }
    
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        onOutput(context.channel, .eof(error))
    }
}

extension SSHClient {
    /// Error thrown when a command exits with a non-zero status code
    public struct CommandFailed: Error {
        /// The exit code returned by the command
        public let exitCode: Int
    }

    /// Executes a command on the remote server and returns its output as a single buffer
    /// - Parameters:
    ///   - command: The command to execute on the remote server
    ///   - maxResponseSize: Maximum allowed size of the combined output in bytes. Defaults to Int.max
    ///   - mergeStreams: Whether to include stderr output in the result. Defaults to false
    ///   - inShell: Whether to execute the command within a shell context. Defaults to false
    /// - Returns: A ByteBuffer containing the command's output
    /// - Throws: CitadelError.commandOutputTooLarge if output exceeds maxResponseSize
    ///          CommandFailed if the command exits with non-zero status
    /// 
    /// ## Example
    /// ```swift
    /// // Simple command execution
    /// let output = try await client.executeCommand("ls -la")
    /// print(String(buffer: output))
    /// 
    /// // Execute with merged stderr and limited output size
    /// let result = try await client.executeCommand(
    ///     "find /",
    ///     maxResponseSize: 1024 * 1024, // 1MB max
    ///     mergeStreams: true
    /// )
    /// ```
    public func executeCommand(
        _ command: String,
        maxResponseSize: Int = .max,
        mergeStreams: Bool = false,
        inShell: Bool = false
    ) async throws -> ByteBuffer {
        var result = ByteBuffer()
        let stream = try await executeCommandStream(command, inShell: inShell)

        for try await chunk in stream {
            switch chunk {
            case .stderr(let chunk):
                guard mergeStreams else {
                    logger.debug("Error data received, but ignored because `mergeStreams` is disabled")
                    continue
                }

                fallthrough
            case .stdout(let chunk):
                let newResponseSize = chunk.readableBytes + result.readableBytes

                if newResponseSize > maxResponseSize {
                    throw CitadelError.commandOutputTooLarge
                }

                result.writeImmutableBuffer(chunk)
            }
        }

        return result
    }

    /// Executes a command on the remote server and returns a stream of its output
    /// - Parameters:
    ///   - command: The command to execute on the remote server
    ///   - environment: Array of environment variables to set for the command. This requires `PermitUserEnvironment` to be enabled in your OpenSSH server's configuration.
    ///   - inShell: Whether to execute the command within a shell context. Defaults to false
    /// - Returns: An async stream that yields command output as it becomes available
    /// - Throws: CommandFailed if the command exits with non-zero status
    /// 
    /// ## Example
    /// ```swift
    /// // Stream command output as it arrives
    /// let stream = try await client.executeCommandStream("tail -f /var/log/system.log")
    /// for try await output in stream {
    ///     switch output {
    ///     case .stdout(let buffer):
    ///         print("stdout:", String(buffer: buffer))
    ///     case .stderr(let buffer):
    ///         print("stderr:", String(buffer: buffer))
    ///     }
    /// }
    /// ```
    public func executeCommandStream(
        _ command: String,
        environment: [SSHChannelRequestEvent.EnvironmentRequest] = [],
        inShell: Bool = false
    ) async throws -> AsyncThrowingStream<ExecCommandOutput, Error> {
        try await _executeCommandStream(
            environment: environment,
            mode: inShell ? .tty(command: command) : .command(command)
        ).output
    }

    enum CommandMode {
        case pty(SSHChannelRequestEvent.PseudoTerminalRequest), tty(command: String?), command(String)
    }

    internal func _executeCommandStream(
        environment: [SSHChannelRequestEvent.EnvironmentRequest] = [],
        mode: CommandMode,
        flowControl: TTYInboundFlowControl? = nil
    ) async throws -> (channel: Channel, output: AsyncThrowingStream<ExecCommandOutput, Error>) {
        let (stream, streamContinuation) = AsyncThrowingStream<ExecCommandOutput, Error>.makeStream()

        let hasReceivedChannelSuccess = NIOLockedValueBox<Bool>(false)
        let exitCode = NIOLockedValueBox<Int?>(nil)

        let handler = ExecCommandHandler(logger: logger) { channel, output in
            switch output {
            case .stdout(let stdout):
                streamContinuation.yield(.stdout(stdout))
                flowControl?.received(stdout.readableBytes)
            case .stderr(let stderr):
                streamContinuation.yield(.stderr(stderr))
                flowControl?.received(stderr.readableBytes)
            case .eof(let error):
                self.logger.debug("EOF triggered, ending the command stream.")
                if let error {
                    streamContinuation.finish(throwing: error)
                } else if let exitCode = exitCode.withLockedValue({ $0 }), exitCode != 0 {
                    streamContinuation.finish(throwing: CommandFailed(exitCode: exitCode))
                } else {
                    streamContinuation.finish()
                }
            case .channelSuccess:
                if case .tty(.some(let command)) = mode, !hasReceivedChannelSuccess.withLockedValue({ $0 }) {
                    let commandData = SSHChannelData(
                        type: .channel,
                        data: .byteBuffer(ByteBuffer(string: command + ";exit\n"))
                    )
                    channel.writeAndFlush(commandData, promise: nil)
                    hasReceivedChannelSuccess.withLockedValue({ $0 = true })
                }
            case .exit(let status):
                self.logger.debug("Process exited with status code \(status). Will await on EOF for correct exit")
                exitCode.withLockedValue({ $0 = status })
            }
        }

        let channel = try await eventLoop.flatSubmit { [eventLoop, sshHandler = session.sshHandler] in
            let createChannel = eventLoop.makePromise(of: Channel.self)
            sshHandler.value.createChannel(createChannel) { channel, _ in
                guard let flowControl else {
                    return channel.pipeline.addHandlers(handler)
                }
                // 窗口只能在通道打开消息发出前（initializer 内）设置
                flowControl.attach(channel)
                return channel.setOption(SSHChildChannelOptions.targetWindowSize, value: flowControl.windowSize).flatMap {
                    channel.pipeline.addHandlers(handler)
                }
            }

            eventLoop.scheduleTask(in: .seconds(15)) {
                createChannel.fail(CitadelError.channelCreationFailed)
            }

            return createChannel.futureResult
        }.get()

        for env in environment {
            try await channel.triggerUserOutboundEvent(env)
        }

        switch mode {
        case .pty(let request):
            try await channel.triggerUserOutboundEvent(request)
            fallthrough
        case .tty:
            try await channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ShellRequest(
                wantReply: true
            ))
        case .command(let command):
            try await channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ExecRequest(
                command: command,
                wantReply: true
            ))
        }
        
        return (channel, stream)
    }

    /// Creates a pseudo-terminal (PTY) session and executes the provided closure with input/output streams
    /// - Parameters:
    ///   - request: PTY configuration parameters
    ///   - environment: Array of environment variables to set for the PTY session. This requires `PermitUserEnvironment` to be enabled in your OpenSSH server's configuration.
    ///   - perform: Closure that receives TTY input/output streams and performs terminal operations
    /// - Throws: Any errors that occur during PTY setup or operation
    @available(macOS 15.0, *)
    public func withPTY(
        _ request: SSHChannelRequestEvent.PseudoTerminalRequest,
        environment: [SSHChannelRequestEvent.EnvironmentRequest] = [],
        perform: (_ inbound: TTYOutput, _ outbound: TTYStdinWriter) async throws -> Void
    ) async throws {
        let flowControl = TTYInboundFlowControl()
        let (channel, output) = try await _executeCommandStream(
            environment: environment,
            mode: .pty(request),
            flowControl: flowControl
        )

        func close() async throws {
            try await channel.close()
        }

        do {
            let inbound = TTYOutput(sequence: output, flowControl: flowControl)
            try await perform(inbound, TTYStdinWriter(channel: channel))
            try await close()
        } catch {
            try await close()
            throw error
        }
    }

    /// Creates a TTY session and executes the provided closure with input/output streams
    /// 
    /// - Parameters:
    ///   - environment: Array of environment variables to set for the TTY session
    ///   - perform: Closure that receives TTY input/output streams and performs terminal operations
    /// - Throws: Any errors that occur during TTY setup or operation
    /// 
    /// ## Example
    /// ```swift
    /// // Create an interactive shell session
    /// try await client.withTTY { inbound, outbound in
    ///     // Send commands
    ///     try await outbound.write(ByteBuffer(string: "echo $PATH\n"))
    ///     
    ///     // Process output
    ///     for try await output in inbound {
    ///         switch output {
    ///         case .stdout(let buffer):
    ///             print(String(buffer: buffer))
    ///         case .stderr(let buffer):
    ///             print("Error:", String(buffer: buffer))
    ///         }
    ///     }
    /// }
    /// ```
    @available(macOS 15.0, *)
    public func withTTY(
        environment: [SSHChannelRequestEvent.EnvironmentRequest] = [],
        perform: (_ inbound: TTYOutput, _ outbound: TTYStdinWriter) async throws -> Void
    ) async throws {
        let (channel, output) = try await _executeCommandStream(
            environment: environment,
            mode: .tty(command: nil)
        )

        func close() async throws {
            try await channel.close()
        }

        do {
            let inbound = TTYOutput(sequence: output)
            try await perform(inbound, TTYStdinWriter(channel: channel))
            try await close()
        } catch {
            try await close()
            throw error
        }
    }

    /// Executes a command via SSH exec channel with bidirectional I/O
    ///
    /// Unlike `withTTY` which opens a shell session, this method executes a specific
    /// command via the SSH exec channel (RFC 4254). The exec channel is 8-bit safe
    /// and suitable for binary data transfer without PTY escape sequence processing.
    ///
    /// - Parameters:
    ///   - command: The command to execute on the remote server
    ///   - environment: Array of environment variables to set for the command
    ///   - perform: Closure that receives input/output streams for bidirectional communication
    /// - Throws: Any errors that occur during exec setup or operation
    ///
    /// ## Example
    /// ```swift
    /// // Execute a command with bidirectional I/O
    /// try await client.withExec("python3 ~/.myapp/server.py") { inbound, outbound in
    ///     // Send data to stdin
    ///     try await outbound.write(ByteBuffer(string: "GET / HTTP/1.1\r\n\r\n"))
    ///
    ///     // Read response from stdout
    ///     for try await output in inbound {
    ///         switch output {
    ///         case .stdout(let buffer):
    ///             // Process stdout (8-bit safe)
    ///             handleResponse(buffer)
    ///         case .stderr(let buffer):
    ///             // Process stderr
    ///             logError(buffer)
    ///         }
    ///     }
    /// }
    /// ```
    @available(macOS 15.0, *)
    public func withExec(
        _ command: String,
        environment: [SSHChannelRequestEvent.EnvironmentRequest] = [],
        perform: (_ inbound: TTYOutput, _ outbound: TTYStdinWriter) async throws -> Void
    ) async throws {
        let (channel, output) = try await _executeCommandStream(
            environment: environment,
            mode: .command(command)
        )

        func close() async throws {
            try await channel.close()
        }

        do {
            let inbound = TTYOutput(sequence: output)
            try await perform(inbound, TTYStdinWriter(channel: channel))
            try await close()
        } catch {
            try await close()
            throw error
        }
    }

    /// Executes a command and returns separate stdout and stderr streams
    /// 
    /// Example:
    /// ```swift
    /// let client = try await SSHClient(/* ... */)
    /// 
    /// // Execute a command with separate stdout/stderr handling
    /// let streams = try await client.executeCommandPair("make")
    /// 
    /// // Handle stdout
    /// Task {
    ///     for try await output in streams.stdout {
    ///         print("stdout:", String(buffer: output))
    ///     }
    /// }
    /// 
    /// // Handle stderr
    /// Task {
    ///     for try await error in streams.stderr {
    ///         print("stderr:", String(buffer: error))
    ///     }
    /// }
    /// ```
    /// - Parameters:
    ///   - command: The command to execute on the remote server
    ///   - inShell: Whether to execute the command within a shell context. Defaults to false
    /// - Returns: An ExecCommandStream containing separate stdout and stderr streams
    /// - Throws: CommandFailed if the command exits with non-zero status
    public func executeCommandPair(_ command: String, inShell: Bool = false) async throws -> ExecCommandStream {
        var stdoutContinuation: AsyncThrowingStream<ByteBuffer, Error>.Continuation!
        var stderrContinuation: AsyncThrowingStream<ByteBuffer, Error>.Continuation!
        let stdout = AsyncThrowingStream<ByteBuffer, Error>(bufferingPolicy: .unbounded) { continuation in
            stdoutContinuation = continuation
        }
        
        let stderr = AsyncThrowingStream<ByteBuffer, Error>(bufferingPolicy: .unbounded) { continuation in
            stderrContinuation = continuation
        }
        
        let handler = ExecCommandStream.Continuation(
            stdout: stdoutContinuation,
            stderr: stderrContinuation
        )
        
        Task {
            do {
                let stream = try await executeCommandStream(command, inShell: inShell)
                for try await chunk in stream {
                    switch chunk {
                    case .stdout(let buffer):
                        handler.stdout.yield(buffer)
                    case .stderr(let buffer):
                        handler.stderr.yield(buffer)
                    }
                }
                
                handler.stdout.finish()
                handler.stderr.finish()
            } catch {
                handler.stdout.finish(throwing: error)
                handler.stderr.finish(throwing: error)
            }
        }
        
        return ExecCommandStream(stdout: stdout, stderr: stderr)
    }
}
