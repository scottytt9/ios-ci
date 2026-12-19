struct PlaybackStallWatch {
    private var start: (clock: Int64, position: Double)?

    mutating func stalled(at now: Int64, position: Double, expectingProgress: Bool) -> Bool {
        guard expectingProgress else {
            start = nil
            return false
        }
        guard let start, abs(position - start.position) < 0.25 else {
            start = (now, position)
            return false
        }
        return now - start.clock >= 20_000
    }
}

struct NowPlayingClock {
    private var sample: (generation: Int, clock: Int64, position: Double, duration: Double, rate: Double)?

    mutating func shouldPublish(generation: Int, at now: Int64, position: Double, duration: Double, rate: Double) -> Bool {
        if let sample, sample.generation == generation, sample.rate == rate, sample.duration == duration {
            let expected = sample.position + Double(now - sample.clock) / 1_000 * sample.rate
            let bounded = duration > 0 ? min(duration, expected) : expected
            if abs(position - bounded) < (rate == 0 ? 0.10 : 1.25) { return false }
        }
        sample = (generation, now, position, duration, rate)
        return true
    }
}
