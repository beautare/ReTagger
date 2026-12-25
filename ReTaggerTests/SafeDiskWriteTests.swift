//
//  SafeDiskWriteTests.swift
//  ReTaggerTests
//
//  用真实音频文件验证落盘、撤回与重扫：不写错标签、不丢文件、改名后仍可撤回
//

import Testing
import Combine
import Foundation
@testable import ReTagger

@MainActor
@Suite(.serialized)
struct SafeDiskWriteTests {

    private func track(_ fileName: String, in coordinator: AppCoordinator) throws -> AudioMetadata {
        try #require(coordinator.audioFiles.first { $0.fileName == fileName })
    }

    /// 写入前先放一个新文件，它出现在列表里就说明重扫已经完成
    private func addRescanMarker(in workspace: URL) throws {
        try AudioFixture.copy(to: workspace.appendingPathComponent("marker.flac"))
    }

    private func hasRescanned(_ coordinator: AppCoordinator) -> Bool {
        coordinator.audioFiles.contains { $0.fileName == "marker.flac" }
    }

    private func waitForRescan(_ coordinator: AppCoordinator) async throws {
        for _ in 0..<100 where !hasRescanned(coordinator) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(hasRescanned(coordinator))
    }

    @Test(arguments: ["a.flac", "Album/a.flac"])
    func renamedTrackKeepsStateAndCanBeUndone(path: String) async throws {
        try await withAudioWorkspace([path, "b.flac"]) { coordinator, workspace in
            var reviewed = try track("a.flac", in: coordinator)
            reviewed.correctedTitle = "New Title"
            reviewed.suggestedFileName = "New Title.flac"
            reviewed.processingState = .awaitingConfirmation
            coordinator.audioFiles = coordinator.audioFiles.map { $0.id == reviewed.id ? reviewed : $0 }

            try addRescanMarker(in: workspace)
            _ = try await coordinator.commitToDisk(
                reviewed.confirming([.title, .fileName]),
                renamingTo: reviewed.suggestedFileName,
                from: reviewed
            )
            try await waitForRescan(coordinator)

            let renamed = try track("New Title.flac", in: coordinator)
            #expect(renamed.processingState == .completed)
            #expect(renamed.originalTitle == "New Title")
            #expect(coordinator.undoRecords[renamed.id] != nil)

            let restored = try await coordinator.undoAppliedMetadata(for: renamed.id)
            #expect(restored.processingState == .awaitingConfirmation)
            #expect(restored.correctedTitle == "New Title")
            #expect(restored.filePath.standardizedFileURL == workspace.appendingPathComponent(path).standardizedFileURL)
            let onDisk = try await coordinator.metadataService.readMetadata(from: restored.filePath)
            #expect(onDisk.originalTitle == "old title")
        }
    }

    @Test func manualEditWritesOnlyTheEditedField() async throws {
        try await withAudioWorkspace(["a.flac"]) { coordinator, _ in
            var reviewed = try track("a.flac", in: coordinator)
            reviewed.correctedTitle = "AI Title"
            reviewed.correctedGenre = "AI Genre"
            reviewed.processingState = .awaitingConfirmation

            let written = try await coordinator.commitToDisk(reviewed.editing(.title, to: "User Title"), from: reviewed)

            let onDisk = try await coordinator.metadataService.readMetadata(from: written.filePath)
            #expect(onDisk.originalTitle == "User Title")
            #expect(onDisk.originalGenre == "Rock")
            #expect(written.correctedGenre == "AI Genre")
        }
    }

    @Test func undoingManualEditReturnsToPreviousState() async throws {
        try await withAudioWorkspace(["a.flac"]) { coordinator, _ in
            let pending = try track("a.flac", in: coordinator)
            let written = try await coordinator.commitToDisk(pending.editing(.title, to: "User Title"), from: pending)
            #expect(written.processingState == .completed)

            let restored = try await coordinator.undoAppliedMetadata(for: written.id)
            #expect(restored.processingState == .pending)
            let onDisk = try await coordinator.metadataService.readMetadata(from: restored.filePath)
            #expect(onDisk.originalTitle == "old title")
        }
    }

