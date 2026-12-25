//
//  AITaggingBatchTests.swift
//  ReTaggerTests
//
//  验证 AI 打标签分批提交：单次请求不超限、进度真实、失败隔离、停止后不再提交
//

import Testing
import Foundation
@testable import ReTagger

@MainActor
@Suite(.serialized)
struct AITaggingBatchTests {

    private struct Outcome {
        /// 每批的曲目数，失败的批次为 nil
        var batches: [Int?] = []
        var progress: [Double] = []
    }

    /// 对 count 首曲目打标签直到结束。afterStart 在开始后立即执行，onBatch 在每批返回时执行
    private func tag(
        _ count: Int,
        on server: AIServerStub,
        afterStart: (AppCoordinator) async throws -> Void = { _ in },
        onBatch: @escaping (AppCoordinator) -> Void = { _ in }
    ) async throws -> Outcome {
        let backendURL = try await server.start()
        defer { server.stop() }
        var outcome = Outcome()

        try await withAudioWorkspace(["a.flac"], backendURL: backendURL) { coordinator, workspace in
            coordinator.audioFiles = (0..<count).map { index in
                let name = "\(index).flac"
                return AudioMetadata(filePath: workspace.appendingPathComponent(name), fileName: name, fileSizeBytes: 0)
            }
            var isFinished = false
            coordinator.startAITagging(coordinator.audioFiles.map(\.id)) { _, result in
                outcome.batches.append(try? result.get().count)
                outcome.progress.append(coordinator.aiTaggingRun!.progress)
                onBatch(coordinator)
            } onFinish: {
                isFinished = true
            }
            #expect(coordinator.aiTaggingRun?.completed == 0)
            try await afterStart(coordinator)

            for _ in 0..<200 where !isFinished { try await Task.sleep(nanoseconds: 50_000_000) }
            try #require(isFinished)
            #expect(coordinator.aiTaggingRun == nil)
        }
        return outcome
    }

    @Test func largeSelectionIsSplitIntoBatches() async throws {
        let server = try AIServerStub()
        let outcome = try await tag(450, on: server)

        #expect(server.requests.map(\.count) == Array(repeating: 20, count: 22) + [10])
        #expect(server.requests.flatMap { $0 } == (0..<450).map { "\($0).flac" })
        #expect(outcome.batches.compactMap { $0 }.reduce(0, +) == 450)
        // 进度按已返回的批次递增
        #expect(outcome.progress == (0..<23).map { Double($0 * 20) / 450 })
    }

    @Test func failedBatchDoesNotAffectTheOthers() async throws {
        let server = try AIServerStub(failingRequests: [2: 500])
        let outcome = try await tag(70, on: server)

        #expect(outcome.batches == [20, nil, 20, 10])
    }

    @Test func twoFailuresInARowEndTheRun() async throws {
        let server = try AIServerStub(failingRequests: [2: 402, 3: 402])
        let outcome = try await tag(100, on: server)

        #expect(outcome.batches == [20, nil, nil])
        #expect(server.requests.count == 3)
    }

    /// 停止时已提交的一批后端照常扣点，要等它返回并保留结果
    @Test func stoppingKeepsTheSubmittedBatch() async throws {
        let server = try AIServerStub(responseDelay: 0.3)
        let outcome = try await tag(60, on: server, afterStart: { coordinator in
            for _ in 0..<100 where server.requests.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
            #expect(coordinator.aiTaggingRun?.canStop == true)
            coordinator.stopAITagging()
            #expect(coordinator.aiTaggingRun?.canStop == false)
        })

        #expect(outcome.batches == [20])
        #expect(server.requests.count == 1)
    }

    @Test func tracksRemovedMidwayAreNotSubmitted() async throws {
        let server = try AIServerStub()
        _ = try await tag(45, on: server, onBatch: { coordinator in
            coordinator.audioFiles.removeAll { ["20.flac", "44.flac"].contains($0.fileName) }
        })

        #expect(server.requests.map(\.count) == [20, 19, 4])
    }
}
