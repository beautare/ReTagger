//
//  MetadataReviewView+Processing.swift
//  ReTagger
//
//  与 AI 写入、撤回及字段选择相关的业务逻辑
//

import SwiftUI
import OSLog

extension MetadataReviewView {
    // MARK: - 批量/单条确认与撤回

    func canApplyCorrections(selection: Set<AudioMetadata.ID>) -> Bool {
        resolveSelection(selection).contains { metadata in
            guard metadata.processingState == .awaitingConfirmation else { return false }
            return !MetadataField.relevantFields(for: metadata).isEmpty &&
                !pendingConfirmations.contains(metadata.id)
        }
    }

    func undoSelection(selection: Set<AudioMetadata.ID>) {
        let targets = resolveSelection(selection).filter { canUndo($0) }
        guard !targets.isEmpty else {
            coordinator.setError(
                localizationManager.string("error.undo.selection_required")
            )
            return
        }
        undoTracks(targets)
    }

    /// 先提交表格里正在输入的内容并等它写完，再确认所选曲目；否则确认会锁定曲目，刚输入的内容随之丢失。
    /// 输入没能写入，或写完后所选曲目已没有待确认的建议时，不再继续
    @MainActor
    func confirmAfterInlineEdit(selection: Set<AudioMetadata.ID>, _ confirm: @escaping @MainActor () -> Void) {
        guard let write = inlineEditSession.finishEditing() else {
            confirm()
            return
        }
        Task {
            guard await write.value, canApplyCorrections(selection: selection) else { return }
            confirm()
        }
    }

    @MainActor
    func confirmTrack(_ metadata: AudioMetadata) {
        confirmAfterInlineEdit(selection: [metadata.id]) {
            // 等待期间曲目可能已更新，按最新状态确认
            guard let current = currentFiles.first(where: { $0.id == metadata.id }) else { return }
            startConfirming(current)
        }
    }

    @MainActor
    private func startConfirming(_ metadata: AudioMetadata) {
        guard metadata.processingState == .awaitingConfirmation else {
            coordinator.setError(
                localizationManager.string("error.confirmation.not_needed")
            )
            return
        }

        guard !MetadataField.relevantFields(for: metadata).isEmpty else {
            coordinator.setError(
                localizationManager.string("error.confirmation.no_fields")
            )
            return
        }

        let selectedFields = selectedFields(of: metadata)

        guard !selectedFields.isEmpty else {
            coordinator.setError(
                localizationManager.string("error.confirmation.field_selection_required")
            )
            return
        }

        let detection = detectConflicts(writing: [metadata.id])
        guard detection.plan.groups.isEmpty else {
            presentConflicts(detection.plan)
            return
        }

        pendingConfirmations.insert(metadata.id)
        updateProcessingState(metadataID: metadata.id, to: .processing)

        Task {
            // Ensure backup access
            if await !coordinator.ensureBackupDirectoryAccess() {
                await MainActor.run {
                    pendingConfirmations.remove(metadata.id)
                    updateProcessingState(metadataID: metadata.id, to: .awaitingConfirmation)
                    isShowingBackupAccessDeniedAlert = true
                }
                return
            }

            do {
                let updatedMetadata = try await applyMetadataToDisk(
                    metadata,
                    applying: selectedFields
                )
                await MainActor.run {
                    pendingConfirmations.remove(metadata.id)
                    commitUpdatedMetadata(updatedMetadata)
                    tableSelection = [updatedMetadata.id]
                }
            } catch {
                await MainActor.run {
                    pendingConfirmations.remove(metadata.id)
                    updateProcessingState(metadataID: metadata.id, to: .awaitingConfirmation)
                    let message: String
                    if let retaggerError = error as? ReTaggerError {
                        message = ErrorPresenter.present(retaggerError, localization: localizationManager).message
                    } else {
                        message = localizationManager.string(
                            "error.write.failed_generic",
                            arguments: error.localizedDescription
                        )
                    }
                    coordinator.setError(message)
                }
            }
        }
    }

    private func selectedFields(of metadata: AudioMetadata) -> Set<MetadataField> {
        MetadataField.selectedFields(of: metadata, selection: fieldSelections[metadata.id])
    }

