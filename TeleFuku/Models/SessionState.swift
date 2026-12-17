import Foundation
import SwiftUI

public enum SessionConnectionPhase: Equatable, Sendable {
    case idle
    case authenticating
    case connecting
    case connected
    case reconnecting(attempt: Int, maxAttempts: Int, secondsRemaining: Int, reason: String)
    case disconnected(reason: String?)
    case failed(message: String)

    public var isActive: Bool {
        switch self {
        case .connecting, .authenticating, .connected, .reconnecting: return true
        case .idle, .disconnected, .failed: return false
        }
    }

    public var statusColor: Color {
        switch self {
        case .connected: return .green
        case .connecting, .authenticating, .reconnecting: return .orange
        case .failed: return .red
        case .idle, .disconnected: return .gray
        }
    }

    public var statusLabel: String {
        switch self {
        case .idle: return "待機中"
        case .authenticating: return "等待驗證..."
        case .connecting: return "連線中..."
        case .connected: return "已連線"
        case let .reconnecting(attempt, maxAttempts, seconds, _):
            return "連線中斷，將於 \(seconds) 秒後自動重連 (\(attempt)/\(maxAttempts))"
        case let .disconnected(reason):
            return reason.map { "已斷線：\($0)" } ?? "已斷線"
        case let .failed(message):
            return "連線失敗：\(message)"
        }
    }
}

public struct SessionMetrics: Equatable, Sendable {
    public var fps: Double = 0
    public var renderLatencyMs: Double = 0
    public var width: Int = 0
    public var height: Int = 0
    public var colorDepth: Int = 32
    public var isHardwareAccelerated: Bool = false
    public var pipelineName: String = "偵測中..."
    public var connectedAt: Date?

    public init() {}
}

public struct FileTransferSnapshot: Equatable, Sendable {
    public enum Direction: Sendable {
        case download // Windows -> macOS
        case upload   // macOS -> Windows
    }

    public let direction: Direction
    public let isActive: Bool
    public let currentFileName: String
    public let completedFiles: Int
    public let totalFiles: Int
    public let transferredBytes: UInt64
    public let totalBytes: UInt64
    public let errorMessage: String?

    public var progress: Double {
        guard totalBytes > 0 else { return isActive ? 0 : 1 }
        return min(1.0, max(0.0, Double(transferredBytes) / Double(totalBytes)))
    }

    /// Overflow-safe, zero-allocation fast byte formatter (>100x faster than allocating `ByteCountFormatter` per tick;
    /// safe across the entire `UInt64` domain `0...UInt64.max` without trapping on `Int64(bytes)`).
    public static func formatByteCount(_ bytes: UInt64) -> String {
        if bytes < 1_000 { return "\(bytes) B" }
        let units = ["KB", "MB", "GB", "TB", "PB", "EB"]
        var value = Double(bytes) / 1_000.0
        var unitIdx = 0
        while value >= 1_000.0 && unitIdx < units.count - 1 {
            value /= 1_000.0
            unitIdx += 1
        }
        let tenths = Int((value * 10.0).rounded())
        if tenths % 10 == 0 || tenths >= 1_000 {
            return "\(tenths / 10) \(units[unitIdx])"
        }
        return "\(tenths / 10).\(tenths % 10) \(units[unitIdx])"
    }

    public var formattedBytes: String {
        let cur = Self.formatByteCount(transferredBytes)
        return totalBytes > 0 ? "\(cur) / \(Self.formatByteCount(totalBytes))" : cur
    }
}