    @Test func consecutiveEditsOfSameTrackEachGetABackup() async throws {
        try await withAudioWorkspace(["a.flac"]) { coordinator, _ in
            let pending = try track("a.flac", in: coordinator)
            let first = try await coordinator.commitToDisk(pending.editing(.title, to: "First"), from: pending)
            let second = try await coordinator.commitToDisk(first.editing(.title, to: "Second"), from: first)

            let restored = try await coordinator.undoAppliedMetadata(for: second.id)
            let onDisk = try await coordinator.metadataService.readMetadata(from: restored.filePath)
            #expect(onDisk.originalTitle == "First")
        }
    }

    @Test func repeatedWritesAreUndoneStepByStep() async throws {
        try await withAudioWorkspace(["a.flac"]) { coordinator, _ in
            var reviewed = try track("a.flac", in: coordinator)
            reviewed.correctedTitle = "AI Title"
            reviewed.suggestedFileName = "AI Title.flac"
            reviewed.processingState = .awaitingConfirmation

            let confirmed = try await coordinator.commitToDisk(
                reviewed.confirming([.title, .fileName]),
                renamingTo: reviewed.suggestedFileName,
                from: reviewed
            )
            _ = try await coordinator.commitToDisk(confirmed.editing(.genre, to: "Pop"), from: confirmed)

            let afterFirstUndo = try await coordinator.undoAppliedMetadata(for: reviewed.id)
            #expect(afterFirstUndo.fileName == "AI Title.flac")
            var onDisk = try await coordinator.metadataService.readMetadata(from: afterFirstUndo.filePath)
            #expect(onDisk.originalTitle == "AI Title")
            #expect(onDisk.originalGenre == "Rock")

            let afterSecondUndo = try await coordinator.undoAppliedMetadata(for: reviewed.id)
            #expect(afterSecondUndo.fileName == "a.flac")
            #expect(afterSecondUndo.correctedTitle == "AI Title")
            onDisk = try await coordinator.metadataService.readMetadata(from: afterSecondUndo.filePath)
            #expect(onDisk.originalTitle == "old title")
            #expect(coordinator.undoRecords.isEmpty)
        }
    }

    @Test func formatTheSystemCannotPlayIsStillWritable() async throws {
        try await withAudioWorkspace(["a.flac"]) { coordinator, workspace in
            let url = workspace.appendingPathComponent("b.dsf")
            try AudioFixture.makeDSF(at: url)
            let pending = try await coordinator.metadataService.readMetadata(from: url)

            _ = try await coordinator.commitToDisk(pending.editing(.title, to: "User Title"), from: pending)
            let onDisk = try await coordinator.metadataService.readMetadata(from: url)
            #expect(onDisk.originalTitle == "User Title")
        }
    }

    @Test func rewritingTheCurrentTrackKeepsQueueAndPosition() async throws {
        try await withAudioWorkspace(["b.flac"]) { coordinator, workspace in
            let url = workspace.appendingPathComponent("a.wav")
            try AudioFixture.makeSilentWAV(seconds: 20, at: url)
            let pending = try await coordinator.metadataService.readMetadata(from: url)
            coordinator.audioFiles.append(pending)

            let playback = coordinator.playbackService
            let position = 5.0
            playback.load(queue: coordinator.audioFiles, startAt: pending, order: .sequential)
            playback.seek(to: position)

            let written = try await coordinator.commitToDisk(
                pending.editing(.title, to: "User Title"),
                renamingTo: "renamed.wav",
                from: pending
            )
            #expect(playback.state.queueIDs.count == 2)
            #expect(playback.state.currentTrack?.filePath == written.filePath)
            #expect(playback.state.currentTrack?.originalTitle == "User Title")
            #expect(abs(playback.timeline.currentTime - position) < 0.01)

            let restored = try await coordinator.undoAppliedMetadata(for: written.id)
            #expect(playback.state.queueIDs.count == 2)
            #expect(playback.state.currentTrack?.filePath == restored.filePath)
            #expect(abs(playback.timeline.currentTime - position) < 0.01)
        }
    }

