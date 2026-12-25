//
//  ConflictPlanTests.swift
//  ReTaggerTests
//
//  验证同名曲目的检测、撞名判断和写入先后，不涉及真实文件
//

import Testing
import Foundation
@testable import ReTagger

@MainActor
struct ConflictPlanTests {

    private func track(_ path: String, title: String? = nil, renamedTo name: String? = nil) -> AudioMetadata {
        let url = URL(fileURLWithPath: "/ReTaggerTests-missing/\(path)")
        var track = AudioMetadata(
            filePath: url,
            fileName: url.lastPathComponent,
            originalTitle: "old \(path)",
            originalArtist: "Artist"
        )
        if title != nil || name != nil {
            track.correctedTitle = title
            track.suggestedFileName = name
            track.processingState = .awaitingConfirmation
        }
        return track
    }

    private func detect(
        _ files: [AudioMetadata],
        writing targets: [AudioMetadata]? = nil,
        selections: [AudioMetadata.ID: Set<MetadataField>] = [:]
    ) -> ConflictPlan.Detection {
        ConflictPlan.detect(writing: Set((targets ?? files).map(\.id)), among: files, selections: selections)
    }

    private func byID(_ files: [AudioMetadata]) -> [AudioMetadata.ID: AudioMetadata] {
        Dictionary(uniqueKeysWithValues: files.map { ($0.id, $0) })
    }

    // MARK: - 写入先后

    /// 01 要用 02 现在的名字，02 又要用 03 的：必须从 03 写起
    @Test func trackLeavingANameIsWrittenFirst() {
        let files = [
            track("A/01.flac", renamedTo: "02.flac"),
            track("A/02.flac", renamedTo: "03.flac"),
            track("A/03.flac", renamedTo: "04.flac")
        ]
        let detection = detect(files)
        #expect(detection.plan.groups.isEmpty)
        #expect(detection.writeOrder == files.reversed().map(\.id))
    }

