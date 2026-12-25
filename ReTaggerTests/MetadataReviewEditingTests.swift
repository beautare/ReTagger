//
//  MetadataReviewEditingTests.swift
//  ReTaggerTests
//
//  把真实的审查界面挂到窗口里，验证表格编辑、撤回与确认之间的配合
//

import Testing
import AppKit
import SwiftUI
@testable import ReTagger

@MainActor
@Suite(.serialized)
struct MetadataReviewEditingTests {

    @MainActor
    private struct ReviewTable {
        let controller: MetadataTableViewController
        let tableView: NSTableView

        /// 双击单元格后输入内容但不按回车
        func type(_ text: String, inColumn column: MetadataColumn, row: Int) throws {
            let index = tableView.column(withIdentifier: NSUserInterfaceItemIdentifier(column.rawValue))
            let cell = try #require(tableView.view(atColumn: index, row: row, makeIfNecessary: true) as? MetadataTableCellView)
            cell.onEditButtonClicked?(cell)
            try #require(cell.isEditing)
            let field = try #require(cell.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
            field.stringValue = text
        }
    }

    /// 在离屏窗口里显示审查界面。review 用来在显示前给曲目加上 AI 建议，checked 是各曲目（按文件名）已勾选的建议，未列出的默认全选。
    /// bulkAI 为 true 时先弹出工具栏“AI 打标签”对全部曲目的确认框
    private func withReviewTable(
        _ files: [String],
        checked: [String: Set<MetadataField>] = [:],
        backendURL: String = "http://127.0.0.1:9",
        bulkAI: Bool = false,
        review: (inout AudioMetadata) -> Void,
        _ body: (AppCoordinator, ReviewTable) async throws -> Void
    ) async throws {
        try await withAudioWorkspace(files, backendURL: backendURL) { coordinator, workspace in
            coordinator.selectedDirectory = workspace
            for index in coordinator.audioFiles.indices {
                review(&coordinator.audioFiles[index])
            }

            let selections = coordinator.audioFiles.compactMap { track in checked[track.fileName].map { (track.id, $0) } }
            let allTracks = Set(coordinator.audioFiles.map(\.id))
            let view = MetadataReviewView(
                fieldSelections: Dictionary(uniqueKeysWithValues: selections),
                pendingBulkAction: bulkAI ? .init(action: .aiProcess, count: allTracks.count, selection: allTracks) : nil
            )
                .environmentObject(coordinator)
                .environmentObject(coordinator.playbackController)
                .environmentObject(coordinator.playbackController.timelineStore)
                .environmentObject(coordinator.playbackController.spectrumDataStore)
                .environmentObject(coordinator.localizationManager)
                .environmentObject(AppUpdateService())
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1500, height: 900),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view)
            window.orderBack(nil)
            defer { window.close() }

