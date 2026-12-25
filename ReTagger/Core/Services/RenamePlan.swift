//
//  RenamePlan.swift
//  ReTagger
//
//  一批曲目一起改名时的撞名判断与写入先后
//

import Foundation

/// 判断一批曲目改名、移走之后谁会和谁撞名，并排出不会撞上“还没让出来的名字”的写入先后
struct RenamePlan {
    struct Move {
        let id: AudioMetadata.ID
        let from: URL
        /// 最终位置：不改名的与 from 相同，要移走的为 nil
        let to: URL?
    }

    /// 撞名的曲目 → 和它争同一个名字的另一首
    private(set) var rivals: [AudioMetadata.ID: AudioMetadata.ID] = [:]
    /// 新名字被 moves 以外的文件占着的曲目
    private(set) var occupied: Set<AudioMetadata.ID> = []
    /// 写入先后：要用别人现在的名字，就排在对方后面
    private(set) var order: [AudioMetadata.ID] = []

    init(
        _ moves: [Move],
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) {
        // 整理路径要查磁盘，大曲库里逐首做会卡住界面：同一个文件夹只整理一次，不改名的只算一遍
        var folderKeys: [Substring: String] = [:]
        func key(_ url: URL) -> String {
            let path = url.path
            let nameStart = path.index(after: path.lastIndex(of: "/")!)
            let folder = path[..<nameStart]
            let folderKey = folderKeys[folder] ?? Self.pathKey(url.deletingLastPathComponent())
            folderKeys[folder] = folderKey
            return "\(folderKey)/\(Self.normalized(path[nameStart...]))"
        }
        let currentKeys = moves.map { key($0.from) }
        let finalKeys = zip(moves, currentKeys).map { move, currentKey in
            move.to.map { $0 == move.from ? currentKey : key($0) }
        }
        let holders = Dictionary(zip(currentKeys, moves.indices), uniquingKeysWith: { first, _ in first })

        var claims: [String: [Int]] = [:]
        for (index, key) in finalKeys.enumerated() {
            if let key { claims[key, default: []].append(index) }
        }
        for claimants in claims.values where claimants.count > 1 {
            for index in claimants {
                rivals[moves[index].id] = moves[index == claimants[0] ? claimants[1] : claimants[0]].id
            }
        }

        var waitsFor: [Int: Int] = [:]
        for (index, move) in moves.enumerated() {
            guard let destination = move.to, let key = finalKeys[index], key != currentKeys[index] else { continue }
            if let holder = holders[key] {
                // 占着名字的那首也要改名：等它先让出来
                if let next = finalKeys[holder], next != key { waitsFor[index] = holder }
            } else if fileExists(destination) {
                occupied.insert(move.id)
            }
        }

        var placed: Set<Int> = []
        for start in moves.indices {
            var chain: [Int] = []
            var cursor: Int? = start
            while let index = cursor, !placed.contains(index), !chain.contains(index) {
                chain.append(index)
                cursor = waitsFor[index]
            }
            // 首尾相接（几首互换名字）时谁也没法先写，按撞名处理
            if let index = cursor, let loopStart = chain.firstIndex(of: index) {
                for member in chain[loopStart...] {
                    rivals[moves[member].id] = moves[waitsFor[member]!].id
                }
            }
            placed.formUnion(chain)
            order += chain.reversed().map { moves[$0].id }
        }
    }

    /// 判断两个路径是否同名的键：APFS 默认不分大小写，外部文件又常见 NFC/NFD 混杂，统一成 NFD + 小写再比较
    nonisolated static func pathKey(_ url: URL) -> String {
        normalized(url.standardizedFileURL.path)
    }

    nonisolated private static func normalized(_ text: some StringProtocol) -> String {
        text.decomposedStringWithCanonicalMapping.lowercased()
    }
}