    /// 依次写入多首曲目，一首失败不影响其他。失败的退回原来的状态，建议和勾选都还在，处理好文件后可以直接再确认
    @MainActor
    private func writeTracks(
        _ tracks: [AudioMetadata],
        applying fields: (AudioMetadata) -> Set<MetadataField>,
        onEach: (_ track: AudioMetadata, _ error: Error?) -> Void
    ) async {
        // 整批算作一次托管操作，全部写完才重扫一次工作区，而不是每写一首就重扫
        coordinator.beginManagedFileOperation()
        defer { coordinator.endManagedFileOperation() }

        for track in tracks {
            let selectedFields = fields(track)
            pendingConfirmations.insert(track.id)
            updateProcessingState(metadataID: track.id, to: .processing)
            do {
                commitUpdatedMetadata(try await applyMetadataToDisk(track, applying: selectedFields))
                pendingConfirmations.remove(track.id)
                onEach(track, nil)
            } catch {
                pendingConfirmations.remove(track.id)
                updateProcessingState(metadataID: track.id, to: track.processingState)
                Logger.ai.error("写入失败: \(error.localizedDescription, privacy: .public)")
                onEach(track, error)
            }
        }
    }

    func undoTrack(_ metadata: AudioMetadata) {
        guard coordinator.undoRecords[metadata.id] != nil else {
            coordinator.setError(
                localizationManager.string("error.undo.no_record")
            )
            return
        }

        // 连续点击只撤回一步
        guard canUndo(metadata) else { return }
        undoTracks([metadata])
    }

