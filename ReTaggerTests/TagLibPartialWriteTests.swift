//
//  TagLibPartialWriteTests.swift
//  ReTaggerTests
//
//  验证写标签时只改动有变化的字段，完整日期与多值艺术家不会被顺带改写
//

import Testing
import Foundation
@testable import ReTagger

@MainActor
struct TagLibPartialWriteTests {

    @Test(arguments: ["flac", "mp3", "m4a", "wav", "ogg"])
    func changingTitleKeepsFullDate(fileExtension: String) async throws {
        let directory = try AudioFixture.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try AudioFixture.copy(fileExtension, to: directory.appendingPathComponent("a.\(fileExtension)"))
        let service = MetadataService()

        var metadata = try await service.readMetadata(from: url)
        #expect(metadata.originalYear == "2003")
        metadata.correctedTitle = "New Title"
        try await service.writeMetadata(metadata, to: url)

        #expect(try await service.readMetadata(from: url).originalTitle == "New Title")
        #expect(try url.rawBytesContain("2003-05-12"))
    }

    @Test func changingTitleKeepsEveryArtist() async throws {
        let directory = try AudioFixture.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try AudioFixture.copy(to: directory.appendingPathComponent("a.flac"))
        let service = MetadataService()

        var metadata = try await service.readMetadata(from: url)
        metadata.correctedTitle = "New Title"
        try await service.writeMetadata(metadata, to: url)

        #expect(try url.rawBytesContain("ARTIST=the beatles"))
        #expect(try url.rawBytesContain("ARTIST=billy preston"))
    }

    /// 桥接层返回的错误对象曾在返回前就被释放，目录里有损坏文件时应用会闪退
    @Test func corruptedFilesAreReportedAsFailed() async throws {
        let directory = try AudioFixture.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = (0..<200).map { directory.appendingPathComponent("\($0).flac") }
        for url in urls {
            try Data("not audio".utf8).write(to: url)
        }

        let metadata = try await MetadataService().batchReadMetadata(from: urls)
        #expect(metadata.count == urls.count)
        #expect(metadata.allSatisfy { $0.processingState == .failed })
    }

    @Test func changedYearAndClearedFieldAreWritten() async throws {
        let directory = try AudioFixture.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try AudioFixture.copy(to: directory.appendingPathComponent("a.flac"))
        let service = MetadataService()

        var metadata = try await service.readMetadata(from: url)
        metadata.originalYear = "1969"
        metadata.originalGenre = nil
        try await service.writeMetadata(metadata, to: url)

        let written = try await service.readMetadata(from: url)
        #expect(written.originalYear == "1969")
        #expect(written.originalGenre == nil)
    }
}
