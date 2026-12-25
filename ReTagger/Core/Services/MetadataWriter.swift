//
//  MetadataWriter.swift
//  ReTagger
//
//  抽象元数据写入后端，默认实现为 TagLibMetadataWriter。
//

import Foundation

@MainActor
protocol MetadataWriter {
    func write(_ metadata: AudioMetadata, to url: URL) async throws
}
