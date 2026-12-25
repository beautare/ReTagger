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

        /// 在顶部搜索框里输入内容
        func search(_ text: String) throws {
            func searchField(in view: NSView) -> NSTextField? {
                if view is NSTableView { return nil }
                if let field = view as? NSTextField, field.isEditable { return field }
                return view.subviews.lazy.compactMap { searchField(in: $0) }.first
            }
            let content = try #require(tableView.window?.contentView)
            try #require(searchField(in: content)).replaceTextAsUser(with: text)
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

    /// 几毫秒内连续更新同一首时，表格最后必须显示最新的内容；以前偶尔会停在中间状态，一直显示“处理中”
    @Test(arguments: [false, true]) func tableShowsTheLastOfSeveralQuickUpdates(searching: Bool) async throws {
        try await withReviewTable(["a.flac", "b.flac"], review: { _ in }) { coordinator, table in
            if searching {
                try table.search("a.flac")
                try await wait { table.controller.files.count == 1 }
            }
            for round in 0..<40 {
                for state in [AudioMetadata.ProcessingState.processing, .awaitingConfirmation, .completed] {
                    coordinator.audioFiles[0].originalTitle = "Title \(round)"
                    coordinator.audioFiles[0].processingState = state
                    await Task.yield()
                }
                try await wait { table.controller.files[0] == coordinator.audioFiles[0] }
            }
        }
    }

    /// 选中的曲目改完后不再符合搜索条件，就从表格里消失并取消选中，免得后面的操作带上看不见的曲目
    @Test func trackThatNoLongerMatchesTheSearchIsDeselected() async throws {
        try await withReviewTable(["a.flac", "b.flac"], review: { $0.originalTitle = "wanted" }) { coordinator, table in
            let controller = table.controller
            try table.search("wanted")
            try await Task.sleep(nanoseconds: 300_000_000)
            for round in 0..<10 {
                table.tableView.selectRowIndexes([0], byExtendingSelection: false)
                try await wait { controller.selection == [coordinator.audioFiles[0].id] }

                for title in ["wanted \(round)", "wanted", "renamed"] {
                    coordinator.audioFiles[0].originalTitle = title
                    await Task.yield()
                }
                try await wait { controller.files == [coordinator.audioFiles[1]] && controller.selection.isEmpty }

                // 重新搜得到时也不会自己恢复选中
                coordinator.audioFiles[0].originalTitle = "wanted"
                try await wait { controller.files == coordinator.audioFiles }
                #expect(controller.selection.isEmpty)
            }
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

    /// 以“.”开头的文件会被 macOS 隐藏，重扫时也会跳过；标题本身仍按建议原样写入
    @Test func titleStartingWithADotDoesNotHideTheFile() async throws {
        let title = "...Baby One More Time"
        let server = try AIServerStub(title: title)
        let backendURL = try await server.start()
        defer { server.stop() }

        try await withReviewTable(["a.flac"], backendURL: backendURL, review: { _ in }) { coordinator, table in
            let controller = table.controller
            let directory = controller.files[0].filePath.deletingLastPathComponent()
            controller.onMenuAction?(.processAI, [controller.files[0].id])
            try await wait { controller.files[0].processingState == .awaitingConfirmation }
            controller.onConfirmAction?(controller.files[0])
            try await wait { controller.files[0].processingState == .completed }

            let rescanned = try await coordinator.loadMetadata(for: directory, includeSubdirectories: true)
            #expect(rescanned.map(\.fileName) == ["_..Baby One More Time - the beatles _ billy preston.flac"])
            #expect(rescanned.map(\.originalTitle) == [title])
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
            controller.onMenuAction?(.applyCorrections, Set(controller.files.map(\.id)))
            if sameDirectory {
                _ = try await conflictSheet(table)
                #expect(controller.files.allSatisfy { $0.processingState == .awaitingConfirmation })
            } else {
                try await wait { controller.files.allSatisfy { $0.processingState == .completed } }
            }
        }
    }

    /// 整批改名里一首要用另一首现在的名字：先写让出名字的那首，不能悄悄加编号
    @Test func batchRenameWaitsForTheNameToBeFree() async throws {
        try await withReviewTable(["01.flac", "02.flac"], review: {
            $0.correctedTitle = "Title \($0.fileName)"
            $0.suggestedFileName = $0.fileName == "01.flac" ? "02.flac" : "03.flac"
            $0.processingState = .awaitingConfirmation
        }) { _, table in
            let controller = table.controller
            let directory = controller.files[0].filePath.deletingLastPathComponent()
            controller.onMenuAction?(.applyCorrections, Set(controller.files.map(\.id)))
            try await wait { controller.files.allSatisfy { $0.processingState == .completed } }
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == ["02.flac", "03.flac"])
        }
    }

    /// 前一首还在写，就确认另一首新名字相同的：后一首整首不写并提示，不能悄悄加编号
    @Test func confirmingTheSameNewNameInARowKeepsTheSecondTrack() async throws {
        try await withReviewTable(["01.flac", "02.flac"], review: {
            $0.correctedTitle = "Intro"
            $0.correctedArtist = "Artist \($0.fileName)"
            $0.suggestedFileName = "Intro.flac"
            $0.processingState = .awaitingConfirmation
        }) { coordinator, table in
            let controller = table.controller
            let (first, second) = (controller.files[0], controller.files[1])
            let directory = first.filePath.deletingLastPathComponent()
            controller.onConfirmAction?(first)
            controller.onConfirmAction?(second)
            try await wait { controller.files.first { $0.id == first.id }?.processingState == .completed }
            try await wait { controller.files.first { $0.id == second.id }?.processingState == .awaitingConfirmation }
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == [second.fileName, "Intro.flac"].sorted())
            #expect(try await onDisk(second, coordinator).originalTitle == "old title")
            #expect(coordinator.errorMessage?.contains("Intro.flac") == true)

            // 再确认一次就进同名处理窗口
            controller.onConfirmAction?(try #require(controller.files.first { $0.id == second.id }))
            _ = try await conflictSheet(table)
        }
    }

    /// 01→02、02→03 之后撤回：原名还被另一首用着时不能动它，两首一起撤回则按先后让出名字
    @Test func undoNeverAddsANumberToTheOldName() async throws {
        try await withReviewTable(["01.flac", "02.flac"], review: {
            $0.correctedTitle = "Title \($0.fileName)"
            $0.suggestedFileName = $0.fileName == "01.flac" ? "02.flac" : "03.flac"
            $0.processingState = .awaitingConfirmation
        }) { coordinator, table in
            let controller = table.controller
            let directory = controller.files[0].filePath.deletingLastPathComponent()
            func names() throws -> [String] {
                try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
            }
            controller.onMenuAction?(.applyCorrections, Set(controller.files.map(\.id)))
            try await wait { controller.files.allSatisfy { $0.processingState == .completed } }

            let last = try #require(controller.files.first { $0.fileName == "03.flac" })
            controller.onUndoAction?(last)
            try await wait { coordinator.errorMessage?.contains("02.flac") == true }
            #expect(try names() == ["02.flac", "03.flac"])
            #expect(try await onDisk(last, coordinator).originalTitle == "Title 02.flac")
            coordinator.clearError()

            controller.onMenuAction?(.undoCorrections, Set(controller.files.map(\.id)))
            try await wait { controller.files.allSatisfy { $0.processingState == .awaitingConfirmation } }
            #expect(try names() == ["01.flac", "02.flac"])
            #expect(coordinator.errorMessage == nil)
            for track in controller.files {
                #expect(track.correctedTitle == "Title \(track.fileName)")
                #expect(try await onDisk(track, coordinator).originalTitle == "old title")
            }
        }
    }

    // MARK: - 同名处理窗口

    /// 占着新名字的文件还不在列表里时，也要显示出来，名字以磁盘上的为准
    @Test func fileOutsideTheListIsShownInTheConflictSheet() async throws {
        try await withReviewTable(["Album/01.flac"], review: {
            $0.suggestedFileName = "Song.flac"
            $0.processingState = .awaitingConfirmation
        }) { _, table in
            let controller = table.controller
            let track = controller.files[0]
            try AudioFixture.copy(to: track.filePath.deletingLastPathComponent().appendingPathComponent("song.flac"))
            controller.onConfirmAction?(track)

            let sheet = try await conflictSheet(table)
            #expect(sheet.actions.count == 2)
            #expect(Set(controller.files.map(\.fileName)) == ["01.flac", "song.flac"])
            #expect(controller.files.first { $0.id == track.id }?.processingState == .awaitingConfirmation)
        }
    }

    @MainActor
    private struct ConflictSheet {
        let window: NSWindow

        /// 点右下角的“应用”
        func apply() {
            let location = NSPoint(x: window.frame.width - 40, y: 28)
            let events = [NSEvent.EventType.leftMouseDown, .leftMouseUp].map {
                NSEvent.mouseEvent(
                    with: $0, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                )!
            }
            NSApp.postEvent(events[1], atStart: false)
            window.sendEvent(events[0])
        }

        private func controls<T: NSControl>(_ type: T.Type) -> [T] {
            func collect(_ view: NSView) -> [T] {
                (view as? T).map { [$0] } ?? view.subviews.flatMap(collect)
            }
            return collect(window.contentView!).sorted {
                $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY
            }
        }

        var names: [NSTextField] { controls(NSTextField.self).filter(\.isEditable) }
        var actions: [NSSegmentedControl] { controls(NSSegmentedControl.self) }

        func type(_ text: String, row: Int) throws {
            try names[row].replaceTextAsUser(with: text)
        }

        func choose(_ segment: Int, row: Int) {
            actions[row].selectedSegment = segment
            actions[row].sendAction(actions[row].action, to: actions[row].target)
        }
    }

    private func conflictSheet(_ table: ReviewTable) async throws -> ConflictSheet {
        try await wait { table.tableView.window?.attachedSheet != nil }
        try await Task.sleep(nanoseconds: 300_000_000)
        return ConflictSheet(window: try #require(table.tableView.window?.attachedSheet))
    }

    /// 不同专辑里的同一首歌可以都保留：一次应用全部写完，然后才关闭窗口
    @Test func conflictSheetWritesEveryTrackBeforeClosing() async throws {
        try await withReviewTable(["Album/01.flac", "Best/07.flac"], checked: ["01.flac": [.title]], review: {
            $0.correctedTitle = "Song"
            $0.suggestedFileName = "Song.flac"
            $0.processingState = .awaitingConfirmation
        }) { coordinator, table in
            let controller = table.controller
            controller.onMenuAction?(.applyCorrections, Set(controller.files.map(\.id)))
            let sheet = try await conflictSheet(table)

            // 没勾选“文件名”建议的曲目，在这里填的名字也要生效；回车只结束输入，不写文件
            let row = try #require(sheet.names.firstIndex { $0.stringValue == "01" })
            try sheet.type("My Song", row: row)
            (sheet.names[row].currentEditor() as? NSTextView)?.insertNewline(nil)
            try await Task.sleep(nanoseconds: 300_000_000)
            #expect(controller.files.allSatisfy { $0.processingState == .awaitingConfirmation })

            sheet.apply()
            try await wait { table.tableView.window?.attachedSheet == nil }
            #expect(controller.files.allSatisfy { $0.processingState == .completed })
            #expect(Set(controller.files.map(\.fileName)) == ["My Song.flac", "Song.flac"])
            for track in controller.files {
                #expect(try await onDisk(track, coordinator).originalTitle == "Song")
            }
        }
    }

    /// 写不进去的留在窗口里，处理好文件后可以直接再点一次
    @Test func failedConflictWriteStaysInTheSheet() async throws {
        try await withReviewTable(["Album/01.flac", "Best/07.flac"], review: {
            $0.correctedTitle = "Song"
            $0.processingState = .awaitingConfirmation
        }) { coordinator, table in
            let controller = table.controller
            let locked = try #require(controller.files.first { $0.fileName == "07.flac" })
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: locked.filePath.path)

            controller.onMenuAction?(.applyCorrections, Set(controller.files.map(\.id)))
            let sheet = try await conflictSheet(table)
            sheet.apply()
            try await wait { controller.files.first { $0.fileName == "01.flac" }?.processingState == .completed }
            try await wait { controller.files.first { $0.id == locked.id }?.processingState == .awaitingConfirmation }
            try await Task.sleep(nanoseconds: 300_000_000)
            #expect(table.tableView.window?.attachedSheet != nil)
            #expect(coordinator.errorMessage == nil)
            #expect(sheet.actions.count == 1) // 写好的那首不能再选

            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.filePath.path)
            sheet.apply()
            try await wait { table.tableView.window?.attachedSheet == nil }
            #expect(controller.files.allSatisfy { $0.processingState == .completed })
        }
    }
}

private extension NSTextField {
    /// 像用户那样点进输入框，用新内容替换原有内容
    func replaceTextAsUser(with text: String) throws {
        window?.makeFirstResponder(self)
        let editor = try #require(currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }
}
