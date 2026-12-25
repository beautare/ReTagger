//
//  AITaggingRun.swift
//  ReTagger
//
//  一次 AI 打标签的进度
//

import Foundation

struct AITaggingRun: Equatable {
    let total: Int
    /// 已经返回的曲目数，包括失败的
    var completed = 0
    var isStopping = false

    var progress: Double { Double(completed) / Double(total) }

    /// 只有一批时没有中间进度，也没有可以停下的后续批次
    var hasMultipleBatches: Bool { total > Constants.Batch.size }

    /// 最后一批提交后就没有可停的了
    var canStop: Bool { !isStopping && total - completed > Constants.Batch.size }
}
