import SwiftUI

/// 会话列表只显示已计时的输出。柱高按当前行的峰值缩放，区间平均速度仍由表格单独显示。
struct SessionSpeedBars: View {
    let samples: [Double]

    var body: some View {
        Canvas { context, size in
            for bar in SessionSpeedBarLayout.bars(samples: samples, size: size) {
                let radius = min(bar.frame.width, bar.frame.height) / 2
                context.fill(Path(roundedRect: bar.frame, cornerRadius: radius),
                             with: .color(Color.brand.opacity(bar.opacity)))
            }
        }
        .accessibilityHidden(true)
    }
}

enum SessionSpeedBarLayout {
    struct Bar {
        let frame: CGRect
        let opacity: Double
    }

    private static let pairs = 7
    private static let capacity = 2 * pairs + 1

    /// 与 UsageStore 的样本口径一致。密集时按时序保留每段的波峰、波谷及最后一次实测值。
    static func displayedSamples(_ samples: [Double]) -> [Double] {
        let values = samples.filter { $0.isFinite && $0 > 0 }
        guard values.count > capacity else { return values }
        let last = values.count - 1
        var result: [Double] = []
        result.reserveCapacity(capacity)
        for index in 0..<pairs {
            let start = index * last / pairs
            let end = (index + 1) * last / pairs
            var low = start, high = start
            for i in (start + 1)..<end {
                if values[i] < values[low] { low = i }
                if values[i] >= values[high] { high = i }
            }
            result.append(values[min(low, high)])
            result.append(values[max(low, high)])
        }
        result.append(values[last])
        return result
    }

    static func bars(samples: [Double], size: CGSize) -> [Bar] {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return [] }
        let values = displayedSamples(samples)
        guard let peak = values.max() else { return [] }
        // 固定槽宽，最近的样本靠右。样本不足时左侧留白，不填充占位柱。
        let step = min(5, size.width / CGFloat(capacity))
        let width = step * 0.6
        let right = size.width - (size.width - CGFloat(capacity) * step) / 2 - (step - width) / 2
        let inset = min(1, size.height * 0.1)
        let available = size.height - 2 * inset
        return values.enumerated().map { index, value in
            let age = values.count - 1 - index
            let height = min(available, max(1.5, available * (value / peak)))
            let frame = CGRect(x: right - width - CGFloat(age) * step, y: size.height - inset - height,
                               width: width, height: height)
            return Bar(frame: frame, opacity: 1 - 0.48 * Double(age) / Double(capacity - 1))
        }
    }
}
