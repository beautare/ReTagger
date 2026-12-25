//
//  AudioOutputChangeTests.swift
//  ReTaggerTests
//
//  插拔耳机、切换输出设备后，播放必须从断点接着响，不能只剩界面显示“正在播放”
//

import AVFoundation
import Combine
import Foundation
import Testing
@testable import ReTagger

@Suite(.serialized)
@MainActor
struct AudioOutputChangeTests {
    @Test func playingTrackContinuesFromTheSamePosition() async throws {
        try await withPlayback { service, engine, tracks in
            service.play()
            service.seek(to: 5)
            try await Task.sleep(for: .milliseconds(300))

            simulateOutputDeviceChange(engine)

            #expect(await eventually { engine.isRunning })
            #expect(service.timeline.isPlaying)
            #expect(service.state.currentTrackID == tracks[0].id)
            let resumed = service.timeline.currentTime
            #expect((5.0..<8.0).contains(resumed))
            // 位置继续往前走，说明节点真的在出声而不只是标志位为真
            #expect(await eventually { service.timeline.currentTime > resumed + 0.2 })
        }
    }

    /// 窗口在后台时时间线停止刷新，断点不能退回到切到后台的那一刻
    @Test func positionIsKeptWhileTimelineIsSuspended() async throws {
        try await withPlayback { service, engine, _ in
            service.play()
            service.updateTimelineVisibility(.background)
            try await Task.sleep(for: .milliseconds(1500))
            #expect(service.timeline.currentTime < 0.5)

            simulateOutputDeviceChange(engine)

            #expect(await eventually { engine.isRunning })
            #expect((1.0..<4.0).contains(service.timeline.currentTime))
        }
    }

    @Test func pausedTrackStaysPausedAndCanResume() async throws {
        try await withPlayback { service, engine, tracks in
            service.play()
            service.seek(to: 5)
            service.pause()

            simulateOutputDeviceChange(engine)
            try await Task.sleep(for: .milliseconds(300))

            #expect(!service.timeline.isPlaying)
            #expect(!engine.isRunning)
            #expect((4.9..<6.0).contains(service.timeline.currentTime))

            service.play()
            #expect(await eventually { service.timeline.currentTime > 5.3 })
            #expect(service.state.currentTrackID == tracks[0].id)
        }
    }

    /// 冲突面板的试听播放器有自己的引擎，要单独恢复
    @Test func inlinePreviewContinuesFromTheSamePosition() async throws {
        try await withSilentTracks { tracks in
            let preview = InlineAudioPreview()
            defer { preview.stop() }
            preview.togglePlayPause(for: tracks[0])
            preview.seek(to: 5)
            #expect(await eventually { preview.currentTime > 5.2 })
            let engine = try #require(preview.engine)

            simulateOutputDeviceChange(engine)

            #expect(await eventually { engine.isRunning })
            #expect(preview.isPlaying)
            let resumed = preview.currentTime
            #expect((5.0..<8.0).contains(resumed))
            #expect(await eventually { preview.currentTime > resumed + 0.2 })
        }
    }

    /// 试听时只有进度在变，不能让整个同名处理窗口每 0.1 秒重绘一次
    @Test func previewProgressOnlyUpdatesTheClock() async throws {
        try await withSilentTracks { tracks in
            let preview = InlineAudioPreview()
            defer { preview.stop() }
            preview.togglePlayPause(for: tracks[0])
            #expect(await eventually { preview.currentTime > 0 })

            var windowUpdates = 0
            let subscription = preview.objectWillChange.sink { windowUpdates += 1 }
            defer { subscription.cancel() }
            let start = preview.currentTime
            #expect(await eventually { preview.currentTime > start + 0.5 })
            #expect(windowUpdates == 0)
        }
    }

    // MARK: - 辅助

    /// 与系统的做法一致：先停掉引擎，再从后台线程发通知
    private func simulateOutputDeviceChange(_ engine: AVAudioEngine) {
        engine.stop()
        DispatchQueue.global().async {
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
        }
    }

    private func withPlayback(
        _ body: (AudioPlaybackService, AVAudioEngine, [AudioMetadata]) async throws -> Void
    ) async throws {
        try await withSilentTracks { tracks in
            let engine = AVAudioEngine()
            let service = AudioPlaybackService(engine: engine)
            defer { service.clear() }
            service.load(queue: tracks, startAt: tracks[0], order: .sequential)
            try await body(service, engine, tracks)
        }
    }

    private func withSilentTracks(_ body: ([AudioMetadata]) async throws -> Void) async throws {
        let directory = try AudioFixture.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let tracks = try (1...2).map { index in
            let url = directory.appendingPathComponent("\(index).wav")
            try AudioFixture.makeSilentWAV(seconds: 20, at: url)
            return AudioMetadata(filePath: url, fileName: url.lastPathComponent)
        }
        try await body(tracks)
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<60 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }
}
