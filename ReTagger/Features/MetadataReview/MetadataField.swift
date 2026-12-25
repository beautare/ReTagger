//
//  MetadataField.swift
//  ReTagger
//
//  定义元数据字段枚举以及状态徽章视图
//

import SwiftUI

enum MetadataField: String, CaseIterable, Identifiable {
    case title
    case artist
    case album
    case genre
    case year
    case fileName

    var id: String { rawValue }

    var displayName: String {
        // Fallback for non-localized contexts or legacy usage
        return localizationKey
    }

    var localizationKey: String {
        switch self {
        case .title: return "column.title"
        case .artist: return "column.artist"
        case .album: return "column.album"
        case .genre: return "column.genre"
        case .year: return "column.year"
        case .fileName: return "column.filename"
        }
    }

    func originalValue(for metadata: AudioMetadata) -> String? {
        switch self {
        case .title: return metadata.originalTitle
        case .artist: return metadata.originalArtist
        case .album: return metadata.originalAlbum
        case .genre: return metadata.originalGenre
        case .year: return metadata.originalYear
        case .fileName: return metadata.fileName
        }
    }

    func correctedValue(for metadata: AudioMetadata) -> String? {
        switch self {
        case .title: return metadata.correctedTitle
        case .artist: return metadata.correctedArtist
        case .album: return metadata.correctedAlbum
        case .genre: return metadata.correctedGenre
        case .year: return metadata.correctedYear
        case .fileName: return metadata.suggestedFileName
        }
    }

    func applySelection(to metadata: inout AudioMetadata) {
        switch self {
        case .title:
            if let corrected = metadata.correctedTitle {
                metadata.originalTitle = corrected
            }
            metadata.correctedTitle = nil
        case .artist:
            if let corrected = metadata.correctedArtist {
                metadata.originalArtist = corrected
            }
            metadata.correctedArtist = nil
        case .album:
            if let corrected = metadata.correctedAlbum {
                metadata.originalAlbum = corrected
            }
            metadata.correctedAlbum = nil
        case .genre:
            if let corrected = metadata.correctedGenre {
                metadata.originalGenre = corrected
            }
            metadata.correctedGenre = nil
        case .year:
            if let corrected = metadata.correctedYear {
                metadata.originalYear = corrected
            }
            metadata.correctedYear = nil
        case .fileName:
            metadata.suggestedFileName = nil
        }
    }

    func discardSuggestion(on metadata: inout AudioMetadata) {
        switch self {
        case .title:
            metadata.correctedTitle = nil
        case .artist:
            metadata.correctedArtist = nil
        case .album:
            metadata.correctedAlbum = nil
        case .genre:
            metadata.correctedGenre = nil
        case .year:
            metadata.correctedYear = nil
        case .fileName:
            metadata.suggestedFileName = nil
        }
    }

    func hasChange(in metadata: AudioMetadata) -> Bool {
        AudioMetadata.hasMeaningfulChange(
            original: originalValue(for: metadata),
            corrected: correctedValue(for: metadata)
        )
    }

    func isRelevant(for metadata: AudioMetadata) -> Bool {
        hasChange(in: metadata)
    }

    static func relevantFields(for metadata: AudioMetadata) -> [MetadataField] {
        allCases.filter { $0.isRelevant(for: metadata) }
    }

    /// 确认时会写入的字段：用户没动过勾选就是全部建议
    static func selectedFields(of metadata: AudioMetadata, selection: Set<MetadataField>?) -> Set<MetadataField> {
        let available = Set(relevantFields(for: metadata))
        return (selection ?? available).intersection(available)
    }

    /// 曲目更新后应保留的勾选：仍在的建议保持用户的选择，包括全部取消勾选；没有待确认的建议时返回 nil
    static func selection(
        _ current: Set<MetadataField>?,
        afterUpdating metadata: AudioMetadata
    ) -> Set<MetadataField>? {
        switch metadata.processingState {
        case .processing:
            return current // 写完后仍要按原来的勾选处理剩余建议
        case .awaitingConfirmation:
            let available = Set(relevantFields(for: metadata))
            return available.isEmpty ? nil : (current ?? available).intersection(available)
        default:
            return nil
        }
    }

