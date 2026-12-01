import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket

struct SessionRPCError: Error, Equatable {
    let method: String
    let code: Int
    let message: String

    var summary: String {
        let reason = code == -32601 || code == -32602 ? "Codex 会话接口不兼容" : "Codex 会话请求失败"
        return "\(reason)（\(method)，\(code)）"
    }
}

/// Read-only JSON-RPC connection to the existing Codex daemon. Requests run serially.
final class SessionSocket: SessionReading, ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    private static let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let channel: Channel
    // Accessed only on the channel's event loop.
    private var sequence = 0
    private var pending: EventLoopPromise<Data>?

    private init(_ channel: Channel) { self.channel = channel }

    static func connect(path: String) async throws -> SessionSocket {
        let upgrade = try await ClientBootstrap(group: group)
            .connectTimeout(.seconds(4))
            .connect(unixDomainSocketPath: path) { channel in
                let deadline = channel.eventLoop.scheduleTask(in: .seconds(8)) { channel.close(promise: nil) }
                let upgrader = NIOTypedWebSocketClientUpgrader<SessionSocket>(maxFrameSize: 8 << 20) { channel, _ in
                    let socket = SessionSocket(channel)
                    let frames = NIOWebSocketFrameAggregator(minNonFinalFragmentSize: 0,
                        maxAccumulatedFrameCount: 1024, maxAccumulatedFrameSize: 8 << 20)
                    return channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandlers([frames, socket])
                        return socket
                    }
                }
                let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/", headers: ["Host": "localhost"])
                let config = NIOTypedHTTPClientUpgradeConfiguration(upgradeRequestHead: head, upgraders: [upgrader]) {
                    $0.eventLoop.makeFailedFuture(WatcherError.incompatible)
                }
                return channel.pipeline.configureUpgradableHTTPClientPipeline(configuration: .init(upgradeConfiguration: config))
                    .map { result in
                        result.whenComplete { outcome in
                            deadline.cancel()
                            if case .failure = outcome { channel.close(promise: nil) }
                        }
                        return result
                    }
            }
        let socket = try await upgrade.get()
        do {
            let _: EmptyReply = try await socket.request("initialize", params: [
                "clientInfo": ["name": "codex_quota_watcher", "version": "1.0"]
            ])
            try await socket.send(["method": "initialized"]).get()
            return socket
        } catch {
            socket.close()
            throw error
        }
    }

    private struct EmptyReply: Decodable {}
    private struct Failure: Decodable { let code: Int; let message: String }
    private struct Reply<Value: Decodable>: Decodable { let result: Value?; let error: Failure? }

    func request<T: Decodable>(_ method: String, params: [String: Any] = [:]) async throws -> T {
        let bytes = try await channel.eventLoop.flatSubmit { [self] () -> EventLoopFuture<Data> in
            guard channel.isActive, pending == nil else { return channel.eventLoop.makeFailedFuture(WatcherError.disconnected) }
            sequence += 1
            let promise = channel.eventLoop.makePromise(of: Data.self)
            pending = promise
            let timeout = channel.eventLoop.scheduleTask(in: .seconds(10)) { self.close() }
            send(["id": sequence, "method": method, "params": params]).whenFailure { _ in self.close() }
            promise.futureResult.whenComplete { _ in timeout.cancel() }
            return promise.futureResult
        }.get()
        let reply = try JSONDecoder().decode(Reply<T>.self, from: bytes)
        if let error = reply.error {
            throw SessionRPCError(method: method, code: error.code, message: error.message)
        }
        guard let result = reply.result else { throw WatcherError.incompatible }
        return result
    }

    private func send(_ message: [String: Any]) -> EventLoopFuture<Void> {
        do {
            let data = try JSONSerialization.data(withJSONObject: message)
            let frame = WebSocketFrame(fin: true, opcode: .text, maskKey: .random(), data: ByteBuffer(bytes: data))
            return channel.writeAndFlush(frame)
        } catch { return channel.eventLoop.makeFailedFuture(error) }
    }

    func close() { channel.close(promise: nil) }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch frame.opcode {
        case .text:
            let bytes = Data(frame.unmaskedData.readableBytesView)
            guard let json = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  json["method"] == nil, json["id"] as? Int == sequence, let pending else { return }
            self.pending = nil
            pending.succeed(bytes)
        case .ping:
            let pong = WebSocketFrame(fin: true, opcode: .pong, maskKey: .random(), data: frame.unmaskedData)
            channel.writeAndFlush(pong, promise: nil)
        case .connectionClose: close()
        default: break
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) { close() }
    func channelInactive(context: ChannelHandlerContext) {
        pending?.fail(WatcherError.disconnected)
        pending = nil
        context.fireChannelInactive()
    }
}
