//
//  ConflictPlan.swift
//  ReTagger
//
//  确认写入前发现的同名曲目，以及用户为每首选的处理方式
//

import Foundation

/// 只描述打算怎么处理，不碰文件；真正落盘由 `MetadataReviewView.applyConflictPlan` 执行
struct ConflictPlan {
    enum Action {
        /// 写入勾选的建议并改名；已有文件则只改名
        case write
        /// 不改动
        case skip
        /// 移到废纸篓
        case trash
    }

    struct Entry: Identifiable, Equatable {
        let id: AudioMetadata.ID
        /// 有待确认的建议；false 表示列表或文件夹里已有的文件
        let isCandidate: Bool
        /// 勾选了的标签建议，不含文件名
        let tagFields: Set<MetadataField>
        let defaultAction: Action
        var action: Action
        /// 新文件名，不含扩展名
        var name: String
        var isWritten = false
        var failure: String?
    }

    struct Group: Identifiable {
        let id = UUID()
        let entryIDs: [AudioMetadata.ID]
        let title: String
        /// 组里有歌名和歌手都相同的曲目
        let isSameSong: Bool
    }

    /// 让一首曲目暂时不能按所选方式处理的问题
    enum Issue: Equatable {
        case emptyName
        case illegalCharacters
        case hiddenFile
        case nothingToWrite
        case nameTaken(by: String)
        case nothingKept
    }

    private(set) var groups: [Group] = []
    private(set) var entries: [AudioMetadata.ID: Entry] = [:]
    /// 整次处理都没能开始的原因
    var failure: String?

    // MARK: - 检测

    struct Detection {
        let plan: ConflictPlan
        /// 不会撞名的写入先后
        let writeOrder: [AudioMetadata.ID]
        /// 占着新名字、却还不在列表里的文件
        let untrackedFiles: [URL]
    }