    /// 可在表格中直接编辑的列对应的字段，其余列返回 nil
    init?(editableColumn column: MetadataColumn) {
        switch column {
        case .title: self = .title
        case .artist: self = .artist
        case .album: self = .album
        case .genre: self = .genre
        case .year: self = .year
        default: return nil
        }
    }

    fileprivate func setOriginalValue(_ value: String?, on metadata: inout AudioMetadata) {
        switch self {
        case .title: metadata.originalTitle = value
        case .artist: metadata.originalArtist = value
        case .album: metadata.originalAlbum = value
        case .genre: metadata.originalGenre = value
        case .year: metadata.originalYear = value
        case .fileName: break // 文件名只能通过改名落盘，不属于标签
        }
    }
}

// MARK: - 落盘前的状态推导

extension AudioMetadata {
    /// 确认所选字段后的状态：所选建议成为正式标签，未选中的建议全部丢弃
    func confirming(_ fields: Set<MetadataField>) -> AudioMetadata {
        var confirmed = keepingSuggestions(fields)
        for field in fields {
            field.applySelection(to: &confirmed)
        }
        confirmed.processingState = .completed
        confirmed.error = nil
        return confirmed
    }

    /// 只留下所选字段的建议，其余丢弃
    func keepingSuggestions(_ fields: Set<MetadataField>) -> AudioMetadata {
        var kept = self
        for field in MetadataField.allCases where !fields.contains(field) {
            field.discardSuggestion(on: &kept)
        }
        return kept
    }

    /// 用户手动改写某个字段后的状态：以用户输入为准，丢弃该字段的 AI 建议，其余建议继续等待确认
    func editing(_ field: MetadataField, to value: String?) -> AudioMetadata {
        var edited = self
        field.setOriginalValue(value, on: &edited)
        field.discardSuggestion(on: &edited)
        if field == .title || field == .artist {
            // 建议文件名由旧的标题和艺术家拼成，已经与用户输入不符
            MetadataField.fileName.discardSuggestion(on: &edited)
        }
        edited.processingState = edited.hasEffectiveCorrections ? .awaitingConfirmation : .completed
        edited.error = nil
        return edited
    }
}

// MARK: - Status Badge

extension AudioMetadata.ProcessingState {
    var localizationKey: String {
        switch self {
        case .pending: return "state.pending"
        case .processing: return "state.processing"
        case .awaitingConfirmation: return "state.awaiting_confirmation"
        case .completed: return "state.completed"
        case .failed: return "state.failed"
        case .userModified: return "state.user_modified"
        }
    }
}

struct StatusBadge: View {
    let state: AudioMetadata.ProcessingState
    @EnvironmentObject var localizationManager: LocalizationManager

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: iconName)
            Text(localizationManager.string(state.localizationKey))
        }
        .font(.caption)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(backgroundColor)
        .foregroundColor(foregroundColor)
        .cornerRadius(4)
    }

    private var iconName: String {
        switch state {
        case .pending: return "clock"
        case .processing: return "hourglass"
        case .awaitingConfirmation: return "exclamationmark.circle"
        case .completed: return "checkmark.circle"
        case .failed: return "xmark.circle"
        case .userModified: return "pencil.circle"
        }
    }

    private var backgroundColor: Color {
        switch state {
        case .pending: return Color.gray.opacity(0.2)
        case .processing: return Color.blue.opacity(0.2)
        case .awaitingConfirmation: return Color.orange.opacity(0.2)
        case .completed: return Color.green.opacity(0.2)
        case .failed: return Color.red.opacity(0.2)
        case .userModified: return Color.orange.opacity(0.2)
        }
    }

    private var foregroundColor: Color {
        switch state {
        case .pending: return .gray
        case .processing: return .blue
        case .awaitingConfirmation: return .orange
        case .completed: return .green
        case .failed: return .red
        case .userModified: return .orange
        }
    }
}