    @Test func swappedNamesNeedTheUser() throws {
        let files = [track("A/01.flac", renamedTo: "02.flac"), track("A/02.flac", renamedTo: "01.flac")]
        let plan = detect(files).plan
        #expect(plan.groups.map(\.entryIDs) == [files.map(\.id)])
        #expect(plan.issues(in: byID(files)) == [
            files[0].id: .nameTaken(by: "02.flac"),
            files[1].id: .nameTaken(by: "01.flac")
        ])
    }

    /// 同一个文件夹写法不同（大小写、重音字符的编码、多余的“..”）也要认出是同一个名字
    @Test func folderSpellingDoesNotHideAClash() {
        let files = [
            track("Caf\u{E9}/01.flac", renamedTo: "Song.flac"),
            track("CAFE\u{301}/02.flac", renamedTo: "song.flac"),
            track("Other/../Caf\u{E9}/03.flac", renamedTo: "SONG.flac"),
            track("Other/04.flac", renamedTo: "Song.flac")
        ]
        #expect(detect(files).plan.groups.map(\.entryIDs) == [files.prefix(3).map(\.id)])
    }

    @Test func caseOnlyRenameIsNotAClash() {
        #expect(detect([track("A/song.flac", renamedTo: "Song.flac")]).plan.groups.isEmpty)
    }

    // MARK: - 分组

    /// 同一首歌的两个版本里，有一首的新名字又被第三个文件占着：三首都要显示出来
    @Test func fileHoldingTheNameJoinsTheGroup() throws {
        let files = [
            track("A/01.flac", title: "Song", renamedTo: "Song.flac"),
            track("A/Song.flac"),
            track("B/02.flac", title: "Song", renamedTo: "Song.flac")
        ]
        let plan = detect(files, writing: [files[0], files[2]]).plan
        let group = try #require(plan.groups.first)
        #expect(plan.groups.count == 1)
        #expect(group.entryIDs == files.map(\.id))
        #expect(group.title == "Artist - Song")
        #expect(plan.issues(in: byID(files)) == [files[0].id: .nameTaken(by: "Song.flac")])
        #expect(plan.entries[files[1].id]?.action == .skip)
    }

    @Test func sameSongInDifferentFoldersCanBeKept() {
        let files = ["A", "B"].map { track("\($0)/01.flac", title: "Song", renamedTo: "Song.flac") }
        let plan = detect(files).plan
        #expect(plan.groups.first?.isSameSong == true)
        #expect(plan.issues(in: byID(files)).isEmpty)
        #expect(plan.writes(in: byID(files)).count == 2)
    }

    /// 只确认了一首时，另一首同名的只是提醒，默认不写
    @Test func trackNotBeingConfirmedIsLeftAloneByDefault() {
        let files = ["A", "B"].map { track("\($0)/01.flac", title: "Song") }
        let plan = detect(files, writing: [files[0]]).plan
        #expect(plan.writes(in: byID(files)).map(\.track.id) == [files[0].id])
    }

    /// 没勾选的建议不会写入，不能当作撞名
    @Test func uncheckedSuggestionsDoNotClash() {
        let files = [track("A/01.flac", title: "One", renamedTo: "Song.flac"), track("A/02.flac", title: "Two", renamedTo: "Song.flac")]
        #expect(detect(files).plan.groups.count == 1)
        #expect(detect(files, selections: [files[0].id: [.title]]).plan.groups.isEmpty)
    }

    // MARK: - 用户的选择

    @Test func keepAllNumbersTheClashingNames() throws {
        let files = (1...3).map { track("A/0\($0).flac", title: "Title \($0)", renamedTo: "Song.flac") }
        var plan = detect(files).plan
        plan.setAction(.trash, for: files[2].id)
        plan.keepAll(in: try #require(plan.groups.first), files: byID(files))

        #expect(plan.issues(in: byID(files)).isEmpty)
        #expect(plan.filesToTrash(in: byID(files)).isEmpty)
        #expect(Set(plan.writes(in: byID(files)).map(\.track.suggestedFileName)) == ["Song.flac", "Song (2).flac", "Song (3).flac"])
    }

    @Test func extensionIsAlwaysKept() throws {
        let files = ["A", "B"].map { track("\($0)/01.FLAC", title: "Song", renamedTo: "Song.FLAC") }
        var plan = detect(files).plan
        #expect(plan.entries[files[0].id]?.name == "Song")
        for (name, expected) in [("My Song", "My Song.FLAC"), ("My Song.flac", "My Song.FLAC"), ("Vol. 1", "Vol. 1.FLAC")] {
            plan.setName(name, for: files[0].id)
            #expect(plan.writes(in: byID(files)).first { $0.track.id == files[0].id }?.track.suggestedFileName == expected)
        }
    }

    @Test func invalidNamesAreReported() {
        let files = ["A", "B"].map { track("\($0)/01.flac", title: "Song") }
        var plan = detect(files).plan
        let cases: [(String, ConflictPlan.Issue)] = [
            ("  ", .emptyName), (".flac", .emptyName), ("AC/DC", .illegalCharacters), ("...Baby", .hiddenFile)
        ]
        for (name, issue) in cases {
            plan.setName(name, for: files[0].id)
            #expect(plan.issues(in: byID(files)) == [files[0].id: issue])
        }
    }

    /// 建议全部没勾选的曲目：选了写入却没有内容可写时要说明，改了名字就能写
    @Test func trackWithNothingToWriteIsReported() {
        let files = ["A", "B"].map { track("\($0)/01.flac", title: "Song", renamedTo: "Song.flac") }
        let original = files.map { file -> AudioMetadata in
            var file = file
            file.originalTitle = "Song"
            return file
        }
        var plan = detect(original, writing: [original[0]], selections: [original[1].id: []]).plan
        #expect(plan.entries[original[1].id]?.action == .skip)

        plan.setAction(.write, for: original[1].id)
        #expect(plan.issues(in: byID(original)) == [original[1].id: .nothingToWrite])

        plan.setName("My Song", for: original[1].id)
        #expect(plan.issues(in: byID(original)).isEmpty)
        #expect(plan.writes(in: byID(original)).first { $0.track.id == original[1].id }?.fields == [.fileName])
    }

    @Test func atLeastOneTrackInAGroupIsKept() {
        let files = ["A", "B"].map { track("\($0)/01.flac", title: "Song") }
        var plan = detect(files).plan
        plan.setAction(.trash, for: files[0].id)
        #expect(plan.issues(in: byID(files)).isEmpty)
        plan.setAction(.trash, for: files[1].id)
        #expect(plan.issues(in: byID(files)) == [files[0].id: .nothingKept, files[1].id: .nothingKept])
    }

    /// 移走占着名字的那首之后，另一首就能用这个名字
    @Test func trashingTheHolderFreesTheName() {
        let files = [track("A/01.flac", renamedTo: "Song.flac"), track("A/Song.flac")]
        var plan = detect(files, writing: [files[0]]).plan
        #expect(!plan.issues(in: byID(files)).isEmpty)
        plan.setAction(.trash, for: files[1].id)
        #expect(plan.issues(in: byID(files)).isEmpty)
    }
}
