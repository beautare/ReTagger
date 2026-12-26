//
//  ConflictResolutionSheet.swift
//  ReTagger
//
//  同名歌曲处理窗口：先为每首选好处理方式，点“应用”后才统一改动文件
//

import SwiftUI

struct ConflictResolutionSheet: View {
    @Binding var plan: ConflictPlan
    @Binding var currentFiles: [AudioMetadata]
    @Binding var isPresented: Bool
    @Binding var isApplying: Bool
    let onApply: () -> Void

    @EnvironmentObject private var localizationManager: LocalizationManager
    @StateObject private var preview = InlineAudioPreview()
    @State private var hasEdits = false
    @State private var isConfirmingTrash = false

    var body: some View {
        let files = plan.files(in: currentFiles)
        let issues = isApplying ? [:] : plan.issues(in: files)

        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                LazyVStack(spacing: DesignSystem.Spacing.md) {
                    ForEach(plan.groups) { group in
                        ConflictGroupCard(
                            group: group,
                            plan: $plan,
                            files: files,
                            issues: issues,
                            isApplying: isApplying,
                            preview: preview
                        )
                    }
                }
                .padding(DesignSystem.Spacing.md)
            }
            Divider()
            footer(files: files, issues: issues)
        }
        .frame(width: 720, height: min(640, 170 + CGFloat(plan.groups.count * 70 + plan.entries.count * 120)))
        .onChange(of: plan.entries) { _ in hasEdits = true }
        .onChange(of: files.keys.contains(preview.activeFileID ?? UUID())) { isPresent in
            // 正在试听的文件被移走后，不能让声音脱离控件继续播放
            if !isPresent { preview.stop() }
        }
        .onDisappear { preview.stop() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.xxs) {
            Text(localizationManager.string("conflict.title", arguments: plan.groups.count))
                .font(DesignSystem.Typography.title3)
            Text(localizationManager.string("conflict.subtitle"))
                .font(DesignSystem.Typography.subheadline)
                .foregroundColor(DesignSystem.Colors.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(DesignSystem.Spacing.md)
    }

    private func footer(files: [AudioMetadata.ID: AudioMetadata], issues: [AudioMetadata.ID: ConflictPlan.Issue]) -> some View {
        let trash = plan.filesToTrash(in: files)
        let writeCount = plan.entries.values.filter { $0.action == .write && files[$0.id] != nil }.count

        return HStack(spacing: DesignSystem.Spacing.sm) {
            if isApplying {
                ProgressView().controlSize(.small)
                Text(localizationManager.string("conflict.applying"))
            } else if let failure = plan.failure {
                Text(failure).foregroundColor(DesignSystem.Colors.error)
            } else if !issues.isEmpty {
                Text(localizationManager.string("conflict.unresolved", arguments: issues.count))
                    .foregroundColor(DesignSystem.Colors.warning)
            } else {
                Text(localizationManager.string("conflict.summary", arguments: writeCount, trash.count))
                    .foregroundColor(DesignSystem.Colors.textSecondary)
            }

            Spacer()

            // 改过内容后 Esc 不再关闭窗口，免得误触丢掉已经选好的处理方式
            Button(localizationManager.string("common.cancel")) { isPresented = false }
                .keyboardShortcut(hasEdits ? nil : .cancelAction)
                .disabled(isApplying)
            // 不设回车快捷键：在输入框里按回车只是结束输入，不能直接改动文件
            Button(localizationManager.string("conflict.apply")) {
                if trash.isEmpty { apply() } else { isConfirmingTrash = true }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isApplying || !issues.isEmpty || writeCount + trash.count == 0)
        }
        .font(DesignSystem.Typography.subheadline)
        .padding(DesignSystem.Spacing.md)
        .alert(
            localizationManager.string("conflict.confirm_trash.title", arguments: trash.count),
            isPresented: $isConfirmingTrash
        ) {
            Button(localizationManager.string("common.cancel"), role: .cancel) {}
            Button(localizationManager.string("conflict.confirm_trash.action"), role: .destructive, action: apply)
        } message: {
            Text(localizationManager.string(
                "conflict.confirm_trash.message",
                arguments: trashList(trash) as NSString
            ))
        }
    }

    /// 确认框里列出要移走的文件。太多时只列前几个，总数在标题里
    private func trashList(_ files: [AudioMetadata]) -> String {
        let names = files.prefix(8).map { "\($0.filePath.deletingLastPathComponent().lastPathComponent)/\($0.fileName)" }
        return (names + (files.count > names.count ? ["…"] : [])).joined(separator: "\n")
    }

    private func apply() {
        preview.stop()
        onApply()
    }
}

// MARK: - 一组同名曲目

private struct ConflictGroupCard: View {
    let group: ConflictPlan.Group
    @Binding var plan: ConflictPlan
    let files: [AudioMetadata.ID: AudioMetadata]
    let issues: [AudioMetadata.ID: ConflictPlan.Issue]
    let isApplying: Bool
    @ObservedObject var preview: InlineAudioPreview

    @EnvironmentObject private var localizationManager: LocalizationManager

