//
//  AppCoordinator.swift
//  ReTagger
//
//  Created by Claude Code
//

import AVFoundation
import Foundation
import SwiftUI
import Combine
import OSLog

struct DirectoryScanRequest: Identifiable, Equatable {
    let id: UUID
    let urls: [URL]
    let includeSubdirectories: Bool
    let isIncremental: Bool
    /// 发起请求时的工作区代次，见 AppCoordinator.workspaceGeneration
    let workspaceGeneration: Int
}

struct MetadataUndoRecord: Identifiable {
    let id: UUID = UUID()
    let metadataID: AudioMetadata.ID
    let originalState: AudioMetadata
    let confirmedAt: Date
    let backupURL: URL?
}

@MainActor
class AppCoordinator: ObservableObject {
    // MARK: - Published Properties

    @Published var currentStep: AppStep = .directorySelection
    @Published var selectedDirectory: URL? // 当前选中的/最后操作的目录
    @Published var workspaceDirectories: [URL] = [] // 所有已添加的工作区目录
    @Published var audioFiles: [AudioMetadata] = []
    @Published var settings: AppSettings
    @Published var isLoading: Bool = false
    /// 正在进行的 AI 打标签，没有时为 nil
    @Published private(set) var aiTaggingRun: AITaggingRun?
    /// 启动时正在恢复上次工作区目录
    @Published private(set) var isRestoringWorkspace: Bool = false
    /// 恢复完成后短暂展示的成功徽章
    @Published private(set) var showRestoreBadge: Bool = false
    /// 追踪恢复扫描请求的 ID
    private var restoreScanRequestID: UUID?
    @Published var errorMessage: String?
    @Published private(set) var recentDirectories: [RecentDirectoryEntry] = []
    @Published var includeSubdirectories: Bool = true {
        didSet {
            if settings.includeSubdirectories != includeSubdirectories {
                var newSettings = settings
                newSettings.includeSubdirectories = includeSubdirectories
                updateSettings(newSettings)
            }
        }
    }
    @Published private(set) var scanRequest: DirectoryScanRequest?
    /// 工作区代次：整体替换（非追加扫描）或重置工作区时递增。
    /// 扫描结束时若代次已变，说明结果属于已被替换的旧工作区，应丢弃；
    /// 同一代次内并发的追加扫描结果都要合并，不能因 scanRequest 被后来者覆盖而丢失
    private(set) var workspaceGeneration = 0
    /// 每首曲目的写入记录，按先后排列，撤回时从最近一次开始逐步还原
    @Published private(set) var undoRecords: [AudioMetadata.ID: [MetadataUndoRecord]] = [:]

    // MARK: - Security Scope

    private(set) var activeSecurityScopedResources: [String: URL] = [:]
    
    private(set) var activeBackupDirectory: URL?
    let localizationManager: LocalizationManager
    
    // ... (Services) ...

    // MARK: - Backup Directory Management
    
    func setBackupDirectory(_ url: URL) {
        // 1. Activate security scope immediately
        if url.startAccessingSecurityScopedResource() {
            activeBackupDirectory = url
        }
        
        // 2. Save bookmark and path
        saveBackupDirectoryBookmark(for: url)
        
        var newSettings = settings
        newSettings.backupLocation = url.path
        updateSettings(newSettings)
    }
    
    func resetBackupDirectoryToDefault() {
        if let active = activeBackupDirectory {
            active.stopAccessingSecurityScopedResource()
            activeBackupDirectory = nil
        }
        var newSettings = settings
        newSettings.backupLocation = nil
        newSettings.backupLocationBookmark = nil
        updateSettings(newSettings)
    }
    
    func ensureBackupDirectoryAccess() async -> Bool {
        guard settings.createBackups else { return true }
        
        // Determine target backup path
        let targetPath: String
        if let customPath = settings.backupLocation {
            targetPath = customPath
        } else {
            // Default: ~/Desktop/ReTagger
            let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first!
            targetPath = desktop.appendingPathComponent("ReTagger").path
        }
        
        let targetURL = URL(fileURLWithPath: targetPath)
        
        // 1. Check if we already have active access
        if let active = activeBackupDirectory, active.path == targetURL.path {
            return true
        }
        
        // 2. Try to resolve existing bookmark
        if let bookmarkData = settings.backupLocationBookmark {
            var isStale = false
            if let resolved = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                if resolved.path == targetURL.path {
                    if resolved.startAccessingSecurityScopedResource() {
                        activeBackupDirectory = resolved
                        if isStale {
                            saveBackupDirectoryBookmark(for: resolved)
                        }
                        return true
                    }
                }
            }
        }
        
        // 3. If no bookmark or failed to resolve, check if we can write (e.g. inside sandbox or already accessible)
        if FileManager.default.isWritableFile(atPath: targetURL.path) {
            // Even if writable, we might want to secure a bookmark for future if it's outside sandbox
            // But for now, just return true
            return true
        }
        
        // 4. Request access
        let message = localizationManager.string(
            "filesystem.backup_root_permission_prompt",
            arguments: targetURL.lastPathComponent
        )
        if let grantedURL = await fileSystemService.requestAccess(to: targetURL, message: message) {
            if grantedURL.startAccessingSecurityScopedResource() {
                activeBackupDirectory = grantedURL
                saveBackupDirectoryBookmark(for: grantedURL)
                
                // Update settings if it was a custom location, or if we want to save the default one too
                if settings.backupLocation != nil {
                     var newSettings = settings
                     newSettings.backupLocation = grantedURL.path
                     updateSettings(newSettings)
                }
                return true
            }
        }
        
