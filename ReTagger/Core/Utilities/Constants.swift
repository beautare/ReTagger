//
//  Constants.swift
//  ReTagger
//
//  Application constants
//

import Foundation

enum Constants {
    // MARK: - API

    enum API {
        // 元数据处理端点
        static let metadataProcess = "/api/v1/metadata/process"
        static let deviceToken = "/api/v1/tokens/device"

        // 超时配置
        nonisolated static let defaultTimeout: TimeInterval = 30
        nonisolated static let metadataProcessingTimeout: TimeInterval = 180  // 3分钟（处理大批量时）

        // 客户端来源标识
        static let registrationSource = "retagger"
        static let registrationSourceHeader = "RegistrationSource"
    }

    // MARK: - File System

    enum FileSystem {
        nonisolated static let supportedAudioExtensions: Set<String> = AudioFormatSupport.supportedExtensions
    }

    // MARK: - Batch Processing

    enum Batch {
        /// AI 打标签每次请求的曲目数，后端默认每次最多接受 50 首
        static let size = 20
    }
}