    private var isClashing: Bool {
        group.entryIDs.contains {
            if case .nameTaken = issues[$0] { return true }
            return false
        }
    }

    private var status: (key: String, color: Color) {
        if isClashing { return ("conflict.status.clashing", DesignSystem.Colors.warning) }
        if group.isSameSong { return ("conflict.status.same_song", DesignSystem.Colors.info) }
        return ("conflict.status.resolved", DesignSystem.Colors.success)
    }

    var body: some View {
        let members = group.entryIDs.compactMap { id in files[id] }
        let memberDetails = members.map { details(of: plan.entries[$0.id]?.preview(of: $0) ?? $0) }
        let varying = memberDetails.first.map { first in
            Set(first.indices.filter { index in memberDetails.contains { $0[index].value != first[index].value } })
        } ?? []

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DesignSystem.Spacing.xs) {
                Text(group.title)
                    .font(DesignSystem.Typography.bodyBold)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(group.title)
                Text(localizationManager.string(status.key))
                    .font(DesignSystem.Typography.caption)
                    .foregroundColor(status.color)
                    .fixedSize()
                    .padding(.horizontal, DesignSystem.Spacing.xs)
                    .padding(.vertical, DesignSystem.Spacing.xxxs)
                    .background(status.color.opacity(0.12))
                    .cornerRadius(DesignSystem.CornerRadius.xs)
                Spacer()
                if isClashing || group.entryIDs.contains(where: { plan.entries[$0]?.action == .trash }) {
                    Button(localizationManager.string("conflict.keep_all")) {
                        plan.keepAll(in: group, files: files)
                    }
                    .controlSize(.small)
                    .help(localizationManager.string("conflict.keep_all.help"))
                    .disabled(isApplying)
                }
            }
            .padding(.horizontal, DesignSystem.Spacing.sm)
            .padding(.vertical, DesignSystem.Spacing.xs)
            .background(DesignSystem.Colors.backgroundSecondary)

            ForEach(Array(zip(members, memberDetails)), id: \.0.id) { file, details in
                Divider()
                ConflictRow(
                    file: file,
                    plan: $plan,
                    details: details,
                    varyingDetails: varying,
                    issue: issues[file.id],
                    isApplying: isApplying,
                    preview: preview
                )
            }
        }
        .background(DesignSystem.Colors.backgroundElevated)
        .cornerRadius(DesignSystem.CornerRadius.md)
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                .stroke(isClashing ? DesignSystem.Colors.warning.opacity(0.6) : DesignSystem.Colors.border)
        )
    }

    private func details(of file: AudioMetadata) -> [ConflictRow.Detail] {
        [
            ("column.title", file.finalTitle),
            ("column.artist", file.finalArtist),
            ("column.album", file.finalAlbum),
            ("column.year", file.finalYear),
            ("column.duration", file.durationDisplay),
            ("column.filesize", file.fileSizeDisplay),
            ("column.bitrate", file.bitrateDisplay)
        ].map { key, value in
            ConflictRow.Detail(
                label: localizationManager.string(key),
                value: value.flatMap { $0.isEmpty ? nil : $0 } ?? "—"
            )
        }
    }
}

// MARK: - 一首曲目

private struct ConflictRow: View {
    struct Detail {
        let label: String
        let value: String
    }

    let file: AudioMetadata
    @Binding var plan: ConflictPlan
    let details: [Detail]
    /// 组内各首不一样的信息，突出显示方便比较
    let varyingDetails: Set<Int>
    let issue: ConflictPlan.Issue?
    let isApplying: Bool
    @ObservedObject var preview: InlineAudioPreview

    @EnvironmentObject private var coordinator: AppCoordinator
    @EnvironmentObject private var localizationManager: LocalizationManager

