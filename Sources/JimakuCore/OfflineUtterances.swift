public enum OfflineUtterances {
    private static let maximumGap = 420 * AudioWindows.sampleRate / 1_000
    private static let maximumSpeech = 14 * AudioWindows.sampleRate
    private static let padding = 150 * AudioWindows.sampleRate / 1_000

    /// Groups ordered, non-overlapping speech ranges on the recording's sample timeline.
    public static func paddedRanges(speech: [Range<Int>], sampleCount: Int) -> [Range<Int>] {
        var groups: [Range<Int>] = []
        for range in speech {
            var start = range.lowerBound
            let end = range.upperBound
            while end - start > maximumSpeech {
                groups.append(start..<(start + maximumSpeech))
                start += maximumSpeech
            }
            if let previous = groups.last, start - previous.upperBound <= maximumGap,
               end - previous.lowerBound <= maximumSpeech {
                groups[groups.count - 1] = previous.lowerBound..<end
            } else {
                groups.append(start..<end)
            }
        }
        return groups.indices.map { index in
            let group = groups[index]
            let lower = index == 0 ? 0 : midpoint(groups[index - 1].upperBound, group.lowerBound)
            let upper = index == groups.count - 1 ? sampleCount : midpoint(group.upperBound, groups[index + 1].lowerBound)
            return max(lower, group.lowerBound - padding)..<min(upper, group.upperBound + padding)
        }
    }

    private static func midpoint(_ left: Int, _ right: Int) -> Int {
        left + (right - left) / 2
    }
}
