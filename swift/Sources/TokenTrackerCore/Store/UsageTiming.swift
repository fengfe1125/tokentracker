//
//  UsageTiming.swift
//  TokenTrackerCore
//
//  Token 输出速度（tok/s）与首帧延迟（TTFT）的口径校验与扫描游标版本。
//  严格区分 exact / derived / unavailable（""），过滤时钟抖动与跨暂停异常间隔。
//

import Foundation

public enum UsageTiming {
    /// 计时解析器版本；升级后对支持计时提取的扫描器自动触发一次增量补回填，不改动已有 Token 与费用。
    public static let parserVersion = 1

    /// 单次生成最短有效时长（毫秒），避免极短/时钟抖动导致上万 tok/s 假峰值。
    public static let minDurationMs: Int64 = 50

    /// 单次 LLM 响应最长合理生成时长（10 分钟）。
    public static let maxDurationMs: Int64 = 600_000

    /// 单次请求最长合理首帧延迟（5 分钟）。
    public static let maxTtftMs: Int64 = 300_000

    /// 输出速度合理上限（tok/s），过滤异常时间戳。
    public static let maxPlausibleTokensPerSecond: Double = 2_500

    public struct Sanitized: Equatable, Sendable {
        public var durationMs: Int64?
        public var ttftMs: Int64?
        public var quality: String

        public init(durationMs: Int64? = nil, ttftMs: Int64? = nil, quality: String = "") {
            self.durationMs = durationMs
            self.ttftMs = ttftMs
            self.quality = quality
        }
    }

    /// 按口径校验并裁剪单条事件的生成时长与首帧延迟。
    /// - Parameters:
    ///   - durationMs: 输出生成耗时（若有 TTFT 则为首字至结束，否则为端到端总耗时）。
    ///   - ttftMs: 首帧/首字延迟（毫秒）。
    ///   - outputTokens: 该事件的输出 Token 数。
    ///   - quality: `"exact"` 或 `"derived"`。
    public static func sanitize(durationMs: Int64?, ttftMs: Int64?,
                                outputTokens: Int64, quality: String) -> Sanitized {
        var validDuration: Int64?
        if let durationMs, durationMs >= minDurationMs, durationMs <= maxDurationMs {
            if outputTokens > 0 {
                let speed = Double(outputTokens) * 1000.0 / Double(durationMs)
                if speed <= maxPlausibleTokensPerSecond {
                    validDuration = durationMs
                }
            } else {
                validDuration = durationMs
            }
        }
        var validTtft: Int64?
        if let ttftMs, ttftMs > 0, ttftMs <= maxTtftMs {
            validTtft = ttftMs
        }
        let effectiveQuality: String
        if validDuration != nil || validTtft != nil {
            effectiveQuality = (quality == "exact" || quality == "derived") ? quality : "derived"
        } else {
            effectiveQuality = ""
        }
        return Sanitized(durationMs: validDuration, ttftMs: validTtft, quality: effectiveQuality)
    }

    public static func needsBackfill(_ cursor: [String: Any]) -> Bool {
        (cursor["timing_parser_version"] as? NSNumber)?.intValue != parserVersion
    }

    public static func markCurrent(_ cursor: inout [String: Any]) {
        cursor["timing_parser_version"] = parserVersion
    }
}
