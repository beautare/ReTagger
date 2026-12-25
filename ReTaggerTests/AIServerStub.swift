//
//  AIServerStub.swift
//  ReTaggerTests
//
//  只监听本机的 AI 服务替身：给请求里的每首歌返回同样的标题和流派建议，failing 里的文件返回失败，
//  failingRequests 按请求次序（从 1 开始）整次返回指定的 HTTP 错误码
//

import Foundation
import Network

nonisolated final class AIServerStub: @unchecked Sendable {
    static let title = "AI New Title"
    static let genre = "AI New Genre"
    static let failure = "AI stub failure"

    private let listener: NWListener
    private let title: String
    private let failing: Set<String>
    private let failingRequests: [Int: Int]
    private let responseDelay: TimeInterval
    /// 每次请求里的文件名。监听和测试都在主线程，不需要加锁
    private(set) var requests: [[String]] = []

    init(
        title: String = AIServerStub.title,
        failing: Set<String> = [],
        failingRequests: [Int: Int] = [:],
        responseDelay: TimeInterval = 0
    ) throws {
        self.title = title
        self.failing = failing
        self.failingRequests = failingRequests
        self.responseDelay = responseDelay
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    /// 开始监听并返回服务地址
    func start() async throws -> String {
        listener.newConnectionHandler = { [self] connection in
            connection.start(queue: .main)
            answer(connection, received: Data())
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: .main)
        }
        return "http://127.0.0.1:\(listener.port!.rawValue)"
    }

    func stop() {
        listener.newConnectionHandler = nil
        listener.cancel()
    }

    private func answer(_ connection: NWConnection, received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [self] data, _, isComplete, error in
            let received = received + (data ?? Data())
            guard let paths = filePaths(in: received) else {
                // 请求体还没收完
                if error == nil, !isComplete { answer(connection, received: received) }
                return
            }
            requests.append(paths.map { URL(fileURLWithPath: $0).lastPathComponent })
            if let status = failingRequests[requests.count] {
                respond(on: connection, status: status, body: Data(Self.failure.utf8))
                return
            }
            let results = paths.map { path in
                isFailing(path)
                    ? ["filePath": path, "status": "FAILED", "errorMessage": Self.failure]
                    : ["filePath": path, "status": "SUCCESS", "correctedTitle": title, "correctedGenre": Self.genre]
            }
            let failedCount = paths.filter(isFailing).count
            let stats = ["totalFiles": paths.count, "successCount": paths.count - failedCount, "failedCount": failedCount]
            let body = try! JSONSerialization.data(withJSONObject: ["results": results, "stats": stats, "fromCache": false])
            respond(on: connection, status: 200, body: body)
        }
    }

    private func respond(on connection: NWConnection, status: Int, body: Data) {
        let head = "HTTP/1.1 \(status) Stub\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        DispatchQueue.main.asyncAfter(deadline: .now() + responseDelay) {
            connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private func isFailing(_ path: String) -> Bool {
        failing.contains(URL(fileURLWithPath: path).lastPathComponent)
    }

    private func filePaths(in request: Data) -> [String]? {
        guard let head = request.range(of: Data("\r\n\r\n".utf8)),
              let body = try? JSONSerialization.jsonObject(with: request[head.upperBound...]) as? [String: Any],
              let files = body["files"] as? [[String: Any]] else { return nil }
        return files.compactMap { $0["filePath"] as? String }
    }
}
