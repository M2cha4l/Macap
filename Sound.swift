import Foundation

/// Look-ahead peak limiter for the sound boost. It turns loud passages down smoothly instead of cutting their tops
/// off, and leaves quiet ones at the full boost. All channels share one gain, so the stereo image stays put.
/// Output is the input `lookahead` samples later, never above `ceiling`.
struct Limiter {
    static let lookaheadMs = 5.0, releaseMs = 300.0
    let channels: Int, lookahead: Int
    private let window: Int                 // lookahead + 1: every gain in the average has already seen the sample it is applied to
    private let release: Double
    private let levelUp: Float, levelDown: Float
    private var level: Float = 0            // slow loudness: a source that stays loud gets less boost, so its dynamics survive
    private var delay: [Float]              // the last `window` boosted frames, interleaved
    private var smooth: [Double]            // the last `window` held gains, averaged below
    private var sum: Double
    private var held = 1.0
    private var minGain: [Double], minAt: [Int]   // sliding minimum: a monotonic queue in a ring
    private var head = 0, count = 0
    private var pos = 0

    init(sampleRate: Double, channels: Int) {
        self.channels = channels
        lookahead = max(1, Int(sampleRate * Self.lookaheadMs / 1000))
        window = lookahead + 1
        release = 1 - exp(-1000 / (Self.releaseMs * sampleRate))
        levelUp = Float(1 - exp(-1 / (0.05 * sampleRate)))
        levelDown = Float(1 - exp(-1 / (8 * sampleRate)))
        delay = [Float](repeating: 0, count: window * channels)
        smooth = [Double](repeating: 1, count: window)
        sum = Double(window)
        minGain = [Double](repeating: 1, count: window)
        minAt = [Int](repeating: 0, count: window)
    }

    /// Works in place, one pointer per channel. Returns the lowest gain used (1 = the limiter did nothing).
    mutating func process(_ ch: [UnsafeMutablePointer<Float>], frames: Int, gain: Float, ceiling: Float) -> Float {
        var lowest = 1.0
        for i in 0..<frames {
            let slot = pos % window, out = (pos + 1) % window   // `out` holds the frame from `lookahead` samples ago
            var peak: Float = 0
            for c in 0..<channels {
                let x = ch[c][i] * gain
                let v = x.isFinite ? x : 0
                delay[slot * channels + c] = v
                peak = max(peak, abs(v))
            }
            level += (peak - level) * (peak > level ? levelUp : levelDown)
            if level > 2 * ceiling {                            // leave at most about 6 dB to the fast part below
                let back = 2 * ceiling / level
                for c in 0..<channels { delay[slot * channels + c] *= back }
                peak *= back
            }
            let need = peak > ceiling ? Double(ceiling / peak) : 1
            if count > 0, minAt[head] <= pos - window { head = (head + 1) % window; count -= 1 }
            while count > 0, minGain[(head + count - 1) % window] >= need { count -= 1 }
            let tail = (head + count) % window
            minGain[tail] = need; minAt[tail] = pos; count += 1
            let low = minGain[head]
            held = low < held ? low : held + (low - held) * release
            if held > 0.999_999 { held = 1 }
            sum += held - smooth[slot]
            smooth[slot] = held
            let g = held == 1 && sum > Double(window) - 1e-6 ? 1 : sum / Double(window)
            lowest = min(lowest, g)
            for c in 0..<channels {
                ch[c][i] = min(ceiling, max(-ceiling, delay[out * channels + c] * Float(g)))
            }
            pos += 1
        }
        return Float(lowest)
    }
}

/// Moves the sound earlier or later without a gap: it plays 0.25 % or 0.5 % faster or slower until the shift is done.
/// The shift is a whole number of samples, so between shifts the samples pass through untouched.
struct DelayShift {
    private static let phases = 400, half = 16
    /// Windowed-sinc interpolation, 32 taps for each of the 400 positions between two samples.
    private static let table: [Float] = (0..<phases).flatMap { p -> [Float] in
        let frac = Double(p) / Double(phases)
        let taps = (0..<2 * half).map { k -> Double in
            let x = Double(k - half + 1) - frac, w = x / Double(half)
            guard abs(w) < 1 else { return 0 }
            let window = 0.42 + 0.5 * cos(.pi * w) + 0.08 * cos(2 * .pi * w)
            return (abs(x) < 1e-12 ? 1 : sin(.pi * x) / (.pi * x)) * window
        }
        let sum = taps.reduce(0, +)
        return taps.map { Float($0 / sum) }
    }
    private var past: [[Float]]
    private var at = half, phase = 0            // read position: sample `at` plus phase / phases
    private var step = 0, left = 0              // phase change per output sample, and how many of those to go
    var busy: Bool { left > 0 }

    init(channels: Int) { past = Array(repeating: [Float](repeating: 0, count: 2 * Self.half), count: channels) }

    /// Positive = play later. Ignored while a shift is running.
    mutating func shift(by samples: Int, fast: Bool) {
        guard !busy, samples != 0 else { return }
        let size = fast ? 2 : 1
        step = samples > 0 ? -size : size
        left = abs(samples) * Self.phases / size
    }

    /// One pointer per channel in, one array per channel out; a running shift returns a few samples more or fewer.
    mutating func process(_ ch: [UnsafeMutablePointer<Float>], frames: Int) -> [[Float]] {
        for c in past.indices { past[c].append(contentsOf: UnsafeBufferPointer(start: ch[c], count: frames)) }
        var out = past.map { _ in [Float]() }
        for c in out.indices { out[c].reserveCapacity(frames + 8) }
        let end = past.first?.count ?? 0
        while at + Self.half < end {
            for c in past.indices {
                if phase == 0 { out[c].append(past[c][at]); continue }
                var v: Float = 0
                for k in 0..<2 * Self.half { v += past[c][at - Self.half + 1 + k] * Self.table[phase * 2 * Self.half + k] }
                out[c].append(v)
            }
            at += 1
            if left > 0 {
                left -= 1
                phase += step
                if phase >= Self.phases { phase -= Self.phases; at += 1 } else if phase < 0 { phase += Self.phases; at -= 1 }
            }
        }
        let drop = max(0, at - Self.half)
        for c in past.indices { past[c].removeFirst(drop) }
        at -= drop
        return out
    }
}