        return false
    }
    
    private func saveBackupDirectoryBookmark(for url: URL) {
        do {
            let bookmarkData = try url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            var newSettings = settings
            newSettings.backupLocationBookmark = bookmarkData
            updateSettings(newSettings)
        } catch {
            Logger.fileSystem.error("Failed to create bookmark for backup directory: \(error.localizedDescription)")
        }
    }

    // MARK: - Localization

    func setLanguage(_ language: AppLanguage) {
        guard language != settings.preferredLanguage else {
            localizationManager.updateLanguage(language)
            return
        }

        localizationManager.updateLanguage(language)
        var newSettings = settings
        newSettings.preferredLanguage = language
        updateSettings(newSettings)
    }

    // MARK: - Services

    let fileSystemService: FileSystemService
    let metadataService: MetadataService
    let deviceTokenManager: DeviceTokenManager
    let authService: AuthService
    let networkService: NetworkService
    let aiProviderService: AIProviderService
    let aiMetadataService: AIMetadataService
    let metadataCacheService: MetadataCacheService
    let playbackService: AudioPlaybackServicing
    let playbackController: PlaybackController
    let storeService: StoreKitService

    // MARK: - Initialization

    init(settings loadedSettings: AppSettings? = nil,
         localizationManager: LocalizationManager? = nil) {
        let loadedSettings = loadedSettings ?? AppSettings.load()
        self.settings = loadedSettings
        self.recentDirectories = loadedSettings.recentDirectories
        self.includeSubdirectories = loadedSettings.includeSubdirectories
        let resolvedLocalizationManager = localizationManager ?? LocalizationManager(language: loadedSettings.preferredLanguage)
        resolvedLocalizationManager.updateLanguage(loadedSettings.preferredLanguage)
        self.localizationManager = resolvedLocalizationManager

        // Initialize services with loaded settings
        self.fileSystemService = FileSystemService(localizationManager: resolvedLocalizationManager)
        self.metadataService = MetadataService()
        
        let tokenManager = DeviceTokenManager(baseURL: loadedSettings.backendURL)
        self.deviceTokenManager = tokenManager
        
        // Initialize AuthService
        let authService = AuthService(deviceTokenManager: tokenManager)
        self.authService = authService
        
        // Initialize NetworkService with AuthService as provider
        self.networkService = NetworkService(
            baseURL: loadedSettings.backendURL,
            tokenProvider: authService
        )
        
        // Break circular dependency
        authService.networkService = self.networkService
        
        self.aiProviderService = AIProviderService(
            provider: loadedSettings.selectedAIProvider,
            apiKey: loadedSettings.apiKey,
            networkService: networkService
        )
        self.aiMetadataService = AIMetadataService(
            networkService: networkService,
            metadataService: metadataService
        )
        self.metadataCacheService = MetadataCacheService(
            fileSystemService: fileSystemService,
            metadataService: metadataService
        )
        self.playbackService = AudioPlaybackService(order: loadedSettings.preferredPlaybackOrder)
        self.playbackController = PlaybackController(
            service: playbackService,
            defaultOrder: loadedSettings.preferredPlaybackOrder
        )
        
        // Initialize StoreKitService (必须在使用 self 的闭包之前)
        self.storeService = StoreKitService(
            authService: authService,
            networkService: self.networkService
        )
        
        self.playbackController.onOrderChange = { [weak self] newOrder in
            guard let self else { return }
            var updatedSettings = self.settings
            updatedSettings.preferredPlaybackOrder = newOrder
            self.updateSettings(updatedSettings)
        }

        self.playbackController.onTrackChange = { [weak self] track in
            guard let self else { return }
            var updatedSettings = self.settings
            updatedSettings.lastPlayingTrackPath = track?.filePath.path
            self.updateSettings(updatedSettings)
            if track == nil {
                UserDefaults.standard.removeObject(forKey: "lastPlayingTrackTime")
            }
        }
        
        self.metadataCacheService.onDirectoryChanged = { [weak self] url in
            self?.rescanWorkspace(affectedBy: [url])
        }
        
        // 启动时，无论是否登录，都主动拉取一次最新配额或用户信息
        Task {
            try? await authService.fetchProfile()
        }

        if loadedSettings.restoreDirectoryOnLaunch {
            Task { @MainActor in
                await self.restoreWorkspaceDirectories(from: loadedSettings)
            }
        }
    }
    
    // MARK: - 工作区恢复与保存
    
    /// 启动时恢复上次关闭前的完整工作区目录
    private func restoreWorkspaceDirectories(from loadedSettings: AppSettings) async {
        // 优先使用 lastWorkspaceDirectories（多目录完整快照）
        let entriesToRestore = loadedSettings.lastWorkspaceDirectories
        if entriesToRestore.isEmpty {
            return
        }
        
        isRestoringWorkspace = true
        
        // 使用 TaskGroup 并行解析所有目录的书签并进行存在性验证，从而在多核上并行处理，避免主线程逐个等待导致的卡顿与Beachball
        let results = await withTaskGroup(of: (RecentDirectoryEntry, URL?, Bool).self) { group in
            for entry in entriesToRestore {
                group.addTask { [weak self] in
                    guard let self = self,
                          let resolvedURL = self.resolveRecentDirectoryURL(entry) else {
                        return (entry, nil, false)
                    }
                    
                    let exists = FileManager.default.fileExists(atPath: resolvedURL.path)
                    return (entry, resolvedURL, exists)
                }
            }
            
            var collected: [(RecentDirectoryEntry, URL, Bool)] = []
            for await result in group {
                if let url = result.1 {
                    collected.append((result.0, url, result.2))
                }
            }
            return collected
        }
        
        // 维持原本在 entriesToRestore 中的相对顺序，并在本地局部变量里收集，避免循环中途不断触发 SwiftUI 刷新
        var tempWorkspaceDirectories = self.workspaceDirectories
        var resolvedURLs: [URL] = []
        var skippedAny = false
        
        for entry in entriesToRestore {
            guard let match = results.first(where: { $0.0.path == entry.path }) else { continue }
            let resolvedURL = match.1
            let exists = match.2
            
            let standardized = resolvedURL.standardizedFileURL
            if tempWorkspaceDirectories.contains(where: { $0.standardizedFileURL.path == standardized.path }) {
                continue
            }
            
            guard activateSecurityScope(for: resolvedURL) else { continue }
            
            if !exists {
                Logger.fileSystem.warning("恢复工作区目录时，物理路径不存在：\(resolvedURL.path, privacy: .public)")
                resolvedURL.stopAccessingSecurityScopedResource()
                let normalizedPath = resolvedURL.standardizedFileURL.path
                self.activeSecurityScopedResources.removeValue(forKey: normalizedPath)
                self.removeRecentDirectory(entry)
                skippedAny = true
                continue
            }
            
            // 如果恢复 of 项是一个单文件，且其父目录已在 recentDirectories 中有授权记录，则自动恢复并激活其父目录权限
            if !resolvedURL.isDirectory {
                let parentDir = resolvedURL.deletingLastPathComponent()
                _ = activateSecurityScope(for: parentDir)
            }
            
            if !tempWorkspaceDirectories.contains(where: { $0.path == resolvedURL.path }) {
                tempWorkspaceDirectories.append(resolvedURL)
            }
            resolvedURLs.append(resolvedURL)
        }
        
        // 一次性更新状态，避免多次触发 SwiftUI 渲染刷新与列表滚动
        self.workspaceDirectories = tempWorkspaceDirectories
        
        if skippedAny {
            saveWorkspaceState()
        }
        
        // 阶段 2：一次性触发包含所有 URL 的批量扫描请求
        if !resolvedURLs.isEmpty {
            // 既然是恢复上次的工作区，直接跳到主审查页面以展示全屏加载动画
            currentStep = .metadataReview
            selectedDirectory = resolvedURLs.first
            
            let request = DirectoryScanRequest(
                id: UUID(),
                urls: resolvedURLs,
                includeSubdirectories: includeSubdirectories,
                isIncremental: false,
                workspaceGeneration: workspaceGeneration
            )
            restoreScanRequestID = request.id
            scanRequest = request
            // isRestoringWorkspace 在 clearScanRequest 检测到恢复扫描结束后关闭。
            // 不设超时：大曲库扫描耗时可远超数十秒，超时强行结束会让扫描结果被丢弃；
            // 恢复界面提供取消入口（cancelRestore）
        } else {
            isRestoringWorkspace = false
        }
    }
    
    /// 将当前工作区目录快照保存到 settings，用于下次启动恢复
    func saveWorkspaceState() {
        var updatedSettings = settings
        updatedSettings.lastWorkspaceDirectories = workspaceDirectories.map { url in
            RecentDirectoryEntry(
                path: url.path,
                bookmarkData: try? url.bookmarkData(
                    options: .withSecurityScope,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                ),
                lastOpened: Date()
            )
        }
        updateSettings(updatedSettings)
    }

    /// 单文件级工作区条目（用户直接添加音频文件而非文件夹时）需要随该文件自身的改名/移动同步更新路径。
    /// 否则该条目在磁盘上的旧路径会“消失”，被 rescanWorkspace 误判为工作区目录被外部删除，
    /// 进而把这个刚被应用自己写入、重命名成功的文件连同其所有关联数据整体移除
    func syncWorkspaceDirectoryPath(from oldURL: URL, to newURL: URL) {
        guard let index = workspaceDirectories.firstIndex(where: {
            $0.standardizedFileURL.path == oldURL.standardizedFileURL.path
        }) else { return }
        workspaceDirectories[index] = newURL
        saveWorkspaceState()
    }

    /// 目录内容变化后重扫工作区，并把结果合并进当前列表
    private func rescanWorkspace(affectedBy changedDirectories: Set<URL>) {
        // Debounce external reloads a bit if there are bursts of changes
        Task { @MainActor in
            // 应用自身正在写入/改名磁盘文件时，目录监听捕获到的正是这次自我写入产生的事件。
            // 此时磁盘处于写入过程的瞬时状态（例如重命名途中的临时文件名），
            // 若照常用这次扫描结果整表重建 audioFiles，会把正在处理的文件误判为外部删除。
            // 因此先记下这些目录，等写入全部结束后一并重扫；直接丢弃会让它们的缓存一直停在变化之前。
            guard self.activeManagedFileOperations == 0 else {
                self.directoriesPendingRescan.formUnion(changedDirectories)
                return
            }
            let operationGeneration = self.managedFileOperationGeneration
            do {
                // Check if the changed URLs affect our workspace
                let isIncluded = self.workspaceDirectories.contains { workspaceURL in
                    changedDirectories.contains { workspaceURL.isSameOrDescendant(of: $0) || $0.isSameOrDescendant(of: workspaceURL) }
                }
                guard isIncluded else { return }

                // 缓存里还是变化前的文件列表，不先失效会用旧列表重建，刚改名的曲目随之丢失状态
                changedDirectories.forEach { self.metadataCacheService.invalidate(directory: $0) }

                // Fetch new state for the affected directories
                var newAudioFiles: [AudioMetadata] = []
                var removedDirs: [URL] = []
                
                for dir in self.workspaceDirectories {
                    let hasAccess = dir.startAccessingSecurityScopedResource()
                    let exists = FileManager.default.fileExists(atPath: dir.path)
                    if hasAccess {
                        dir.stopAccessingSecurityScopedResource()
                    }
                    
                    if !exists {
                        removedDirs.append(dir)
                        continue
                    }
                    
                    let files = try await self.metadataCacheService.metadata(
                        for: dir,
                        includeSubdirectories: self.includeSubdirectories
                    )
                    newAudioFiles.append(contentsOf: files)
                }

                // 扫描期间应用又开始写文件：这份结果可能停在改名之前，丢弃，由那次写入结束后的重扫接手
                guard operationGeneration == self.managedFileOperationGeneration else { return }

                // 处理外部删除的目录
                if !removedDirs.isEmpty {
                    for dir in removedDirs {
                        Logger.fileSystem.warning("外部删除了工作区目录：\(dir.path, privacy: .public)")
                        self.workspaceDirectories.removeAll(where: { $0.path == dir.path })
                        
                        // 释放安全域资源
                        let normalizedPath = dir.standardizedFileURL.path
                        if let activeURL = self.activeSecurityScopedResources.removeValue(forKey: normalizedPath) {
                            activeURL.stopAccessingSecurityScopedResource()
                        }
                    }
                    
                    // 保存更新后的工作区快照
                    self.saveWorkspaceState()
                    
                    let dirNames = removedDirs.map { $0.lastPathComponent }.joined(separator: ", ")
                    self.setError(self.localizationManager.string("error.directory_moved_or_deleted", arguments: dirNames))
                    
                    if self.workspaceDirectories.isEmpty {
                        self.currentStep = .directorySelection
                    }
                }

                // 拖入的文件不在任何工作区目录里，重扫读不到它们，只要文件还在就保留
                let droppedFiles = self.audioFiles.filter {
                    $0.importSource == .dropped && FileManager.default.fileExists(atPath: $0.filePath.path)
                }
                newAudioFiles.append(contentsOf: AudioMetadata.newEntries(in: droppedFiles, comparedTo: newAudioFiles))

                let finalFiles = AudioMetadata.mergeRescanned(
                    newAudioFiles,
                    preservingReviewStateFrom: self.audioFiles
                )

                // 找出被外部删除的文件路径集合
                let oldPaths = Set(self.audioFiles.map { $0.filePath.standardizedFileURL.path })
                let newPaths = Set(finalFiles.map { $0.filePath.standardizedFileURL.path })
                let removedPaths = oldPaths.subtracting(newPaths)
                
                if !removedPaths.isEmpty {
                    Logger.playback.info("有音频文件被外部删除，从播放队列中移除对应曲目数量：\(removedPaths.count)")
                    self.playbackController.remove(where: { removedPaths.contains($0.filePath.standardizedFileURL.path) })
                }

                // Actually we just set audioFiles
                self.audioFiles = finalFiles
            } catch {
                Logger.fileSystem.error("Failed to merge external directory changes: \(error)")
            }
        }
    }

    enum AppStep: Int, CaseIterable, Hashable {
        case directorySelection = 0
        case metadataReview = 1

        var title: String {
            switch self {
            case .directorySelection:
                return "选择目录"
            case .metadataReview:
                return "元数据审查"
            }
        }

        var icon: String {
            switch self {
            case .directorySelection:
                return "folder"
            case .metadataReview:
                return "magnifyingglass"
            }
        }
    }

    func nextStep() {
        guard currentStep == .directorySelection else { return }
        currentStep = .metadataReview
    }

    func previousStep() {
        guard currentStep == .metadataReview else { return }
        currentStep = .directorySelection
    }

    func canGoNext() -> Bool {
        switch currentStep {
        case .directorySelection:
            return selectedDirectory != nil && !audioFiles.isEmpty
        case .metadataReview:
            return false
        }
    }

    func canGoPrevious() -> Bool {
        return currentStep == .metadataReview
    }

    // MARK: - State Management

    func reset() {
        stopAITagging()
        workspaceGeneration += 1
        currentStep = .directorySelection
        selectedDirectory = nil
        workspaceDirectories = []
        audioFiles = []
        isLoading = false
        errorMessage = nil
        scanRequest = nil
        restoreScanRequestID = nil
        isRestoringWorkspace = false
        metadataCacheService.clearAll()
        playbackController.clearQueue()
        releaseSecurityScope()
        undoRecords.removeAll()
    }

    func cancelRestore() {
        reset()
    }

    func registerOpenedDirectory(_ url: URL) {
        let normalizedURL = url.standardizedFileURL
        // 如果是新添加的工作区目录，确保也保存到历史记录
        if !workspaceDirectories.contains(where: { $0.path == normalizedURL.path }) {
            // Note: 这里只是注册历史，真正添加到 workspaceDirectories 在 handleDirectorySelection 或 addWorkspaceDirectory
        }
        
        let existingBookmark = recentDirectories.first { $0.path == normalizedURL.path }?.bookmarkData
        let bookmarkSourceURL = url
        let bookmark: Data?
        if let data = try? bookmarkSourceURL.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            bookmark = data
        } else if bookmarkSourceURL != normalizedURL,
                  let data = try? normalizedURL.bookmarkData(
                      options: [.withSecurityScope],
                      includingResourceValuesForKeys: nil,
                      relativeTo: nil
                  ) {
            bookmark = data
        } else {
            bookmark = existingBookmark
        }
        let newEntry = RecentDirectoryEntry(
            path: normalizedURL.path,
            bookmarkData: bookmark,
            lastOpened: Date()
        )

        var updatedList = recentDirectories.filter { $0.path != newEntry.path }
        updatedList.insert(newEntry, at: 0)
        if updatedList.count > 50 {
            updatedList = Array(updatedList.prefix(50))
        }

        var updatedSettings = settings
        updatedSettings.recentDirectories = updatedList
        updatedSettings.save()
        settings = updatedSettings
        recentDirectories = updatedList
    }

    nonisolated func resolveRecentDirectoryURL(_ entry: RecentDirectoryEntry) -> URL? {
        if let data = entry.bookmarkData {
            var isStale = false
            if let resolvedURL = try? URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                if isStale {
                    Task { @MainActor in
                        self.registerOpenedDirectory(resolvedURL)
                    }
                }
                return resolvedURL
            }
        }
        return URL(fileURLWithPath: entry.path)
    }

    func removeRecentDirectory(_ entry: RecentDirectoryEntry) {
        let updatedList = recentDirectories.filter { $0.path != entry.path }
        guard updatedList.count != recentDirectories.count else { return }

        var updatedSettings = settings
        updatedSettings.recentDirectories = updatedList
        updatedSettings.save()
        settings = updatedSettings
        recentDirectories = updatedList
    }

    func clearRecentDirectories() {
        recentDirectories = []
        var updatedSettings = settings
        updatedSettings.recentDirectories = []
        updatedSettings.save()
        settings = updatedSettings
    }

    func triggerScan(for urls: [URL], includeSubdirectories overrideInclude: Bool? = nil, isAppend: Bool = false) {
        if !isAppend {
            workspaceGeneration += 1
            selectedDirectory = urls.first
            workspaceDirectories = urls
        } else {
            for url in urls {
                if !workspaceDirectories.contains(where: { $0.path == url.path }) {
                    workspaceDirectories.append(url)
                }
            }
            if selectedDirectory == nil {
                selectedDirectory = urls.first
            }
        }

        let request = DirectoryScanRequest(
            id: UUID(),
            urls: urls,
            includeSubdirectories: overrideInclude ?? includeSubdirectories,
            isIncremental: isAppend,
            workspaceGeneration: workspaceGeneration
        )
        scanRequest = request
        saveWorkspaceState()
    }
    
    func addWorkspaceDirectories(_ urls: [URL]) {
        var validURLs: [URL] = []
        for url in urls {
            // 1. 检查是否存在
            let standardized = url.standardizedFileURL
            if workspaceDirectories.contains(where: { $0.standardizedFileURL.path == standardized.path }) {
                continue
            }
            
            // 3. 激活权限
            guard activateSecurityScope(for: url) else {
                setError(localizationManager.string("error.directory_denied_path", arguments: url.path))
                continue
            }
            // 如果添加的项是一个单文件，且其父目录已在 recentDirectories 中有授权记录，则自动恢复并激活其父目录权限
            if !url.isDirectory {
                let parentDir = url.deletingLastPathComponent()
                _ = activateSecurityScope(for: parentDir)
            }
            validURLs.append(url)
        }
        
        guard !validURLs.isEmpty else { return }
        
        // 4. 触发增量扫描
        triggerScan(for: validURLs, isAppend: true)
        
        // 5. 保存工作区快照，确保下次启动可恢复
        saveWorkspaceState()
    }
    
    func removeWorkspaceDirectory(_ url: URL) {
        workspaceDirectories.removeAll(where: { $0.path == url.path })
        
        let removedPath = url.standardizedFileURL.path
        let prefix = removedPath.hasSuffix("/") ? removedPath : removedPath + "/"
        
        let shouldRemove: (URL) -> Bool = { fileURL in
            let path = fileURL.standardizedFileURL.path
            return path == removedPath || path.hasPrefix(prefix)
        }
        
        // 1. Remove from audioFiles
        audioFiles.removeAll(where: { shouldRemove($0.filePath) })
        
        // 2. Remove from PlaybackController queue
        playbackController.remove(where: { shouldRemove($0.filePath) })
        
        if workspaceDirectories.isEmpty {
            selectedDirectory = nil
            currentStep = .directorySelection
            playbackController.clearQueue()
        } else if selectedDirectory?.path == url.path {
            selectedDirectory = workspaceDirectories.first
        }
        
        releaseSecurityScope(for: url)
        
        // 保存工作区快照
        saveWorkspaceState()
    }

    func clearScanRequest(id: UUID) {
        if scanRequest?.id == id {
            scanRequest = nil
        }

        // 恢复扫描结束：即使期间有新的扫描请求覆盖了 scanRequest，也要解除恢复状态
        if id == restoreScanRequestID {
            restoreScanRequestID = nil
            isRestoringWorkspace = false
            // 展示成功徽章，3 秒后自动消失
            showRestoreBadge = true
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                withAnimation(.easeOut(duration: 0.5)) {
                    showRestoreBadge = false
                }
            }
        }
    }

    func updateSettings(_ newSettings: AppSettings) {
        let previousSettings = settings
        settings = newSettings
        settings.save()

        // Reinitialize services with new settings
        aiProviderService.configure(
            provider: newSettings.selectedAIProvider,
            apiKey: newSettings.apiKey
        )

        if newSettings.backendURL != previousSettings.backendURL {
            networkService.updateBaseURL(newSettings.backendURL)
        }

        if newSettings.preferredPlaybackOrder != previousSettings.preferredPlaybackOrder {
            playbackController.setOrder(newSettings.preferredPlaybackOrder, notify: false)
        }

        if localizationManager.language != newSettings.preferredLanguage {
            localizationManager.updateLanguage(newSettings.preferredLanguage)
        }
    }

    // MARK: - 显示偏好

    /// 字号调整后短暂展示的标尺式 HUD，携带唯一 id 以便重复触发同一档位时也能重置淡出计时
    struct FontScaleHUDState: Equatable {
        let scale: MetadataTableFontScale
        let id = UUID()
    }

    @Published private(set) var fontScaleHUD: FontScaleHUDState?
    private var fontScaleHUDTask: Task<Void, Never>?

    /// 按步数调整曲目表格文字大小（Cmd+/Cmd- 共用）。越界时钳位到当前档位，
    /// 但仍会展示 HUD——标尺已经在最边上，无需额外文案提示
    func adjustMetadataTableFontScale(by steps: Int) {
        let allCases = MetadataTableFontScale.allCases
        guard let currentIndex = allCases.firstIndex(of: settings.metadataTableFontScale) else { return }
        let newIndex = min(max(currentIndex + steps, 0), allCases.count - 1)

        if newIndex != currentIndex {
            var newSettings = settings
            newSettings.metadataTableFontScale = allCases[newIndex]
            updateSettings(newSettings)
        }
        showFontScaleHUD()
    }

    /// 恢复曲目表格文字大小为默认档位（对应 Cmd+0）
    func resetMetadataTableFontScale() {
        if settings.metadataTableFontScale != .medium {
            var newSettings = settings
            newSettings.metadataTableFontScale = .medium
            updateSettings(newSettings)
        }
        showFontScaleHUD()
    }

    private func showFontScaleHUD() {
        fontScaleHUD = FontScaleHUDState(scale: settings.metadataTableFontScale)
        fontScaleHUDTask?.cancel()
        fontScaleHUDTask = Task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled else { return }
            self.fontScaleHUD = nil
        }
    }

    func loadMetadata(
        for directory: URL,
        includeSubdirectories: Bool,
        updateState: Bool = true
    ) async throws -> [AudioMetadata] {
        let metadataList = try await metadataCacheService.metadata(
            for: directory,
            includeSubdirectories: includeSubdirectories
        )
        if updateState {
            audioFiles = metadataList
        }
        return metadataList
    }

    func invalidateCache(for directory: URL) {
        metadataCacheService.invalidate(directory: directory)
    }

    // MARK: - 托管写入期间抑制外部变更重扫描

    private var activeManagedFileOperations = 0
    /// 每次开始写入时递增，用于识别“扫描期间又发生过写入”的过期扫描结果
    private var managedFileOperationGeneration = 0
    /// 写入影响到、等全部操作结束后一并重扫的目录
    private var directoriesPendingRescan: Set<URL> = []

    /// 在对磁盘文件做写入/改名/移动等操作前调用，抑制目录监听触发的整表重建，
    /// 避免把操作过程中的瞬时磁盘状态误判为外部删除。
    /// 可以嵌套：批量写入在最外层再包一次，整批结束后只重扫一次
    func beginManagedFileOperation() {
        activeManagedFileOperations += 1
        managedFileOperationGeneration += 1
    }

    /// 操作结束后调用（无论成功或失败）。最后一个操作结束时，对期间受影响的目录统一补做一次重扫描，
    /// 以便真正的外部改动（与操作并发发生的）仍能被正确合并
    func endManagedFileOperation(affecting directories: Set<URL> = []) {
        activeManagedFileOperations = max(0, activeManagedFileOperations - 1)
        directoriesPendingRescan.formUnion(directories)
        guard activeManagedFileOperations == 0, !directoriesPendingRescan.isEmpty else { return }
        let changedDirectories = directoriesPendingRescan
        directoriesPendingRescan.removeAll()
        rescanWorkspace(affectedBy: changedDirectories)
    }

    // MARK: - 安全落盘

    /// 把曲目的新状态写入磁盘：备份 → 写标签 → 校验可播放 → 改名，任何一步失败都从备份还原并抛出错误。
    /// 成功后更新列表并登记撤回记录。AI 确认与手动编辑都必须走这里。
    /// 正在播放的曲目会短暂停顿，写完后从原位置继续
    /// - Parameters:
    ///   - applied: 写入后的状态，其 original 标签就是要写进文件的内容；仍保留的 AI 建议不会落盘
    ///   - newFileName: 要改成的文件名，nil 表示不改名
    ///   - previous: 写入前的状态，撤回时恢复到这里
    func commitToDisk(
        _ applied: AudioMetadata,
        renamingTo newFileName: String? = nil,
        from previous: AudioMetadata
    ) async throws -> AudioMetadata {
        let originalURL = previous.filePath
        let parentDirectory = originalURL.deletingLastPathComponent()

        beginManagedFileOperation()
        defer { endManagedFileOperation(affecting: [parentDirectory]) }

        if !activateSecurityScope(for: parentDirectory) {
            let message = localizationManager.string("permission.request_directory", arguments: parentDirectory.lastPathComponent)
            guard let granted = await fileSystemService.requestAccess(to: parentDirectory, message: message) else {
                throw ReTaggerError.fileSystemError(
                    localizationManager.string("error.directory_access_missing", arguments: parentDirectory.lastPathComponent)
                )
            }
            registerOpenedDirectory(granted)
            _ = activateSecurityScope(for: granted)
        }

        var backupURL: URL?
        if settings.createBackups {
            backupURL = try await fileSystemService.createBackup(
                of: originalURL,
                backupLocation: activeBackupDirectory ?? settings.backupLocation.map { URL(fileURLWithPath: $0) },
                workspaceRoot: workspaceDirectories.first { originalURL.isSameOrDescendant(of: $0) }
            )
        }

        // 系统本来就不能播放的格式（如 DSD）无法用能否播放来判断文件是否写坏
        let wasPlayable = try await AVURLAsset(url: originalURL).load(.isPlayable)

        var trackOnDisk = previous
        let suspension = playbackController.suspendIfTrackActive(previous)
        defer { playbackController.resume(suspension, with: trackOnDisk) }

        var committed = applied
        do {
            var tagsToWrite = applied
            tagsToWrite.clearCorrections()
            try await metadataService.writeMetadata(tagsToWrite, to: originalURL)

            if wasPlayable, try await !AVURLAsset(url: originalURL).load(.isPlayable) {
                throw ReTaggerError.metadataWriteError(originalURL)
            }

            if let newFileName, !newFileName.isEmpty, newFileName != previous.fileName {
                let renamedURL = try await fileSystemService.renameFile(from: originalURL, to: newFileName)
                syncWorkspaceDirectoryPath(from: originalURL, to: renamedURL)
                committed.filePath = renamedURL
                committed.fileName = renamedURL.lastPathComponent
            }
        } catch {
            if let backupURL {
                try await fileSystemService.restoreBackup(from: backupURL, to: originalURL)
            }
            throw error
        }

        // 必须先更新列表再结束托管操作：随后的重扫按路径匹配，列表里若还是旧路径就会丢状态
        if let index = audioFiles.firstIndex(where: { $0.id == committed.id }) {
            audioFiles[index] = committed
        }
        trackOnDisk = committed
        registerUndoRecord(originalState: previous, backupURL: backupURL)
        Logger.fileSystem.info("已写入文件: \(committed.fileName, privacy: .public)")
        return committed
    }

    func setError(_ message: String) {
        errorMessage = message
        isLoading = false
        Logger.coordinator.error("\(message, privacy: .public)")
    }

    func clearError() {
        errorMessage = nil
    }

    @discardableResult
    func activateSecurityScope(for url: URL) -> Bool {
        // Prefer bookmark-resolved URL to retain sandbox access even if caller passes plain path
        var resolvedURL = url
        var normalizedPath = resolvedURL.standardizedFileURL.path
        var needsBookmarkRefresh = false

        if let entry = recentDirectories.first(where: { $0.path == normalizedPath }),
           let data = entry.bookmarkData {
            var isStale = false
            if let bookmarkURL = try? URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                resolvedURL = bookmarkURL
                normalizedPath = bookmarkURL.standardizedFileURL.path
                needsBookmarkRefresh = isStale
            }
        }

        if let _ = activeSecurityScopedResources[normalizedPath] {
             print("✅ Security scope already active for: \(normalizedPath)")
             return true
        }
        
        // Check if covered by an ancestor
        for (activePath, _) in activeSecurityScopedResources {
            if normalizedPath.hasPrefix(activePath + "/") {
                print("✅ Using existing security scope from ancestor: \(activePath) for: \(normalizedPath)")
                return true
            }
        }

        let didStart = resolvedURL.startAccessingSecurityScopedResource()
        print("🔐 Attempting to activate security scope for: \(normalizedPath), result: \(didStart)")

        if didStart {
            activeSecurityScopedResources[normalizedPath] = resolvedURL
            
            registerOpenedDirectory(resolvedURL)

            if needsBookmarkRefresh {
                Logger.fileSystem.info("Refreshed stale security bookmark for: \(normalizedPath)")
            }
            return true
        }

        print("❌ Failed to activate security scope for: \(normalizedPath)")
        return false
    }

    func releaseSecurityScope() {
        for url in activeSecurityScopedResources.values {
            url.stopAccessingSecurityScopedResource()
        }
        activeSecurityScopedResources.removeAll()
    }
    
    func releaseSecurityScope(for url: URL) {
        let path = url.standardizedFileURL.path
        if let storedURL = activeSecurityScopedResources[path] {
            storedURL.stopAccessingSecurityScopedResource()
            activeSecurityScopedResources.removeValue(forKey: path)
        }
    }

    // MARK: - Undo Management

    private func registerUndoRecord(
        originalState: AudioMetadata,
        backupURL: URL?
    ) {
        undoRecords[originalState.id, default: []].append(
            MetadataUndoRecord(
                metadataID: originalState.id,
                originalState: originalState,
                confirmedAt: Date(),
                backupURL: backupURL
            )
        )
    }

    func clearUndoRecord(for metadataID: AudioMetadata.ID) {
        undoRecords.removeValue(forKey: metadataID)
    }

    /// 撤回最近一次写入，更早的写入记录保留，可以继续往回撤
    func undoAppliedMetadata(
        for metadataID: AudioMetadata.ID
    ) async throws -> AudioMetadata {
        guard let record = undoRecords[metadataID]?.last else {
            throw ReTaggerError.fileSystemError("未找到可撤回的记录。")
        }

        guard let current = audioFiles.first(where: { $0.id == metadataID }) else {
            undoRecords.removeValue(forKey: metadataID)
            throw ReTaggerError.fileSystemError("曲目已被移除，无法撤回。")
        }

        var restoredMetadata = record.originalState
        let targetURL = restoredMetadata.filePath
        let targetDirectory = targetURL.deletingLastPathComponent()
        var workingURL = current.filePath
        let affectedDirectories: Set<URL> = [workingURL.deletingLastPathComponent(), targetDirectory]

        beginManagedFileOperation()
        defer { endManagedFileOperation(affecting: affectedDirectories) }

        for directory in affectedDirectories {
            _ = activateSecurityScope(for: directory)
        }

        var trackOnDisk = current
        let suspension = playbackController.suspendIfTrackActive(current)
        defer { playbackController.resume(suspension, with: trackOnDisk) }

        // 先还原内容，再移回原来的目录和文件名：还原失败时文件保持现状，撤回记录仍在，可以重试
        if let backupURL = record.backupURL, FileManager.default.fileExists(atPath: backupURL.path) {
            try await fileSystemService.restoreBackup(from: backupURL, to: workingURL)
        } else {
            var originalTags = restoredMetadata
            originalTags.clearCorrections()
            try await metadataService.writeMetadata(originalTags, to: workingURL)
        }

        if workingURL.deletingLastPathComponent() != targetDirectory {
            let movedURL = try await fileSystemService.moveFile(
                from: workingURL,
                toDirectory: targetDirectory
            )
            syncWorkspaceDirectoryPath(from: workingURL, to: movedURL)
            workingURL = movedURL
        }

        if workingURL.lastPathComponent != targetURL.lastPathComponent {
            let renamedURL = try await fileSystemService.renameFile(
                from: workingURL,
                to: targetURL.lastPathComponent
            )
            syncWorkspaceDirectoryPath(from: workingURL, to: renamedURL)
            workingURL = renamedURL
        }

        restoredMetadata.filePath = workingURL
        restoredMetadata.fileName = workingURL.lastPathComponent
        // 手动编辑可能发生在没有 AI 建议的曲目上，撤回后应回到编辑前的状态，而不是“待确认”
        if restoredMetadata.hasEffectiveCorrections {
            restoredMetadata.processingState = .awaitingConfirmation
        }

        // 前面有多次挂起，列表可能已变化，写回前重新定位
        if let index = audioFiles.firstIndex(where: { $0.id == metadataID }) {
            audioFiles[index] = restoredMetadata
        }
        trackOnDisk = restoredMetadata
        let earlierRecords = undoRecords[metadataID]?.dropLast() ?? []
        undoRecords[metadataID] = earlierRecords.isEmpty ? nil : Array(earlierRecords)

        return restoredMetadata
    }

    // MARK: - AI Metadata Processing

    /// 分批提交 AI 打标签，每批返回后立即交给 onBatch，已完成的部分不受后面影响。
    /// 一批失败只影响这一批；连续两批失败说明点数用完或服务不可用，不再继续
    func startAITagging(
        _ trackIDs: [AudioMetadata.ID],
        onBatch: @escaping (_ batch: [AudioMetadata.ID], _ result: Result<[AudioMetadata], Error>) -> Void,
        onFinish: @escaping () -> Void
    ) {
        aiTaggingRun = AITaggingRun(total: trackIDs.count)
        Logger.ai.info("开始 AI 打标签，曲目数: \(trackIDs.count)")

        Task {
            var consecutiveFailures = 0
            for start in stride(from: 0, to: trackIDs.count, by: Constants.Batch.size) {
                guard aiTaggingRun?.isStopping == false, consecutiveFailures < 2 else { break }

                let batch = Array(trackIDs[start..<min(start + Constants.Batch.size, trackIDs.count)])
                // 按最新列表取曲目：中途移出列表的不再提交，免得白扣点数
                let tracks = batch.compactMap { id in audioFiles.first { $0.id == id } }
                if !tracks.isEmpty {
                    do {
                        let results = try await aiMetadataService.processMetadata(
                            tracks,
                            options: buildProcessingOptions(),
                            fileNamingFormat: settings.fileNamingFormat
                        )
                        consecutiveFailures = 0
                        onBatch(batch, .success(results))
                    } catch {
                        consecutiveFailures += 1
                        onBatch(batch, .failure(error))
                    }
                }
                aiTaggingRun?.completed += batch.count
            }
            aiTaggingRun = nil
            onFinish()
        }
    }

    /// 不再提交后面的批次。已提交的一批后端照常扣点，所以等它返回并保留结果
    func stopAITagging() {
        aiTaggingRun?.isStopping = true
    }

    /// 应用AI修正到文件
    func applyAICorrections(writeToFiles: Bool = true) async throws {
        guard !self.audioFiles.isEmpty else {
            Logger.ai.warning("没有可应用的修正")
            throw ReTaggerError.aiProcessingFailed("没有可应用的修正")
        }

        self.isLoading = true
        defer { self.isLoading = false }

        Logger.ai.info("开始应用AI修正，文件数: \(self.audioFiles.count), 写入文件: \(writeToFiles)")

        do {
            let updatedMetadata = try await aiMetadataService.applyCorrections(
                self.audioFiles,
                writeToFiles: writeToFiles
            )

            // 更新元数据列表
            self.audioFiles = updatedMetadata

            Logger.ai.info("成功应用AI修正")

        } catch {
            Logger.ai.error("应用AI修正失败: \(error.localizedDescription)")
            throw error
        }
    }

    /// 构建处理选项（基于应用设置）
    private func buildProcessingOptions() -> MetadataProcessingRequest.ProcessingOptions {
        return MetadataProcessingRequest.ProcessingOptions(
            includeFileRenaming: true,
            includeFolderReorganization: true,
            preserveOriginalFiles: settings.createBackups,
            language: "zh-CN",
            enableCache: true,
            confidenceThreshold: settings.highConfidenceThreshold,
            preferredProvider: settings.selectedAIProvider.rawValue.lowercased()
        )
    }

    /// 根据当前已激活的沙盒资源列表，尝试将传入的普通 URL 还原为带沙盒授权凭据的 URL 实例（符合 D.R.Y 原则）
    func resolveSecurityScopedURL(for url: URL) -> URL {
        let fullPath = url.standardizedFileURL.path.decomposedStringWithCanonicalMapping
        var bestActivePath: String? = nil
        var bestActiveURL: URL? = nil
        
        for (activePath, activeURL) in activeSecurityScopedResources {
            let normalizedActivePath = activePath.decomposedStringWithCanonicalMapping
            if fullPath.hasPrefix(normalizedActivePath) {
                if fullPath == normalizedActivePath || fullPath.hasPrefix(normalizedActivePath + "/") {
                    if bestActivePath == nil || normalizedActivePath.count > bestActivePath!.count {
                        bestActivePath = normalizedActivePath
                        bestActiveURL = activeURL
                    }
                }
            }
        }
        
        if let activeURL = bestActiveURL, let activePath = bestActivePath {
            let relative = String(fullPath.dropFirst(activePath.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return activeURL.appendingPathComponent(relative)
        }
        
        return url
    }

    /// 确保传入的文件 URL 的父目录具备沙盒访问权限。若不具备，则弹出系统选择框向用户请求授权。
    @discardableResult
    func ensureParentDirectoryAccess(for fileURL: URL) async -> Bool {
        let parentDir = fileURL.deletingLastPathComponent()
        let normalizedParentPath = parentDir.standardizedFileURL.path.decomposedStringWithCanonicalMapping
        
        // 1. 检查当前是否已被某一个已激活的沙盒作用域覆盖
        for (activePath, _) in activeSecurityScopedResources {
            let normalizedActive = activePath.decomposedStringWithCanonicalMapping
            if normalizedParentPath == normalizedActive || normalizedParentPath.hasPrefix(normalizedActive + "/") {
                return true
            }
        }
        
        // 2. 确实没有该父目录的访问权，弹出系统授权面板
        let message = localizationManager.string(
            "permission.request_directory",
            arguments: parentDir.lastPathComponent as NSString
        )
        
        if let grantedURL = await fileSystemService.requestAccess(to: parentDir, message: message) {
            return activateSecurityScope(for: grantedURL)
        }
        
        return false
    }

    // MARK: - External Drop Support

    /// 处理从外部（如 Finder）拖入的音频文件，仅读取元数据不移动文件
    func addDroppedFiles(_ urls: [URL]) async {
        let audioURLs = urls.filter { $0.isSupportedAudioFile }
        guard !audioURLs.isEmpty else { return }

        var newFiles: [AudioMetadata] = []
        for url in audioURLs {
            // 确保其父目录拥有沙盒访问授权
            guard await ensureParentDirectoryAccess(for: url) else {
                continue
            }
            
            // 去重：跳过已存在的文件
            let standardized = url.standardizedFileURL
            guard !audioFiles.contains(where: { $0.filePath.standardizedFileURL == standardized }) else {
                continue
            }

            do {
                var metadata = try await metadataService.readMetadata(from: url)
                metadata.importSource = .dropped
                newFiles.append(metadata)
            } catch {
                Logger.fileSystem.error("读取拖入文件元数据失败: \(url.lastPathComponent, privacy: .public) — \(error.localizedDescription, privacy: .public)")
            }
        }

        guard !newFiles.isEmpty else { return }

        audioFiles.append(contentsOf: AudioMetadata.newEntries(in: newFiles, comparedTo: audioFiles))
        Logger.fileSystem.info("拖入了 \(newFiles.count, privacy: .public) 个音频文件")

        // 自动进入元数据审查步骤
        if currentStep == .directorySelection {
            currentStep = .metadataReview
        }
    }
}
