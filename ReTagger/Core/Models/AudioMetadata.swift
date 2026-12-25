//
//  AudioMetadata.swift
//  ReTagger
//
//  Created by Claude Code
//

import Foundation
import CryptoKit

struct AudioMetadata: Identifiable, Codable, Equatable {
    /// 首次读取时由文件路径生成；应用自己改名后保持不变，
    /// 撤回记录、选中项和播放队列都靠它认出同一首曲目
    private(set) var id: UUID
    var filePath: URL
    var fileName: String
    var fileSizeBytes: Int64?

    // 技术性元数据
    var duration: TimeInterval? // 时长（秒）
    var bitrate: Int? // 位速率（kbps）
    var sampleRate: Int? // 采样速率（Hz）
    var format: String? // 音频格式
    var fileCreationDate: Date? // 文件创建日期
    var fileModificationDate: Date? // 文件修改日期

    // 原始元数据（可能不准确）
    var originalTitle: String?
    var originalArtist: String?
    var originalAlbum: String?
    var originalGenre: String?
    var originalYear: String?
    var originalAlbumArtist: String?
    var originalComposer: String?
    var originalComment: String?
    // AI 修正后的元数据
    var correctedTitle: String?
    var correctedArtist: String?
    var correctedAlbum: String?
    var correctedGenre: String?
    var correctedYear: String?
    var correctedAlbumArtist: String?
    var correctedComposer: String?
    var correctedComment: String?

    // 建议的文件/文件夹操作
    var suggestedFileName: String?
    var suggestedFolderPath: String?

    // 处理状态
    var processingState: ProcessingState = .pending
    var confidence: Double?
    var error: String?
    var aiNotes: String?

    // 文件导入来源
    var importSource: ImportSource = .directory

    enum ProcessingState: String, Codable {
        case pending
        case processing
        case awaitingConfirmation
        case completed
        case failed
        case userModified

        /// 状态列排序序号，按工作流推进顺序排列
        var sortRank: Int {
            switch self {
            case .pending: return 0
            case .processing: return 1
            case .awaitingConfirmation: return 2
            case .completed: return 3
            case .userModified: return 4
            case .failed: return 5
            }
        }
    }

    /// 文件导入来源：通过目录扫描或外部拖放
    enum ImportSource: String, Codable {
        case directory  // 通过目录扫描导入
        case dropped    // 通过外部拖放导入
    }

    nonisolated init(id: UUID? = nil,
         filePath: URL,
         fileName: String,
         fileSizeBytes: Int64? = nil,
         originalTitle: String? = nil,
         originalArtist: String? = nil,
         originalAlbum: String? = nil,
         originalGenre: String? = nil,
         originalYear: String? = nil,
         originalAlbumArtist: String? = nil,
         originalComposer: String? = nil,
         originalComment: String? = nil) {
        if let id = id {
            self.id = id
        } else {
            self.id = AudioMetadata.generateStableUUID(from: filePath.standardizedFileURL.path)
        }
        self.filePath = filePath
        self.fileName = fileName
        self.fileSizeBytes = fileSizeBytes
        self.originalTitle = originalTitle
        self.originalArtist = originalArtist
        self.originalAlbum = originalAlbum
        self.originalGenre = originalGenre
        self.originalYear = originalYear
        self.originalAlbumArtist = originalAlbumArtist
        self.originalComposer = originalComposer
        self.originalComment = originalComment
    }

    nonisolated private static func generateStableUUID(from string: String) -> UUID {
        guard let data = string.data(using: .utf8) else { return UUID() }
        let digest = Insecure.MD5.hash(data: data)
        
        // Use the first 16 bytes of the MD5 hash to create a UUID
        // This is effectively a v3 UUID (MD5-based) without the namespace complexity for now
        var uuidBytes = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0) as (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)
        
        withUnsafeMutableBytes(of: &uuidBytes) { ptr in
            digest.withUnsafeBytes { digestPtr in
                ptr.copyMemory(from: UnsafeRawBufferPointer(start: digestPtr.baseAddress, count: min(16, digestPtr.count)))
            }
        }
        
