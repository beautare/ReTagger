//
//  URL+Extensions.swift
//  ReTagger
//
//  Extensions for URL
//

import Foundation

extension URL {
    /// 判断 URL 是否指向支持的音频文件
    nonisolated var isSupportedAudioFile: Bool {
        Constants.FileSystem.supportedAudioExtensions.contains(pathExtension.lowercased())
    }

    /// Check if URL is a directory
    nonisolated var isDirectory: Bool {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        return isDir.boolValue
    }

    /// Get file size in bytes
    nonisolated var fileSize: Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? Int64 else {
            return nil
        }
        return size
    }

    /// Check whether the URL is the same as or a descendant of a directory URL.
    func isSameOrDescendant(of directory: URL) -> Bool {
        let selfComponents = standardizedFileURL.pathComponents
        let directoryComponents = directory.standardizedFileURL.pathComponents

        guard directoryComponents.count <= selfComponents.count else {
            return false
        }

        return selfComponents.starts(with: directoryComponents)
    }
}