            @MainActor func findTable(in view: NSView) -> NSTableView? {
                if let table = view as? NSTableView, table.delegate is MetadataTableViewController { return table }
                return view.subviews.lazy.compactMap { findTable(in: $0) }.first
            }
            var table: NSTableView?
            try await wait {
                table = findTable(in: window.contentView!)
                return table?.numberOfRows == files.count
            }
            let tableView = try #require(table)
            let controller = try #require(tableView.delegate as? MetadataTableViewController)
            try await body(coordinator, ReviewTable(controller: controller, tableView: tableView))
        }
    }

    private func wait(until condition: () throws -> Bool) async throws {
        for _ in 0..<100 where try !condition() {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(try condition())
    }

    private func onDisk(_ track: AudioMetadata, _ coordinator: AppCoordinator) async throws -> AudioMetadata {
        try await coordinator.metadataService.readMetadata(from: track.filePath)
    }

    @Test func manualEditCanBeUndoneWhileOtherSuggestionsArePending() async throws {
        try await withReviewTable(["a.flac"], review: {
            $0.correctedTitle = "AI Title"
            $0.correctedGenre = "AI Genre"
            $0.processingState = .awaitingConfirmation
        }) { coordinator, table in
            let controller = table.controller
            for title in ["First", "Second"] {
                controller.onEditAction?(controller.files[0], .title, title)
                try await wait {
                    controller.files[0].originalTitle == title && controller.files[0].processingState == .awaitingConfirmation
                }
            }
            #expect(controller.canUndo?(controller.files[0]) == true)

            // 连点两下只撤回一步
            controller.onUndoAction?(controller.files[0])
            controller.onUndoAction?(controller.files[0])
            try await wait { controller.files[0].originalTitle == "First" }
            try await Task.sleep(nanoseconds: 300_000_000)
            #expect(controller.files[0].originalTitle == "First")
            #expect(coordinator.undoRecords[controller.files[0].id]?.count == 1)

            controller.onUndoAction?(controller.files[0])
            try await wait { controller.files[0].originalTitle == "old title" }
            #expect(controller.files[0].correctedTitle == "AI Title")
            #expect(controller.files[0].correctedGenre == "AI Genre")
            #expect(controller.canUndo?(controller.files[0]) == false)
            #expect(try await onDisk(controller.files[0], coordinator).originalTitle == "old title")
        }
    }

    @Test func clearingAnEmptyFieldLeavesTheTrackPending() async throws {
        try await withReviewTable(["a.flac"], review: { $0.originalGenre = nil }) { coordinator, table in
            let controller = table.controller
            controller.onEditAction?(controller.files[0], .genre, "")
            try await Task.sleep(nanoseconds: 300_000_000)

            #expect(controller.files[0].processingState == .pending)
            #expect(coordinator.undoRecords.isEmpty)
        }
    }

    @Test func batchConfirmWritesTheUnfinishedInputFirst() async throws {
        try await withReviewTable(["a.flac", "b.flac"], review: {
            $0.correctedTitle = "AI \($0.fileName)"
            $0.correctedGenre = "AI Genre"
            $0.processingState = .awaitingConfirmation
        }) { coordinator, table in
            let controller = table.controller
            try table.type("User Title", inColumn: .title, row: 0)
            controller.onMenuAction?(.applyCorrections, Set(controller.files.map(\.id)))
            try await wait { controller.files.allSatisfy { $0.processingState == .completed } }

            let edited = try await onDisk(controller.files[0], coordinator)
            #expect(edited.originalTitle == "User Title")
            #expect(edited.originalGenre == "AI Genre")
            #expect(try await onDisk(controller.files[1], coordinator).originalTitle == "AI b.flac")
        }
    }

    @Test func confirmingTheTrackBeingEditedKeepsTheInput() async throws {
        try await withReviewTable(["a.flac"], review: {
            $0.correctedTitle = "AI Title"
            $0.correctedGenre = "AI Genre"
            $0.processingState = .awaitingConfirmation
        }) { coordinator, table in
            let controller = table.controller
            try table.type("User Title", inColumn: .title, row: 0)
            controller.onConfirmAction?(controller.files[0])
            try await wait { controller.files[0].processingState == .completed }

            let edited = try await onDisk(controller.files[0], coordinator)
            #expect(edited.originalTitle == "User Title")
            #expect(edited.originalGenre == "AI Genre")
        }
    }

    /// a、b 都只勾选标题。先确认 a，再确认全选的 c，b 取消勾选的流派不能被带回来写进文件
    @Test(arguments: [false, true]) func confirmingOtherTracksKeepsUncheckedSuggestions(inBatch: Bool) async throws {
        try await withReviewTable(["a.flac", "b.flac", "c.flac"], checked: ["a.flac": [.title], "b.flac": [.title]], review: {
            $0.correctedTitle = "AI \($0.fileName)"
            $0.correctedGenre = "AI Genre"
            $0.processingState = .awaitingConfirmation
        }) { coordinator, table in
            let controller = table.controller
            let (a, b, c) = (controller.files[0].id, controller.files[1].id, controller.files[2].id)
            let steps: [Set<AudioMetadata.ID>] = inBatch ? [[a, c], [b]] : [[a], [c], [b]]
            for step in steps {
                if inBatch {
                    controller.onMenuAction?(.applyCorrections, step)
                } else {
                    controller.onConfirmAction?(try #require(controller.files.first { step.contains($0.id) }))
                }
                try await wait {
                    controller.files.allSatisfy { !step.contains($0.id) || $0.processingState == .completed }
                }
            }

            let unchecked = try await onDisk(controller.files[1], coordinator)
            #expect(unchecked.originalTitle == "AI b.flac")
            #expect(unchecked.originalGenre == "Rock")
            #expect(try await onDisk(controller.files[2], coordinator).originalGenre == "AI Genre")
        }
    }

    /// a 全部取消勾选，b 只勾标题。c 跑完 AI 后，a、b 取消的建议不能被带回来写进文件
    @Test func runningAIOnAnotherTrackKeepsUncheckedSuggestions() async throws {
        let server = try AIServerStub()
        let backendURL = try await server.start()
        defer { server.stop() }

        try await withReviewTable(["a.flac", "b.flac", "c.flac"], checked: ["a.flac": [], "b.flac": [.title]], backendURL: backendURL, review: {
            guard $0.fileName != "c.flac" else { return }
            $0.correctedTitle = "AI \($0.fileName)"
            $0.correctedGenre = "AI Genre"
            $0.processingState = .awaitingConfirmation
        }) { coordinator, table in
            let controller = table.controller
            controller.onMenuAction?(.processAI, [controller.files[2].id])
            try await wait { controller.files[2].processingState == .awaitingConfirmation }
            #expect(controller.files[2].correctedGenre == AIServerStub.genre)

            controller.onMenuAction?(.applyCorrections, Set(controller.files.map(\.id)))
            try await wait { controller.files.dropFirst().allSatisfy { $0.processingState == .completed } }

            let untouched = try await onDisk(controller.files[0], coordinator)
            #expect(controller.files[0].processingState == .awaitingConfirmation)
            #expect(untouched.originalTitle == "old title")
            #expect(untouched.originalGenre == "Rock")
            let titleOnly = try await onDisk(controller.files[1], coordinator)
            #expect(titleOnly.originalTitle == "AI b.flac")
            #expect(titleOnly.originalGenre == "Rock")
            #expect(try await onDisk(controller.files[2], coordinator).originalGenre == AIServerStub.genre)
        }
    }

    /// 选中的全是待确认曲目时重新生成建议；和未处理的曲目混选时跳过它们，不多扣点数
    @Test func retryingAIReplacesPendingSuggestions() async throws {
        let server = try AIServerStub()
        let backendURL = try await server.start()
        defer { server.stop() }

        try await withReviewTable(["a.flac", "b.flac"], checked: ["a.flac": [.title]], backendURL: backendURL, review: {
            guard $0.fileName == "a.flac" else { return }
            $0.correctedTitle = "AI Title"
            $0.correctedGenre = "AI Genre"
            $0.processingState = .awaitingConfirmation
        }) { coordinator, table in
            let controller = table.controller
            controller.onMenuAction?(.processAI, Set(controller.files.map(\.id)))
            try await wait { controller.files[1].processingState == .awaitingConfirmation }
            #expect(controller.files[0].correctedTitle == "AI Title")

            controller.onMenuAction?(.processAI, [controller.files[0].id])
            try await wait { controller.files[0].correctedTitle == AIServerStub.title }
            #expect(controller.files[0].processingState == .awaitingConfirmation)

            // 之前取消勾选的流派仍然不写。替身给 b 的标题相同，先放弃它，免得被当成同名冲突
            controller.onDiscardAction?(controller.files[1])
            controller.onConfirmAction?(controller.files[0])
            try await wait { controller.files[0].processingState == .completed }
            let onDisk = try await onDisk(controller.files[0], coordinator)
            #expect(onDisk.originalTitle == AIServerStub.title)
            #expect(onDisk.originalGenre == "Rock")
        }
    }

    @Test func failedRetryKeepsSuggestionsAndSelection() async throws {
        let server = try AIServerStub(failing: ["a.flac"])
        let backendURL = try await server.start()
        defer { server.stop() }

        try await withReviewTable(["a.flac"], checked: ["a.flac": [.title]], backendURL: backendURL, review: {
            $0.correctedTitle = "AI Title"
            $0.correctedGenre = "AI Genre"
            $0.processingState = .awaitingConfirmation
        }) { coordinator, table in
            let controller = table.controller
            controller.onMenuAction?(.processAI, [controller.files[0].id])
            // 提示先出现，表格要到下一次界面刷新才更新
            try await wait {
                coordinator.errorMessage?.contains(AIServerStub.failure) == true
                    && controller.files[0].processingState == .awaitingConfirmation
            }
            #expect(controller.files[0].correctedTitle == "AI Title")

            controller.onConfirmAction?(controller.files[0])
            try await wait { controller.files[0].processingState == .completed }
            let onDisk = try await onDisk(controller.files[0], coordinator)
            #expect(onDisk.originalTitle == "AI Title")
            #expect(onDisk.originalGenre == "Rock")
        }
    }

    private func confirmBulkAI(_ table: ReviewTable) async throws {
        try await wait { table.tableView.window?.attachedSheet != nil }
        let sheet = try #require(table.tableView.window?.attachedSheet)
        sheet.defaultButtonCell?.performClick(nil)
    }

    /// 工具栏批量重新生成建议：a 失败时保留原来的建议和勾选，b 换成新建议
    @Test func failedBulkAIKeepsSuggestionsAndSelection() async throws {
        let server = try AIServerStub(failing: ["a.flac"])
        let backendURL = try await server.start()
        defer { server.stop() }

        try await withReviewTable(["a.flac", "b.flac"], checked: ["a.flac": [.title]], backendURL: backendURL, bulkAI: true, review: {
            $0.correctedTitle = "AI \($0.fileName)"
            $0.correctedGenre = "AI Genre"
            $0.processingState = .awaitingConfirmation
        }) { coordinator, table in
            let controller = table.controller
            try await confirmBulkAI(table)
            try await wait { controller.files[1].correctedTitle == AIServerStub.title && coordinator.aiTaggingRun == nil }

            #expect(controller.files[0].processingState == .awaitingConfirmation)
            #expect(controller.files[0].correctedTitle == "AI a.flac")
            #expect(coordinator.errorMessage?.contains(AIServerStub.failure) == true)

            controller.onConfirmAction?(controller.files[0])
            try await wait { controller.files[0].processingState == .completed }
            let onDisk = try await onDisk(controller.files[0], coordinator)
            #expect(onDisk.originalTitle == "AI a.flac")
            #expect(onDisk.originalGenre == "Rock")
        }
    }

    /// 工具栏和右键菜单一样：混有未处理的曲目时，已有建议的不再送去 AI，免得重复扣点
    @Test func bulkAISkipsTracksAwaitingConfirmation() async throws {
        let server = try AIServerStub(failing: ["c.flac"])
        let backendURL = try await server.start()
        defer { server.stop() }

        try await withReviewTable(["a.flac", "b.flac", "c.flac"], backendURL: backendURL, bulkAI: true, review: {
            guard $0.fileName == "a.flac" else { return }
            $0.correctedTitle = "AI Title"
            $0.processingState = .awaitingConfirmation
        }) { coordinator, table in
            let controller = table.controller
            try await confirmBulkAI(table)
            try await wait { controller.files[1].processingState == .awaitingConfirmation }

            #expect(server.requests == [["b.flac", "c.flac"]])
            #expect(controller.files[0].correctedTitle == "AI Title")
            #expect(controller.files[2].processingState == .failed)
        }
    }

    /// 25 首分两批，第二批点数不足：第一批的建议保留，其余恢复成未处理，并说明完成了多少
    @Test func laterBatchFailureKeepsEarlierResults() async throws {
        let server = try AIServerStub(failingRequests: [2: 402])
        let backendURL = try await server.start()
        defer { server.stop() }

        let files = (1...25).map { String(format: "%02d.flac", $0) }
        try await withReviewTable(files, backendURL: backendURL, review: { _ in }) { coordinator, table in
            let controller = table.controller
            controller.onMenuAction?(.processAI, Set(controller.files.map(\.id)))
            try await wait { coordinator.errorMessage != nil && !controller.files.contains { $0.processingState == .processing } }

            #expect(server.requests == [Array(files.prefix(20)), Array(files.suffix(5))])
            #expect(controller.files.map(\.processingState) == files.indices.map { $0 < 20 ? .awaitingConfirmation : .pending })
            #expect(coordinator.errorMessage?.contains("20/25") == true)
            #expect(coordinator.errorMessage?.contains(coordinator.localizationManager.string("error.ai.insufficient_credits")) == true)
        }
    }

    /// 批量写入时文件不可写：建议和勾选都保留，文件恢复可写后能直接再确认，不用重新跑 AI
    @Test func failedBatchWriteCanBeConfirmedAgain() async throws {
        try await withReviewTable(["a.flac", "b.flac"], checked: ["a.flac": [.title]], review: {
            $0.correctedTitle = "AI \($0.fileName)"
            $0.correctedGenre = "AI Genre"
            $0.processingState = .awaitingConfirmation
        }) { coordinator, table in
            let controller = table.controller
            let path = controller.files[0].filePath.path
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: path)

            controller.onMenuAction?(.applyCorrections, Set(controller.files.map(\.id)))
            try await wait { coordinator.errorMessage != nil && controller.files[1].processingState == .completed }
            try await wait { controller.files[0].processingState == .awaitingConfirmation }
            #expect(controller.files[0].correctedTitle == "AI a.flac")
            #expect(try await onDisk(controller.files[0], coordinator).originalTitle == "old title")

            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
            controller.onConfirmAction?(controller.files[0])
            try await wait { controller.files[0].processingState == .completed }
            let onDisk = try await onDisk(controller.files[0], coordinator)
            #expect(onDisk.originalTitle == "AI a.flac")
            #expect(onDisk.originalGenre == "Rock")
        }
    }

    /// 不同专辑目录里的同名文件可以一起确认；同一目录里会互相覆盖的仍然拦下
    @Test(arguments: [false, true]) func onlySameDirectoryNamesConflict(sameDirectory: Bool) async throws {
        let files = sameDirectory ? ["Album/01.flac", "Album/02.flac"] : ["Album A/01.flac", "Album B/01.flac"]
        try await withReviewTable(files, review: {
            $0.correctedTitle = "AI \($0.filePath.path)"
            $0.suggestedFileName = "01.flac"
            $0.processingState = .awaitingConfirmation
        }) { coordinator, table in
            let controller = table.controller
            let windows = Set(NSApp.windows)
            defer { NSApp.windows.filter { !windows.contains($0) }.forEach { $0.close() } }

            controller.onMenuAction?(.applyCorrections, Set(controller.files.map(\.id)))
            if sameDirectory {
                try await Task.sleep(nanoseconds: 500_000_000)
                #expect(controller.files.allSatisfy { $0.processingState == .awaitingConfirmation })
            } else {
                try await wait { controller.files.allSatisfy { $0.processingState == .completed } }
            }
        }
    }
}