        return UUID(uuid: uuidBytes)
    }

    /// Computed property to check if metadata has been corrected by AI
    var hasCorrectedMetadata: Bool {
        return correctedTitle != nil ||
               correctedArtist != nil ||
               correctedAlbum != nil ||
               correctedGenre != nil ||
               correctedYear != nil ||
               correctedAlbumArtist != nil ||
               correctedComposer != nil ||
               correctedComment != nil ||
               suggestedFileName != nil ||
               suggestedFolderPath != nil
    }

    /// 是否存在与原始值不同的有效修正。
    /// 仅统计可确认且可落盘的维度，必须与 MetadataField 及元数据写入器的能力保持一致：
    /// albumArtist / composer / comment / suggestedFolderPath 目前没有写盘通道，
    /// 不参与判定，否则会产生无法执行的“待确认”状态（确认后什么也写不进去，
    /// 随后又被自动标记为“已完成”）
    var hasEffectiveCorrections: Bool {
        if AudioMetadata.hasMeaningfulChange(original: originalTitle, corrected: correctedTitle) {
            return true
        }
        if AudioMetadata.hasMeaningfulChange(original: originalArtist, corrected: correctedArtist) {
            return true
        }
        if AudioMetadata.hasMeaningfulChange(original: originalAlbum, corrected: correctedAlbum) {
            return true
        }
        if AudioMetadata.hasMeaningfulChange(original: originalGenre, corrected: correctedGenre) {
            return true
        }
        if AudioMetadata.hasMeaningfulChange(original: originalYear, corrected: correctedYear) {
            return true
        }
        if AudioMetadata.hasMeaningfulChange(original: fileName, corrected: suggestedFileName) {
            return true
        }
        return false
    }

    /// 是否存在待确认的修正
    var hasPendingConfirmation: Bool {
        processingState == .awaitingConfirmation && hasEffectiveCorrections
    }
    
    /// 清除所有 AI 修正并重置状态
    mutating func clearCorrections() {
        correctedTitle = nil
        correctedArtist = nil
        correctedAlbum = nil
        correctedGenre = nil
        correctedYear = nil
        correctedAlbumArtist = nil
        correctedComposer = nil
        correctedComment = nil
        suggestedFileName = nil
        suggestedFolderPath = nil
        aiNotes = nil
        confidence = nil
        error = nil
        
        // 如果当前是待确认状态，则重置为未处理
        // 如果是已完成或失败，通常不应该直接调用此方法，除非是强制重置
        if processingState == .awaitingConfirmation || processingState == .failed {
            processingState = .pending
        }
    }

    /// 文件大小（格式化为 MB）
    var fileSizeDisplay: String {
        guard let bytes = fileSizeBytes else {
            return "—"
        }
        let megabytes = Double(bytes) / 1_048_576.0
        return String(format: "%.2f MB", megabytes)
    }

    /// 时长（格式化为 分:秒）
    var durationDisplay: String {
        guard let duration = duration else {
            return "—"
        }
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    /// 位速率（格式化为 kbps）
    var bitrateDisplay: String {
        guard let bitrate = bitrate else {
            return "—"
        }
        return "\(bitrate) kbps"
    }

    /// 采样速率（格式化为 kHz）
    var sampleRateDisplay: String {
        guard let sampleRate = sampleRate else {
            return "—"
        }
        let kHz = Double(sampleRate) / 1000.0
        return String(format: "%.1f kHz", kHz)
    }

    /// 格式显示
    var formatDisplay: String {
        format ?? "—"
    }

    /// 创建日期（格式化）
    var creationDateDisplay: String {
        guard let date = fileCreationDate else {
            return "—"
        }
        return Self.dateFormatter.string(from: date)
    }

    /// 修改日期（格式化）
    var modificationDateDisplay: String {
        guard let date = fileModificationDate else {
            return "—"
        }
        return Self.dateFormatter.string(from: date)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    // MARK: - Final Metadata (corrected or original)

    /// The final title to use (corrected if available, otherwise original)
    var finalTitle: String? {
        return correctedTitle ?? originalTitle
    }

    /// The final artist to use (corrected if available, otherwise original)
    var finalArtist: String? {
        return correctedArtist ?? originalArtist
    }

    /// The final album to use (corrected if available, otherwise original)
    var finalAlbum: String? {
        return correctedAlbum ?? originalAlbum
    }

    /// The final genre to use (corrected if available, otherwise original)
    var finalGenre: String? {
        return correctedGenre ?? originalGenre
    }

    /// The final year to use (corrected if available, otherwise original)
    var finalYear: String? {
        return correctedYear ?? originalYear
    }

    /// The final album artist to use (corrected if available, otherwise original)
    var finalAlbumArtist: String? {
        return correctedAlbumArtist ?? originalAlbumArtist
    }

    /// The final composer to use (corrected if available, otherwise original)
    var finalComposer: String? {
        return correctedComposer ?? originalComposer
    }

    /// The final comment to use (corrected if available, otherwise original)
    var finalComment: String? {
        return correctedComment ?? originalComment
    }

    // MARK: - Sorting Helpers

    var sortableFileName: String {
        Self.languagePriorityKey(for: fileName)
    }

    var sortableOriginalTitle: String {
        Self.languagePriorityKey(for: originalTitle)
    }

    var sortableOriginalArtist: String {
        Self.languagePriorityKey(for: originalArtist)
    }

    var sortableOriginalAlbum: String {
        Self.languagePriorityKey(for: originalAlbum)
    }

    var sortableOriginalGenre: String {
        originalGenre?.localizedLowercase ?? ""
    }

    var sortableOriginalYear: String {
        originalYear ?? ""
    }

    var sortableDuration: TimeInterval {
        duration ?? 0
    }

    /// 状态列排序使用的序号（按工作流推进顺序，不依赖展示语言）
    var processingStateSortRank: Int {
        processingState.sortRank
    }

    var sortableFileSize: Int64 {
        fileSizeBytes ?? 0
    }

    var sortableBitrate: Int {
        bitrate ?? 0
    }

    var sortableSampleRate: Int {
        sampleRate ?? 0
    }

    var sortableFormat: String {
        format?.localizedLowercase ?? ""
    }

    var sortableCreationDate: Date {
        fileCreationDate ?? Date.distantPast
    }

    var sortableModificationDate: Date {
        fileModificationDate ?? Date.distantPast
    }

    private static func languagePriorityKey(for value: String) -> String {
        languagePriorityKey(for: Optional(value))
    }

    private static func languagePriorityKey(for value: String?) -> String {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return "2"
        }

        let normalized = raw.localizedLowercase
        let firstLetterScalar = normalized.unicodeScalars.first { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar)
        }

        let isEnglishLeading: Bool
        if let scalar = firstLetterScalar {
            if scalar.isASCII {
                switch scalar.value {
                case 48...57, // 0-9
                     65...90, // A-Z
                     97...122: // a-z
                    isEnglishLeading = true
                default:
                    isEnglishLeading = false
                }
            } else {
                isEnglishLeading = false
            }
        } else {
            isEnglishLeading = false
        }

        let prefix = isEnglishLeading ? "0" : "1"
        return "\(prefix)_\(normalized)"
    }

    // MARK: - Rescan Merge

    /// 目录重扫后，把上一轮的审阅状态（处理状态、AI 建议等）带到新读取的条目上，标签与路径以磁盘为准。
    /// 只按文件路径匹配：同名文件分散在不同专辑目录里极为常见（如 01.flac），按文件名兜底会让
    /// 新出现的文件继承另一首曲目的 AI 修正，进而在批量确认时被写入错误的标签。
    /// 应用自身改名后内存条目已更新为新路径，按路径同样能对上，并沿用原来的 ID
    static func mergeRescanned(
        _ rescanned: [AudioMetadata],
        preservingReviewStateFrom previous: [AudioMetadata]
    ) -> [AudioMetadata] {
        let previousByPath = Dictionary(
            previous.map { ($0.filePath.standardizedFileURL.path, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let retainedIDs = Set(rescanned.compactMap { previousByPath[$0.filePath.standardizedFileURL.path]?.id })

        return rescanned.map { fresh in
            guard let old = previousByPath[fresh.filePath.standardizedFileURL.path] else {
                return fresh.reassigningID(ifUsedIn: retainedIDs)
            }
            var merged = fresh
            merged.id = old.id
            merged.processingState = old.processingState
            merged.correctedTitle = old.correctedTitle
            merged.correctedArtist = old.correctedArtist
            merged.correctedAlbum = old.correctedAlbum
            merged.correctedGenre = old.correctedGenre
            merged.correctedYear = old.correctedYear
            merged.suggestedFileName = old.suggestedFileName
            merged.suggestedFolderPath = old.suggestedFolderPath
            merged.aiNotes = old.aiNotes
            merged.confidence = old.confidence
            merged.error = old.error
            return merged
        }
    }

    /// 从扫描或拖入的结果中挑出列表里还没有的文件。按路径判断：改过名的条目沿用旧 ID，不能用 ID 判重
    static func newEntries(in scanned: [AudioMetadata], comparedTo existing: [AudioMetadata]) -> [AudioMetadata] {
        let existingPaths = Set(existing.map { $0.filePath.standardizedFileURL.path })
        let existingIDs = Set(existing.map(\.id))
        return scanned
            .filter { !existingPaths.contains($0.filePath.standardizedFileURL.path) }
            .map { $0.reassigningID(ifUsedIn: existingIDs) }
    }

    /// 曲目改名后，旧路径上再出现的新文件会算出同一个 ID，需要换一个
    private func reassigningID(ifUsedIn usedIDs: Set<UUID>) -> AudioMetadata {
        guard usedIDs.contains(id) else { return self }
        var copy = self
        copy.id = UUID()
        return copy
    }

    // MARK: - Value Normalization

    /// 大小写不同也算有效修正：把 the beatles 统一成 The Beatles 正是规范化的目的

    static func hasMeaningfulChange(original: String?, corrected: String?) -> Bool {
        guard let normalizedCorrected = normalizedComparable(corrected) else {
            return false
        }
        let normalizedOriginal = normalizedComparable(original)
        return normalizedOriginal != normalizedCorrected
    }

    private static func normalizedComparable(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