    @Test func rescanSkippedByAnotherWriteIsNotLost() async throws {
        try await withAudioWorkspace(["R1/a.flac", "R2/b.flac"]) { coordinator, workspace in
            let first = workspace.appendingPathComponent("R1", isDirectory: true)
            let second = workspace.appendingPathComponent("R2", isDirectory: true)
            coordinator.metadataCacheService.clearAll()
            coordinator.workspaceDirectories = [first, second]
            for directory in [first, second] {
                _ = try await coordinator.metadataCacheService.metadata(for: directory, includeSubdirectories: true)
            }
            try addRescanMarker(in: first)

            var staleListAppeared = false
            let pending = try track("a.flac", in: coordinator)
            let written = try await coordinator.commitToDisk(
                pending.editing(.title, to: "User Title"),
                renamingTo: "renamed.flac",
                from: pending
            )
            // 第一个目录的重扫还没执行，第二个目录的写入就已经开始
            coordinator.beginManagedFileOperation()
            let subscription = coordinator.$audioFiles.dropFirst().sink { files in
                staleListAppeared = staleListAppeared || files.contains { $0.fileName == "a.flac" }
            }
            defer { subscription.cancel() }
            await Task.yield()
            coordinator.endManagedFileOperation(affecting: [second])
            try await waitForRescan(coordinator)

            #expect(!staleListAppeared)
            #expect(try track("renamed.flac", in: coordinator).processingState == .completed)
            #expect(try track("renamed.flac", in: coordinator).id == written.id)
        }
    }

