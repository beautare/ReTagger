//
//  AudioFixture.swift
//  ReTaggerTests
//
//  测试用的真实音频样本：每个样本都带有 title=old title、album=abbey road、genre=Rock、
//  date=2003-05-12；FLAC 样本有两个 ARTIST（the beatles、billy preston），其余为 the beatles
//

import AVFoundation
@testable import ReTagger

enum AudioFixture {
    private final class BundleToken {}

    /// 新建一个独立的临时目录，调用方负责删除
    static func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReTaggerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @discardableResult
    static func copy(_ fileExtension: String = "flac", to url: URL) throws -> URL {
        let source = Bundle(for: BundleToken.self).url(forResource: "tagged", withExtension: fileExtension)!
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: url)
        return url
    }

    /// 生成一段静音 WAV。内置样本只有 0.3 秒，加载后立刻被播放器读完，不能用来验证播放位置
    static func makeSilentWAV(seconds: Double, at url: URL) throws {
        let sampleRate = 8000.0
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16
        ])
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(seconds * sampleRate))!
        buffer.frameLength = buffer.frameCapacity
        try file.write(from: buffer)
    }

    /// 生成一个不带标签的最小 DSF（DSD）文件：系统不能播放，但可以读写标签
    static func makeDSF(at url: URL) throws {
        func bytes<T: FixedWidthInteger>(_ value: T) -> Data {
            withUnsafeBytes(of: value.littleEndian) { Data($0) }
        }
        let channels: UInt32 = 2, blockSize: UInt32 = 4096
        let samples = Data(repeating: 0x69, count: Int(channels * blockSize))

        var format = Data("fmt ".utf8) + bytes(UInt64(52))
        for value in [1, 0, 2, channels, 2_822_400, 1] { format += bytes(value) }
        format += bytes(UInt64(blockSize) * 8) + bytes(blockSize) + bytes(UInt32(0))
        let audio = Data("data".utf8) + bytes(UInt64(12 + samples.count)) + samples
        let header = Data("DSD ".utf8) + bytes(UInt64(28)) + bytes(UInt64(28 + format.count + audio.count)) + bytes(UInt64(0))
        try (header + format + audio).write(to: url)
    }
}

/// 临时工作区与协调器，files 为相对路径。协调器会把最近目录等写入应用设置，测试结束后还原。
/// backendURL 默认指向不通的本机端口，请求也只带测试令牌，不会碰到真实后端和账号
@MainActor
func withAudioWorkspace(
    _ files: [String],
    backendURL: String = "http://127.0.0.1:9",
    _ body: (AppCoordinator, URL) async throws -> Void
) async throws {
    let defaultsKeys = ["ReTagger.AppSettings", "lastPlayingTrackTime", "vip.retagger.deviceToken"]
    let savedDefaults = defaultsKeys.map { UserDefaults.standard.object(forKey: $0) }
    let root = try AudioFixture.makeTemporaryDirectory()
    defer {
        for (key, value) in zip(defaultsKeys, savedDefaults) {
            UserDefaults.standard.set(value, forKey: key)
        }
        try? FileManager.default.removeItem(at: root)
    }

    let workspace = root.appendingPathComponent("Music", isDirectory: true)
    for file in files {
        try AudioFixture.copy(to: workspace.appendingPathComponent(file))
    }
    let backup = root.appendingPathComponent("Backup", isDirectory: true)
    try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)

    UserDefaults.standard.set("test-token", forKey: "vip.retagger.deviceToken")
    var settings = AppSettings()
    settings.backendURL = backendURL
    settings.restoreDirectoryOnLaunch = false
    settings.backupLocation = backup.path

    let coordinator = AppCoordinator(settings: settings)
    coordinator.workspaceDirectories = [workspace]
    _ = try await coordinator.loadMetadata(for: workspace, includeSubdirectories: true)
    try await body(coordinator, workspace)
    coordinator.metadataCacheService.clearAll()
}

extension URL {
    /// 文件原始字节里是否包含指定文本，用于核对 TagLib 简单接口读不出来的标签内容
    func rawBytesContain(_ text: String) throws -> Bool {
        try Data(contentsOf: self).range(of: Data(text.utf8)) != nil
    }
}