    /// 依次撤回多首曲目，一首失败不影响其他
    private func undoTracks(_ tracks: [AudioMetadata]) {
        // 整批确认按开始时的快照写入，其间撤回待确认的曲目会被它覆盖
        let targets = tracks.filter { !(isApplyingCorrections && $0.processingState == .awaitingConfirmation) }
        guard !targets.isEmpty else { return }
        pendingUndoRequests.formUnion(targets.map(\.id))

        // 一起改过名的几首，原名可能正被另一首用着：让出名字的先撤回
        let targetsByID = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0) })
        let order = RenamePlan(targets.map { track in
            RenamePlan.Move(
                id: track.id,
                from: track.filePath,
                to: coordinator.undoRecords[track.id]?.last?.originalState.filePath ?? track.filePath
            )
        }).order

        Task { @MainActor in
            // 整批算作一次托管操作，全部撤回后只重扫一次
            coordinator.beginManagedFileOperation()
            defer { coordinator.endManagedFileOperation() }

            var failures: [String] = []
            for metadata in order.compactMap({ targetsByID[$0] }) {
                do {
                    let restoredMetadata = try await coordinator.undoAppliedMetadata(for: metadata.id)
                    // 撤回后重新出现的建议默认勾选，其余建议保持用户的选择
                    let reappearedFields = Set(MetadataField.relevantFields(for: restoredMetadata))
                        .subtracting(MetadataField.relevantFields(for: metadata))
                    fieldSelections[metadata.id]?.formUnion(reappearedFields)
                    commitUpdatedMetadata(restoredMetadata)
                    tableSelection = [restoredMetadata.id]
                } catch {
                    failures.append(describeWriteFailure(for: metadata, error: error))
                }
                pendingUndoRequests.remove(metadata.id)
            }
            if !failures.isEmpty {
                coordinator.setError(
                    localizationManager.string("error.undo.failed", arguments: failures.joined(separator: "；"))
                )
            }
        }
    }

    @MainActor
    func discardTrack(_ metadata: AudioMetadata) {
        guard metadata.processingState == .awaitingConfirmation else { return }
        
        var updated = metadata
        updated.clearCorrections()
        
        commitUpdatedMetadata(updated)
        fieldSelections.removeValue(forKey: metadata.id)
    }
    
    func discardSelection(selection: Set<AudioMetadata.ID>) {
        let targets = resolveSelection(selection).filter { $0.processingState == .awaitingConfirmation }
        guard !targets.isEmpty else { return }
        
        Task { @MainActor in
            for metadata in targets {
                discardTrack(metadata)
            }
        }
    }

    func confirmableTargets(for selection: Set<AudioMetadata.ID>) -> [AudioMetadata] {
        resolveSelection(selection).filter { metadata in
            metadata.processingState == .awaitingConfirmation &&
                !MetadataField.relevantFields(for: metadata).isEmpty &&
                !pendingConfirmations.contains(metadata.id)
        }
    }

    func applyCorrections(selection: Set<AudioMetadata.ID>) {
        confirmAfterInlineEdit(selection: selection) {
            startApplyingCorrections(selection: selection)
        }
    }

    private func startApplyingCorrections(selection: Set<AudioMetadata.ID>) {
        let targets = confirmableTargets(for: selection)

        guard !targets.isEmpty else {
            coordinator.setError(
                localizationManager.string("error.confirmation.selection_required")
            )
            return
        }

        // 同名的曲目交给处理窗口，其余的继续这次批量写入
        let detection = detectConflicts(writing: Set(targets.map(\.id)))
        let targetsByID = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0) })
        let writeTargets = detection.writeOrder
            .filter { detection.plan.entries[$0] == nil }
            .compactMap { targetsByID[$0] }
        if !detection.plan.groups.isEmpty {
            presentConflicts(detection.plan)
        }
        guard !writeTargets.isEmpty else { return }

        isApplyingCorrections = true
        applyProgress = 0.0

        Task {
            // Ensure backup access
            if await !coordinator.ensureBackupDirectoryAccess() {
                await MainActor.run {
                    isApplyingCorrections = false
                    applyProgress = 0.0
                    isShowingBackupAccessDeniedAlert = true
                }
                return
            }

            var finishedCount = 0
            var failures: [(AudioMetadata, Error)] = []
            await writeTracks(writeTargets, applying: selectedFields) { metadata, error in
                finishedCount += 1
                applyProgress = Double(finishedCount) / Double(writeTargets.count)
                if let error { failures.append((metadata, error)) }
            }

            await MainActor.run {
                isApplyingCorrections = false
                applyProgress = 0.0

                if !failures.isEmpty {
                    let message = failures
                        .map { describeWriteFailure(for: $0.0, error: $0.1) }
                        .joined(separator: "；")
                    coordinator.setError(
                        localizationManager.string("error.batch.partial_write_failure", arguments: message)
                    )
                } else {
                    Logger.ai.info("成功确认 \(finishedCount) 个文件的 AI 修正")
                }
            }
        }
    }

    func canConfirm(_ metadata: AudioMetadata) -> Bool {
        guard metadata.processingState == .awaitingConfirmation else { return false }
        guard !pendingConfirmations.contains(metadata.id),
              !pendingUndoRequests.contains(metadata.id),
              !isApplyingCorrections,
              !isProcessing else { return false }
        let fields = MetadataField.relevantFields(for: metadata)
        guard !fields.isEmpty else { return false }
        let selections = fieldSelections[metadata.id] ?? Set(fields)
        return !selections.isEmpty
    }

    /// 手动编辑后可能还有 AI 建议等待确认，所以只看有没有带备份的写入记录，不要求曲目已完成
    func canUndo(_ metadata: AudioMetadata) -> Bool {
        guard metadata.processingState != .processing,
              coordinator.undoRecords[metadata.id]?.last?.backupURL != nil else { return false }

        return !pendingUndoRequests.contains(metadata.id) &&
            !pendingConfirmations.contains(metadata.id)
    }

    @MainActor
    func applyMetadataToDisk(
        _ metadata: AudioMetadata,
        applying fields: Set<MetadataField>
    ) async throws -> AudioMetadata {
        guard !fields.isEmpty else {
            throw ReTaggerError.fileSystemError("未选择写入字段")
        }
        return try await coordinator.commitToDisk(
            metadata.confirming(fields),
            renamingTo: fields.contains(.fileName) ? metadata.suggestedFileName : nil,
            from: metadata
        )
    }

    @MainActor
    func updateProcessingState(
        metadataID: AudioMetadata.ID,
        to state: AudioMetadata.ProcessingState
    ) {
        if let index = currentFiles.firstIndex(where: { $0.id == metadataID }) {
            currentFiles[index].processingState = state
        }
        if let index = coordinator.audioFiles.firstIndex(where: { $0.id == metadataID }) {
            coordinator.audioFiles[index].processingState = state
        }
    }

    @MainActor
    func commitUpdatedMetadata(_ metadata: AudioMetadata) {
        if let index = currentFiles.firstIndex(where: { $0.id == metadata.id }) {
            currentFiles[index] = metadata
        }
        if let index = coordinator.audioFiles.firstIndex(where: { $0.id == metadata.id }) {
            coordinator.audioFiles[index] = metadata
        }
        // 只同步这一首的勾选，不影响其他曲目
        fieldSelections[metadata.id] = MetadataField.selection(fieldSelections[metadata.id], afterUpdating: metadata)
        if metadata.processingState == .awaitingConfirmation, fieldSelections[metadata.id] == nil {
            updateProcessingState(metadataID: metadata.id, to: .completed)
        }
    }

    // MARK: - AI 处理与字段选择

    /// 实际要送去 AI 的曲目。混合选择时跳过待确认的，避免为已有建议的曲目重复扣点；
    /// 选中的全是待确认曲目，则是要为它们重新生成建议
    func aiTargets(in files: [AudioMetadata]) -> [AudioMetadata] {
        let candidates = files.filter { $0.processingState != .processing }
        let unreviewed = candidates.filter { $0.processingState != .awaitingConfirmation }
        return unreviewed.isEmpty ? candidates : unreviewed
    }

    /// AI 打标签的唯一入口，工具栏、右键菜单和详情面板共用
    func processWithAI(selection: Set<AudioMetadata.ID>) {
        // 右键菜单在处理期间仍可点，重复触发直接忽略
        guard !isProcessing else {
            Logger.ai.warning("已有 AI 打标签任务进行中，忽略重复触发")
            return
        }
        let targets = aiTargets(in: resolveSelection(selection))
        guard !targets.isEmpty else { return }

        // 点数前置检查
        let requiredCredits = targets.count
        let (isQuotaAvailable, currentBalance) = checkQuotaAvailability(requiredCount: requiredCredits)
        if !isQuotaAvailable, let balance = currentBalance {
            let userStatus = coordinator.authService.isAuthenticated
                ? localizationManager.string("account.status.authenticated")
                : localizationManager.string("account.status.guest")
            coordinator.setError(
                localizationManager.string(
                    "error.insufficient_credits",
                    arguments: requiredCredits, userStatus, balance
                )
            )
            return
        }

        // 记录原始状态，没有得到结果的曲目按它恢复
        let previousStates = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0.processingState) })
        updateTracks { track in
            if previousStates[track.id] != nil { track.processingState = .processing }
        }

        // 提示留到最后一起弹：处理途中弹窗会挡住进度和停止按钮
        var processedCount = 0
        var retryFailure: String?
        var batchError: Error?

        coordinator.startAITagging(targets.map(\.id)) { batch, result in
            switch result {
            case .success(let tracks):
                processedCount += tracks.count
                retryFailure = applyAIResults(tracks, previousStates: previousStates) ?? retryFailure
            case .failure(let error):
                batchError = error
                restoreProcessingStates(previousStates.filter { batch.contains($0.key) })
            }
        } onFinish: {
            restoreProcessingStates(previousStates)
            applySortOrder(sortOrder)
            // 滚动到第一首等待确认的曲目
            if let firstProcessed = currentFiles.first(where: {
                previousStates[$0.id] != nil && $0.processingState == .awaitingConfirmation
            }) {
                pendingScrollTarget = firstProcessed.id
            }
            Logger.ai.info("AI 打标签结束：\(processedCount, privacy: .public)/\(targets.count, privacy: .public) 条")

            if let batchError {
                let feedback = humanizedAIError(batchError)
                Logger.ai.error("\(feedback.logMessage, privacy: .public)")
                coordinator.setError(
                    processedCount == 0
                        ? feedback.userMessage
                        : localizationManager.string(
                            "error.ai.partial",
                            arguments: processedCount, targets.count, feedback.userMessage
                        )
                )
            } else if let retryFailure {
                coordinator.setError(localizationManager.string("error.ai.processing_failed", arguments: retryFailure))
            }
        }
    }

    /// 把一批 AI 结果并入列表并同步勾选。
    /// 待确认的曲目重试失败时，保留原来的建议和勾选，返回失败原因
    @MainActor
    private func applyAIResults(
        _ results: [AudioMetadata],
        previousStates: [AudioMetadata.ID: AudioMetadata.ProcessingState]
    ) -> String? {
        let failedRetries = results.filter {
            $0.processingState == .failed && previousStates[$0.id] == .awaitingConfirmation
        }
        let retained = Set(failedRetries.map(\.id))
        let updates = Dictionary(uniqueKeysWithValues: results.filter { !retained.contains($0.id) }.map { ($0.id, $0) })

        updateTracks { track in
            if let update = updates[track.id] {
                track = update
            } else if retained.contains(track.id) {
                track.processingState = .awaitingConfirmation
            }
        }
        synchronizeFieldSelectionsWithFiles(reprocessed: Set(updates.keys))
        return failedRetries.last.map { $0.error ?? "" }
    }

    /// 改完再整体赋值，大曲库里逐首赋值会反复刷新整个列表。两份列表顺序可能不同，所以各改各的
    @MainActor
    private func updateTracks(_ change: (inout AudioMetadata) -> Void) {
        func updating(_ files: [AudioMetadata]) -> [AudioMetadata] {
            files.map { file in
                var file = file
                change(&file)
                return file
            }
        }
        currentFiles = updating(currentFiles)
        coordinator.audioFiles = updating(coordinator.audioFiles)
    }

    func applySortOrder(_ order: [KeyPathComparator<AudioMetadata>]) {
        guard !order.isEmpty else { return }
        // 以协调器的列表为准：处理途中切到别的页面再回来，旧界面手里的列表可能已经过期
        let sorted = coordinator.audioFiles.sorted(using: order)
        currentFiles = sorted
        coordinator.audioFiles = sorted

        // 顺序播放模式下仅重排当前播放队列中的歌曲
        reorderActivePlaybackQueue()
    }

    /// 将当前排序偏好持久化到设置中
    func persistSortPreference(_ order: [KeyPathComparator<AudioMetadata>]) {
        guard let first = order.first else { return }
        let ascending = first.order == .forward

        // keyPath → MetadataColumn 反向映射
        let mapping: [PartialKeyPath<AudioMetadata>: MetadataColumn] = [
            \AudioMetadata.sortableFileName: .fileName,
            \AudioMetadata.sortableOriginalTitle: .title,
            \AudioMetadata.sortableOriginalArtist: .artist,
            \AudioMetadata.sortableOriginalAlbum: .album,
            \AudioMetadata.sortableOriginalGenre: .genre,
            \AudioMetadata.sortableOriginalYear: .year,
            \AudioMetadata.sortableDuration: .duration,
            \AudioMetadata.sortableFileSize: .fileSize,
            \AudioMetadata.sortableBitrate: .bitrate,
            \AudioMetadata.sortableSampleRate: .sampleRate,
            \AudioMetadata.sortableFormat: .format,
            \AudioMetadata.sortableCreationDate: .creationDate,
            \AudioMetadata.sortableModificationDate: .modificationDate,
            \AudioMetadata.processingStateSortRank: .status,
        ]

        if let column = mapping[first.keyPath] {
            coordinator.settings.tableSortPreference = SortPreference(
                column: column,
                ascending: ascending
            )
            coordinator.settings.save()
        }
    }

    /// 根据列名和排序方向构造对应的 KeyPathComparator
    func sortComparator(for column: MetadataColumn, ascending: Bool) -> KeyPathComparator<AudioMetadata>? {
        let order: SortOrder = ascending ? .forward : .reverse
        switch column {
        case .fileName:
            return KeyPathComparator(\AudioMetadata.sortableFileName, order: order)
        case .title:
            return KeyPathComparator(\AudioMetadata.sortableOriginalTitle, order: order)
        case .artist:
            return KeyPathComparator(\AudioMetadata.sortableOriginalArtist, order: order)
        case .album:
            return KeyPathComparator(\AudioMetadata.sortableOriginalAlbum, order: order)
        case .genre:
            return KeyPathComparator(\AudioMetadata.sortableOriginalGenre, order: order)
        case .year:
            return KeyPathComparator(\AudioMetadata.sortableOriginalYear, order: order)
        case .duration:
            return KeyPathComparator(\AudioMetadata.sortableDuration, order: order)
        case .fileSize:
            return KeyPathComparator(\AudioMetadata.sortableFileSize, order: order)
        case .bitrate:
            return KeyPathComparator(\AudioMetadata.sortableBitrate, order: order)
        case .sampleRate:
            return KeyPathComparator(\AudioMetadata.sortableSampleRate, order: order)
        case .format:
            return KeyPathComparator(\AudioMetadata.sortableFormat, order: order)
        case .creationDate:
            return KeyPathComparator(\AudioMetadata.sortableCreationDate, order: order)
        case .modificationDate:
            return KeyPathComparator(\AudioMetadata.sortableModificationDate, order: order)
        case .status:
            return KeyPathComparator(\AudioMetadata.processingStateSortRank, order: order)
        }
    }

    /// 将错误转化为更友好的提示，并返回详尽日志信息
    func humanizedAIError(_ error: Error) -> (userMessage: String, logMessage: String) {
        let raw = error.localizedDescription

        // Helper to extract apiError from ReTaggerError
        func extractApiError(_ err: Error) -> (Int, String)? {
            if let reError = err as? ReTaggerError {
                if case .apiError(let code, let msg) = reError { return (code, msg) }
            }
            return nil
        }
        
        if let (code, message) = extractApiError(error) {
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if code == 402 {
                return (localizationManager.string("error.ai.insufficient_credits"), "API 402 点数不足：\(trimmed)")
            } else if code == 429 {
                let isAuthenticated = coordinator.authService.isAuthenticated
                if isAuthenticated {
                    return (
                        localizationManager.string("error.ai.rate_limit.authenticated"),
                        "API 429（已登录）：\(trimmed)"
                    )
                } else {
                    return (
                        localizationManager.string("error.ai.rate_limit.guest"),
                        "API 429（游客）：\(trimmed)"
                    )
                }
            } else if (400...499).contains(code) {
                let isJSON = trimmed.hasPrefix("{") || trimmed.hasPrefix("[")
                let displayMsg = isJSON ? localizationManager.string("error.ai.invalid_request_payload") : trimmed
                return (
                    localizationManager.string("error.ai.client_error", arguments: code, displayMsg),
                    "API \(code) 客户端错误：\(trimmed)"
                )
            } else if (500...599).contains(code) {
                let isJSON = trimmed.hasPrefix("{") || trimmed.hasPrefix("[")
                let displayMsg = isJSON ? localizationManager.string("error.ai.service_overloaded") : trimmed
                return (
                    localizationManager.string("error.ai.server_error", arguments: code, displayMsg),
                    "API \(code) 服务端错误：\(trimmed)"
                )
            }
            return (
                localizationManager.string("error.ai.unknown_code", arguments: code, trimmed),
                "API 异常 \(code)：\(trimmed)"
            )
        }

        // Handle specific aiProcessingFailed if any
        if let reError = error as? ReTaggerError, case .aiProcessingFailed(let msg) = reError {
            return (
                localizationManager.string("error.ai.processing_failed", arguments: msg),
                "AI 处理失败：\(msg)"
            )
        }

        return (
            localizationManager.string("error.ai.generic_exception", arguments: raw),
            "AI 处理异常：\(raw)"
        )
    }

    /// 把还停在处理中的曲目恢复成原来的状态，已经得到结果的不动
    @MainActor
    private func restoreProcessingStates(_ states: [AudioMetadata.ID: AudioMetadata.ProcessingState]) {
        updateTracks { track in
            if track.processingState == .processing, let original = states[track.id] {
                track.processingState = original
            }
        }
    }

    /// 按曲目的最新状态同步勾选，取消勾选的建议保持取消。
    /// reprocessed 是刚重新跑过 AI 的曲目：建议已经换新，若一条都没勾上就恢复默认全选
    @MainActor
    func synchronizeFieldSelectionsWithFiles(reprocessed: Set<AudioMetadata.ID> = []) {
        var updatedSelections: [AudioMetadata.ID: Set<MetadataField>] = [:]

        for metadata in currentFiles {
            var selection = MetadataField.selection(fieldSelections[metadata.id], afterUpdating: metadata)
            if selection?.isEmpty == true, reprocessed.contains(metadata.id) {
                selection = MetadataField.selection(nil, afterUpdating: metadata)
            }
            updatedSelections[metadata.id] = selection
            if metadata.processingState == .awaitingConfirmation, selection == nil {
                updateProcessingState(metadataID: metadata.id, to: .completed)
            }
        }

        fieldSelections = updatedSelections
    }

    // MARK: - 同名冲突检测与解决

    private func detectConflicts(writing targets: Set<AudioMetadata.ID>) -> ConflictPlan.Detection {
        let detection = ConflictPlan.detect(writing: targets, among: currentFiles, selections: fieldSelections)
        guard !detection.untrackedFiles.isEmpty else { return detection }
        // 先把占着名字的文件加进列表，用户才看得到是和谁撞名
        trackDiscoveredFiles(at: detection.untrackedFiles)
        return ConflictPlan.detect(writing: targets, among: currentFiles, selections: fieldSelections)
    }

    private func presentConflicts(_ plan: ConflictPlan) {
        conflictPlan = plan
        isShowingConflictResolution = true
    }

    /// 把检测时在磁盘上发现的文件并入列表。先用只有路径和大小的占位条目，再补读标签和时长供用户比较
    @MainActor
    private func trackDiscoveredFiles(at urls: [URL]) {
        let placeholders = urls.map { url in
            // url 是按新名字拼出来的，大小写可能和磁盘上的不同；要用真实文件名，重扫后才认得出是同一个文件
            let values = try? url.resourceValues(forKeys: [.nameKey, .fileSizeKey])
            let fileName = values?.name ?? url.lastPathComponent
            var placeholder = AudioMetadata(
                filePath: coordinator.resolveSecurityScopedURL(
                    for: url.deletingLastPathComponent().appendingPathComponent(fileName)
                ),
                fileName: fileName,
                fileSizeBytes: values?.fileSize.map(Int64.init)
            )
            placeholder.processingState = .completed
            return placeholder
        }
        let files = AudioMetadata.newEntries(in: placeholders, comparedTo: currentFiles)
        currentFiles.append(contentsOf: files)
        coordinator.audioFiles = currentFiles

        Task { @MainActor in
            for placeholder in files {
                guard let real = try? await coordinator.metadataService.readMetadata(from: placeholder.filePath) else {
                    continue
                }
                applyDiscoveredFileMetadata(real, toFileWithID: placeholder.id)
            }
        }
    }

    /// 把补读到的真实标签合并到占位条目上，保留原有 ID 与处理状态
    @MainActor
    private func applyDiscoveredFileMetadata(_ real: AudioMetadata, toFileWithID id: AudioMetadata.ID) {
        func merge(into list: inout [AudioMetadata]) {
            guard let index = list.firstIndex(where: { $0.id == id }) else { return }
            var updated = list[index]
            updated.originalTitle = real.originalTitle
            updated.originalArtist = real.originalArtist
            updated.originalAlbum = real.originalAlbum
            updated.originalGenre = real.originalGenre
            updated.originalYear = real.originalYear
            updated.originalAlbumArtist = real.originalAlbumArtist
            updated.originalComposer = real.originalComposer
            updated.originalComment = real.originalComment
            updated.duration = real.duration
            updated.bitrate = real.bitrate
            updated.sampleRate = real.sampleRate
            updated.format = real.format
            updated.fileSizeBytes = real.fileSizeBytes
            updated.fileCreationDate = real.fileCreationDate
            updated.fileModificationDate = real.fileModificationDate
            list[index] = updated
        }
        merge(into: &currentFiles)
        merge(into: &coordinator.audioFiles)
    }

    /// 按用户在冲突窗口里选好的方式统一处理：先移走，再依次写入。
    /// 全部成功才关闭窗口，失败的留在窗口里并写明原因，可以改完再试
    @MainActor
    func applyConflictPlan() {
        guard !isApplyingConflicts else { return }
        let files = conflictPlan.files(in: currentFiles)
        let trash = conflictPlan.filesToTrash(in: files)
        let writes = conflictPlan.writes(in: files)
        let fields = Dictionary(uniqueKeysWithValues: writes.map { ($0.track.id, $0.fields) })
        conflictPlan.failure = nil
        isApplyingConflicts = true

        Task { @MainActor in
            defer { isApplyingConflicts = false }

            if !writes.isEmpty, await !coordinator.ensureBackupDirectoryAccess() {
                conflictPlan.failure = localizationManager.string("alert.backup_access_denied.message")
                return
            }

            var hasFailures = false
            for (file, error) in moveToTrash(trash) {
                hasFailures = true
                conflictPlan.recordTrashFailure(of: file.id, describeTrashFailure(for: [file], error: error))
            }
            await writeTracks(writes.map(\.track), applying: { fields[$0.id]! }) { track, error in
                hasFailures = hasFailures || error != nil
                conflictPlan.recordWrite(
                    of: track.id,
                    failure: error.map { describeWriteFailure(for: track, error: $0) }
                )
            }
            if !hasFailures {
                isShowingConflictResolution = false
            }
        }
    }
}