    var body: some View {
        if let entry = plan.entries[file.id] {
            HStack(alignment: .top, spacing: DesignSystem.Spacing.sm) {
                playButton
                VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                    HStack(alignment: .top, spacing: DesignSystem.Spacing.sm) {
                        identity(entry)
                            .opacity(entry.action == .trash ? 0.6 : 1)
                        Spacer(minLength: 0)
                        actionControl(entry)
                    }
                    if entry.action == .write {
                        nameEditor
                    }
                    detailText
                        .font(DesignSystem.Typography.caption)
                        .fixedSize(horizontal: false, vertical: true)
                        .opacity(entry.action == .trash ? 0.6 : 1)
                    if let message = entry.failure ?? issue.map(describe) {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.error)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if preview.activeFileID == file.id, preview.duration > 0 {
                        PreviewSlider(preview: preview, clock: preview.clock)
                    }
                }
            }
            .padding(DesignSystem.Spacing.sm)
        }
    }

    private var playButton: some View {
        let isPlaying = preview.activeFileID == file.id && preview.isPlaying
        return Button {
            preview.togglePlayPause(for: file, coordinator: coordinator)
        } label: {
            Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                .font(.title2)
                .foregroundColor(isPlaying ? DesignSystem.Colors.primary : DesignSystem.Colors.textSecondary)
        }
        .buttonStyle(.plain)
        .disabled(isApplying)
        .help(localizationManager.string(isPlaying ? "conflict.preview.pause" : "conflict.preview.play"))
    }

    /// 磁盘上现在的文件名和所在文件夹
    private func identity(_ entry: ConflictPlan.Entry) -> some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.xxxs) {
            HStack(spacing: DesignSystem.Spacing.xs) {
                Text(file.fileName)
                    .font(DesignSystem.Typography.bodyBold)
                    .strikethrough(entry.action == .trash)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !entry.isCandidate {
                    Text(localizationManager.string("conflict.label.existing"))
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                        .fixedSize()
                }
            }
            Label(folderPath, systemImage: "folder")
                .font(DesignSystem.Typography.caption)
                .foregroundColor(DesignSystem.Colors.textSecondary)
                .lineLimit(1)
                .truncationMode(.head)
        }
        .help(file.filePath.path)
    }

    /// 从工作区目录开始的文件夹路径
    private var folderPath: String {
        let folder = file.filePath.deletingLastPathComponent().standardizedFileURL
        guard let root = coordinator.workspaceDirectories.first(where: { folder.isSameOrDescendant(of: $0) }) else {
            return folder.path
        }
        let parents = root.standardizedFileURL.deletingLastPathComponent().pathComponents.count
        return folder.pathComponents.dropFirst(parents).joined(separator: " / ")
    }

    @ViewBuilder
    private func actionControl(_ entry: ConflictPlan.Entry) -> some View {
        if entry.isWritten {
            Label(localizationManager.string("conflict.status.written"), systemImage: "checkmark.circle.fill")
                .font(DesignSystem.Typography.subheadline)
                .foregroundColor(DesignSystem.Colors.success)
        } else if file.processingState == .processing {
            ProgressView().controlSize(.small)
        } else {
            Picker(file.fileName, selection: Binding(
                get: { entry.action },
                set: { plan.setAction($0, for: file.id) }
            )) {
                Text(localizationManager.string(entry.isCandidate ? "conflict.action.write" : "conflict.action.rename"))
                    .tag(ConflictPlan.Action.write)
                Text(localizationManager.string(entry.isCandidate ? "conflict.action.skip" : "conflict.action.leave"))
                    .tag(ConflictPlan.Action.skip)
                Text(localizationManager.string("common.move_to_trash"))
                    .tag(ConflictPlan.Action.trash)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .disabled(isApplying)
        }
    }

    private var nameEditor: some View {
        HStack(spacing: DesignSystem.Spacing.xxs) {
            Text(localizationManager.string("conflict.new_filename"))
                .foregroundColor(DesignSystem.Colors.textSecondary)
            TextField(localizationManager.string("conflict.new_filename"), text: Binding(
                get: { plan.entries[file.id]?.name ?? "" },
                set: { plan.setName($0, for: file.id) }
            ))
            .textFieldStyle(.roundedBorder)
            .disabled(isApplying)
            Text(".\(file.filePath.pathExtension)")
                .foregroundColor(DesignSystem.Colors.textSecondary)
        }
        .font(DesignSystem.Typography.subheadline)
    }

    private var detailText: Text {
        details.indices.reduce(Text("")) { text, index in
            let varies = varyingDetails.contains(index)
            return text
                + Text(index == 0 ? "" : "   ")
                + Text("\(details[index].label) ").foregroundColor(DesignSystem.Colors.textSecondary)
                + Text(details[index].value)
                    .fontWeight(varies ? .semibold : .regular)
                    .foregroundColor(varies ? DesignSystem.Colors.warning : DesignSystem.Colors.textPrimary)
        }
    }

    private func describe(_ issue: ConflictPlan.Issue) -> String {
        switch issue {
        case .emptyName: return localizationManager.string("conflict.issue.empty_name")
        case .illegalCharacters: return localizationManager.string("conflict.issue.illegal_characters")
        case .hiddenFile: return localizationManager.string("conflict.issue.hidden_file")
        case .nothingToWrite: return localizationManager.string("conflict.issue.nothing_to_write")
        case .nameTaken(let name): return localizationManager.string("conflict.issue.name_taken", arguments: name as NSString)
        case .nothingKept: return localizationManager.string("conflict.issue.nothing_kept")
        }
    }
}

// MARK: - 试听进度

private struct PreviewSlider: View {
    let preview: InlineAudioPreview
    @ObservedObject var clock: InlinePreviewClock

    @EnvironmentObject private var localizationManager: LocalizationManager
    /// 拖动中的试听位置，松手才真正跳转，免得每动一下都重新排程
    @State private var draggedTime: TimeInterval?

    var body: some View {
        Slider(
            value: Binding(get: { draggedTime ?? clock.time }, set: { draggedTime = $0 }),
            in: 0...preview.duration
        ) { isDragging in
            guard !isDragging, let time = draggedTime else { return }
            preview.seek(to: time)
            draggedTime = nil
        }
        .controlSize(.mini)
        .help(localizationManager.string("conflict.preview.seek"))
    }
}
