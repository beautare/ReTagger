//
//  MetadataFieldStateTests.swift
//  ReTaggerTests
//
//  验证确认 AI 建议与手动编辑后的状态推导：只有用户认可的内容才会成为待写入的标签
//

import Testing
import Foundation
@testable import ReTagger

@MainActor
struct MetadataFieldStateTests {

    private func reviewedTrack() -> AudioMetadata {
        var track = AudioMetadata(
            filePath: URL(fileURLWithPath: "/Music/a.flac"),
            fileName: "a.flac",
            originalTitle: "old title",
            originalArtist: "the beatles",
            originalGenre: "Rock"
        )
        track.correctedTitle = "AI Title"
        track.correctedGenre = "AI Genre"
        track.suggestedFileName = "AI Title - the beatles.flac"
        track.processingState = .awaitingConfirmation
        return track
    }

    @Test func caseOnlyCorrectionIsShownForConfirmation() {
        var track = reviewedTrack()
        track.clearCorrections()
        track.correctedArtist = "The Beatles"

        #expect(track.hasEffectiveCorrections)
        #expect(MetadataField.relevantFields(for: track) == [.artist])
    }

    @Test func surroundingWhitespaceIsNotACorrection() {
        #expect(!AudioMetadata.hasMeaningfulChange(original: "The Beatles", corrected: " The Beatles "))
    }

    @Test func confirmingDropsUnselectedSuggestions() {
        let confirmed = reviewedTrack().confirming([.title])

        #expect(confirmed.originalTitle == "AI Title")
        #expect(confirmed.originalGenre == "Rock")
        #expect(!confirmed.hasEffectiveCorrections)
        #expect(confirmed.processingState == .completed)
    }

    @Test func manualEditWinsOverSuggestionAndKeepsTheOthersPending() {
        let edited = reviewedTrack().editing(.title, to: "User Title")

        #expect(edited.originalTitle == "User Title")
        #expect(edited.correctedTitle == nil)
        #expect(edited.suggestedFileName == nil)
        #expect(edited.originalGenre == "Rock")
        #expect(edited.correctedGenre == "AI Genre")
        #expect(edited.processingState == .awaitingConfirmation)
    }

    @Test func uncheckedSuggestionStaysUncheckedAfterEditingAnotherField() {
        var track = reviewedTrack()
        track.suggestedFileName = nil
        track.correctedAlbum = "AI Album"

        // 三条建议里取消勾选流派，再手动改标题
        let edited = track.editing(.title, to: "User Title")
        var writing = edited
        writing.processingState = .processing
        let whileWriting = MetadataField.selection([.title, .album], afterUpdating: writing)
        #expect(MetadataField.selection(whileWriting, afterUpdating: edited) == [.album])

        // 剩下的建议全都没勾选时，不能被当成“没选过”而重新全选
        #expect(MetadataField.selection([.title], afterUpdating: edited) == [])
        // 写入失败会回到编辑前的状态，勾选也要原样恢复
        #expect(MetadataField.selection(whileWriting, afterUpdating: track) == [.title, .album])
    }

    @Test func editingUnrelatedFieldKeepsSuggestedFileName() {
        let edited = reviewedTrack().editing(.genre, to: "Pop")
        #expect(edited.suggestedFileName == "AI Title - the beatles.flac")
    }
}