    /// 找出写入 targets 时需要用户处理或留意的曲目：
    /// 会互相覆盖的（同一目录里的目标文件名相同），以及歌名和歌手都相同的待确认曲目。
    /// 两种关系连在一起的曲目归为一组，每首只出现一次
    static func detect(
        writing targets: Set<AudioMetadata.ID>,
        among files: [AudioMetadata],
        selections: [AudioMetadata.ID: Set<MetadataField>]
    ) -> Detection {
        let entries = files.map { file in
            Entry(file: file, selection: selections[file.id], isTarget: targets.contains(file.id))
        }
        let moves = zip(files, entries).map { $1.move(of: $0) }
        let rename = RenamePlan(moves)

        // 每组用组内第一首的位置代表
        var leaders = Array(files.indices)
        func leader(of index: Int) -> Int {
            leaders[index] == index ? index : leader(of: leaders[index])
        }
        func join(_ a: Int, _ b: Int) {
            let (first, second) = (leader(of: a), leader(of: b))
            leaders[max(first, second)] = min(first, second)
        }

        let positions = Dictionary(uniqueKeysWithValues: files.indices.map { (files[$0].id, $0) })
        for (id, rival) in rename.rivals {
            join(positions[id]!, positions[rival]!)
        }

        var songs: [[String]: [Int]] = [:]
        for index in files.indices where entries[index].isCandidate {
            let track = entries[index].preview(of: files[index])
            let key = [track.finalArtist, track.finalTitle].map {
                ($0 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            if !key.contains("") { songs[key, default: []].append(index) }
        }
        let sameSongs = songs.values.filter { $0.count > 1 }
        for tracks in sameSongs {
            tracks.dropFirst().forEach { join(tracks[0], $0) }
        }
        let sameSongIndices = Set(sameSongs.joined())

        var plan = ConflictPlan()
        let members = Dictionary(grouping: files.indices, by: leader).sorted { $0.key < $1.key }.map(\.value)
        for group in members where group.count > 1 {
            guard let writing = group.first(where: { entries[$0].action == .write }) else { continue }
            let song = group.first(where: sameSongIndices.contains).map { entries[$0].preview(of: files[$0]) }
            plan.groups.append(Group(
                entryIDs: group.map { files[$0].id },
                title: song.map { "\($0.finalArtist ?? "") - \($0.finalTitle ?? "")" }
                    ?? entries[writing].fileName(for: files[writing]),
                isSameSong: song != nil
            ))
            for index in group { plan.entries[files[index].id] = entries[index] }
        }
        // 会互相覆盖的排在前面
        let mustResolve = plan.groups.filter { $0.entryIDs.contains { rename.rivals[$0] != nil } }
        let mustResolveIDs = Set(mustResolve.map(\.id))
        plan.groups = mustResolve + plan.groups.filter { !mustResolveIDs.contains($0.id) }

        return Detection(
            plan: plan,
            writeOrder: rename.order.filter(targets.contains),
            untrackedFiles: moves.filter { rename.occupied.contains($0.id) }.compactMap(\.to)
        )
    }

    // MARK: - 检查

    /// 窗口里的曲目在列表中的最新状态；已经移出列表的不在其中
    func files(in currentFiles: [AudioMetadata]) -> [AudioMetadata.ID: AudioMetadata] {
        Dictionary(uniqueKeysWithValues: currentFiles.filter { entries[$0.id] != nil }.map { ($0.id, $0) })
    }

    /// 每首曲目现在不能处理的原因；全部没有问题才能应用
    func issues(in files: [AudioMetadata.ID: AudioMetadata]) -> [AudioMetadata.ID: Issue] {
        let rename = renamePlan(in: files)
        var issues: [AudioMetadata.ID: Issue] = [:]

        for (id, entry) in entries where entry.action == .write {
            guard let file = files[id] else { continue }
            if let issue = entry.nameIssue(for: file) {
                issues[id] = issue
            } else if entry.tagFields.isEmpty, entry.fileName(for: file) == file.fileName {
                issues[id] = .nothingToWrite
            } else if let rival = rename.rivals[id], let rivalFile = files[rival] {
                issues[id] = .nameTaken(by: rivalFile.fileName)
            } else if rename.occupied.contains(id) {
                issues[id] = .nameTaken(by: entry.fileName(for: file))
            }
        }

        for group in groups {
            let present = group.entryIDs.filter { files[$0] != nil }
            if present.allSatisfy({ entries[$0]?.action == .trash }) {
                present.forEach { issues[$0] = .nothingKept }
            }
        }
        return issues
    }

    private func renamePlan(in files: [AudioMetadata.ID: AudioMetadata]) -> RenamePlan {
        RenamePlan(groups.flatMap(\.entryIDs).compactMap { id in
            files[id].flatMap { entries[id]?.move(of: $0) }
        })
    }

    // MARK: - 用户的选择

    mutating func setAction(_ action: Action, for id: AudioMetadata.ID) {
        entries[id]?.action = action
        entries[id]?.failure = nil
    }

    mutating func setName(_ name: String, for id: AudioMetadata.ID) {
        entries[id]?.name = name
        entries[id]?.failure = nil
    }

    /// 全部保留：要移走的改回原来的选择，撞名的在文件名后加编号
    mutating func keepAll(in group: Group, files: [AudioMetadata.ID: AudioMetadata]) {
        for id in group.entryIDs where entries[id]?.action == .trash {
            setAction(entries[id]!.defaultAction, for: id)
        }

        let issues = issues(in: files)
        let clashing = group.entryIDs.filter {
            if case .nameTaken = issues[$0] { return true }
            return false
        }
        var taken = Set(entries.compactMap { id, entry in
            clashing.contains(id) ? nil : files[id].flatMap { entry.move(of: $0).to }.map(RenamePlan.pathKey)
        })
        for id in clashing {
            guard let file = files[id], let name = entries[id]?.name else { continue }
            let currentKey = RenamePlan.pathKey(file.filePath)
            for number in 1... {
                entries[id]?.name = number == 1 ? name : "\(name) (\(number))"
                guard let url = entries[id]?.move(of: file).to else { break }
                let key = RenamePlan.pathKey(url)
                if !taken.contains(key), key == currentKey || !FileManager.default.fileExists(atPath: url.path) {
                    taken.insert(key)
                    break
                }
            }
        }
    }

    // MARK: - 执行

    func filesToTrash(in files: [AudioMetadata.ID: AudioMetadata]) -> [AudioMetadata] {
        groups.flatMap(\.entryIDs).filter { entries[$0]?.action == .trash }.compactMap { files[$0] }
    }

    /// 要写入的曲目和字段，按不会撞名的先后排列。曲目的建议文件名已换成用户填的名字
    func writes(in files: [AudioMetadata.ID: AudioMetadata]) -> [(track: AudioMetadata, fields: Set<MetadataField>)] {
        renamePlan(in: files).order.compactMap { id in
            guard let entry = entries[id], entry.action == .write, var track = files[id] else { return nil }
            let fileName = entry.fileName(for: track)
            guard fileName != track.fileName else { return (track, entry.tagFields) }
            track.suggestedFileName = fileName
            return (track, entry.tagFields.union([.fileName]))
        }
    }

    /// 记下一首的写入结果，failure 为 nil 表示写好了
    mutating func recordWrite(of id: AudioMetadata.ID, failure: String?) {
        entries[id]?.failure = failure
        if failure == nil {
            entries[id]?.isWritten = true
            entries[id]?.action = .skip
        }
    }

    mutating func recordTrashFailure(of id: AudioMetadata.ID, _ failure: String) {
        entries[id]?.failure = failure
    }
}

// MARK: - 单首曲目

extension ConflictPlan.Entry {
    init(file: AudioMetadata, selection: Set<MetadataField>?, isTarget: Bool) {
        let isCandidate = file.processingState == .awaitingConfirmation
        let fields = isCandidate ? MetadataField.selectedFields(of: file, selection: selection) : []
        let suggestedName = fields.contains(.fileName) ? file.suggestedFileName : nil
        let action: ConflictPlan.Action = isTarget && !fields.isEmpty ? .write : .skip
        self.init(
            id: file.id,
            isCandidate: isCandidate,
            tagFields: fields.subtracting([.fileName]),
            defaultAction: action,
            action: action,
            name: Self.removingExtension(of: file, from: suggestedName ?? file.fileName)
        )
    }

    /// 完整的新文件名。扩展名始终沿用原文件的，用户只能改前面的部分
    func fileName(for file: AudioMetadata) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(Self.removingExtension(of: file, from: trimmed)).\(file.filePath.pathExtension)"
    }

    /// 写入后会是什么样：没勾选的建议不算
    func preview(of file: AudioMetadata) -> AudioMetadata {
        isCandidate ? file.keepingSuggestions(tagFields) : file
    }

    fileprivate func nameIssue(for file: AudioMetadata) -> ConflictPlan.Issue? {
        let name = Self.removingExtension(of: file, from: name.trimmingCharacters(in: .whitespacesAndNewlines))
        if name.isEmpty { return .emptyName }
        if name.contains(where: { "/:\\".contains($0) }) { return .illegalCharacters }
        if name.hasPrefix(".") { return .hiddenFile }
        return nil
    }

    fileprivate func move(of file: AudioMetadata) -> RenamePlan.Move {
        let destination: URL?
        switch action {
        case .write where nameIssue(for: file) == nil:
            destination = file.filePath.deletingLastPathComponent().appendingPathComponent(fileName(for: file))
        case .write, .skip:
            destination = file.filePath
        case .trash:
            destination = nil
        }
        return RenamePlan.Move(id: id, from: file.filePath, to: destination)
    }

    private static func removingExtension(of file: AudioMetadata, from name: String) -> String {
        let suffix = ".\(file.filePath.pathExtension)"
        return name.lowercased().hasSuffix(suffix.lowercased()) ? String(name.dropLast(suffix.count)) : name
    }
}