    @Test func failedRenameRollsBackTags() async throws {
        try await withAudioWorkspace(["a.flac"]) { coordinator, _ in
            let pending = try track("a.flac", in: coordinator)
            await #expect(throws: (any Error).self) {
                try await coordinator.commitToDisk(
                    pending.editing(.title, to: "User Title"),
                    renamingTo: "missing folder/a.flac",
                    from: pending
                )
            }
            let onDisk = try await coordinator.metadataService.readMetadata(from: pending.filePath)
            #expect(onDisk.originalTitle == "old title")
            #expect(coordinator.undoRecords.isEmpty)
        }
    }

    /// 检查名字之后才被外部占用：改名直接失败，既不覆盖也不加编号
    @Test func renamingOntoAnExistingFileFails() async throws {
        try await withAudioWorkspace(["a.flac", "b.flac"]) { coordinator, workspace in
            await #expect(throws: ReTaggerError.self) {
                try await coordinator.fileSystemService.renameFile(
                    from: workspace.appendingPathComponent("a.flac"), to: "b.flac"
                )
            }
            let names = try FileManager.default.contentsOfDirectory(atPath: workspace.path)
            #expect(names.sorted() == ["a.flac", "b.flac"])
        }
    }

    /// 新名字已被别的文件占用：两个文件都不动，也不自动加编号
    @Test func takenFileNameStopsTheWrite() async throws {
        try await withAudioWorkspace(["a.flac", "b.flac"]) { coordinator, workspace in
            var reviewed = try track("a.flac", in: coordinator)
            reviewed.correctedTitle = "New Title"
            reviewed.suggestedFileName = "B.flac"
            await #expect(throws: ReTaggerError.self) {
                try await coordinator.commitToDisk(
                    reviewed.confirming([.title, .fileName]),
                    renamingTo: reviewed.suggestedFileName,
                    from: reviewed
                )
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: workspace.path).sorted() == ["a.flac", "b.flac"])
            #expect(try await coordinator.metadataService.readMetadata(from: reviewed.filePath).originalTitle == "old title")
        }
    }

    @Test func failedTagWriteLeavesFileUntouched() async throws {
        try await withAudioWorkspace(["a.flac"]) { coordinator, workspace in
            let corrupted = workspace.appendingPathComponent("corrupted.flac")
            let content = Data("not audio".utf8)
            try content.write(to: corrupted)
            let pending = AudioMetadata(filePath: corrupted, fileName: "corrupted.flac")

            for _ in 0..<50 {
                await #expect(throws: (any Error).self) {
                    try await coordinator.commitToDisk(pending.editing(.title, to: "User Title"), from: pending)
                }
            }
            #expect(try Data(contentsOf: corrupted) == content)
            #expect(coordinator.undoRecords.isEmpty)
        }
    }

    @Test func failedRestoreKeepsTheExistingFile() async throws {
        try await withAudioWorkspace(["a.flac", "unreadable.flac"]) { coordinator, workspace in
            let original = workspace.appendingPathComponent("a.flac")
            let backup = workspace.appendingPathComponent("unreadable.flac")
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: backup.path)
            let before = try Data(contentsOf: original)

            await #expect(throws: (any Error).self) {
                try await coordinator.fileSystemService.restoreBackup(from: backup, to: original)
            }
            #expect(try Data(contentsOf: original) == before)
        }
    }

    @Test func restoreRecreatesMissingFile() async throws {
        try await withAudioWorkspace(["a.flac", "backup.flac"]) { coordinator, workspace in
            let original = workspace.appendingPathComponent("a.flac")
            let backup = workspace.appendingPathComponent("backup.flac")
            try FileManager.default.removeItem(at: original)

            try await coordinator.fileSystemService.restoreBackup(from: backup, to: original)
            #expect(try Data(contentsOf: original) == Data(contentsOf: backup))
        }
    }

    @Test func droppedFileSurvivesRescan() async throws {
        try await withAudioWorkspace(["a.flac"]) { coordinator, workspace in
            let outside = workspace.deletingLastPathComponent().appendingPathComponent("Downloads/dropped.flac")
            try AudioFixture.copy(to: outside)
            var dropped = try await coordinator.metadataService.readMetadata(from: outside)
            dropped.importSource = .dropped
            coordinator.audioFiles.append(dropped)

            try addRescanMarker(in: workspace)
            let pending = try track("a.flac", in: coordinator)
            _ = try await coordinator.commitToDisk(pending.editing(.title, to: "User Title"), from: pending)
            try await waitForRescan(coordinator)

            #expect(try track("dropped.flac", in: coordinator).importSource == .dropped)
        }
    }

    @Test func batchRescansOnceAfterTheLastWrite() async throws {
        let names = (0..<5).map { "\($0).flac" }
        try await withAudioWorkspace(names) { coordinator, workspace in
            try addRescanMarker(in: workspace)
            var updates = 0
            let subscription = coordinator.$audioFiles.dropFirst().sink { _ in updates += 1 }
            defer { subscription.cancel() }

            coordinator.beginManagedFileOperation()
            for name in names {
                let pending = try track(name, in: coordinator)
                _ = try await coordinator.commitToDisk(pending.editing(.title, to: "T\(name)"), from: pending)
                try await Task.sleep(nanoseconds: 100_000_000)
                #expect(!hasRescanned(coordinator))
            }
            // 每次写入只更新自己那一条，没有夹带重扫
            #expect(updates == names.count)
            // 停掉目录监听，确保接下来的重扫来自整批结束，而不是监听到的文件变化
            coordinator.metadataCacheService.clearAll()
            coordinator.endManagedFileOperation()
            try await waitForRescan(coordinator)

            #expect(coordinator.audioFiles.filter { $0.processingState == .completed }.count == names.count)
        }
    }
}
