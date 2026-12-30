import Foundation

/// A prompt and a valid countdown are distinct outcomes for both speech and typing.
enum TimerCommand: Equatable {
    case prompt
    case start(Countdown)

    init?(_ text: String) {
        let tokens = text.split { $0 == " " || $0 == "\t" }
        guard let verb = tokens.first?.lowercased(), verb == "timer" || verb == "timer:" else {
            return nil
        }
        self = Countdown(tokens.dropFirst()).map(Self.start) ?? .prompt
    }
}

struct Countdown: Equatable {
    let minutes: Int
    let label: String

    var seconds: TimeInterval { TimeInterval(minutes) * 60 }

    init?(_ field: String) {
        self.init(field.split { $0 == " " || $0 == "\t" }[...])
    }

    /// The first valid duration wins. All other words keep their case and order.
    fileprivate init?(_ words: ArraySlice<Substring>) {
        for index in words.indices {
            guard let value = Self.numberValue(words[index].lowercased()) else { continue }
            minutes = value
            label = words.indices.filter { $0 != index }.map { words[$0] }.joined(separator: " ")
            return
        }
        return nil
    }

    private static let numberWords: [String: Int] = [
        "a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
        "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
        "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
        "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19, "twenty": 20,
        "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "ninety": 90,
    ]

    /// Interpret a token as a small positive integer: digits, or an English
    /// number word (so a voice transcript of "fifteen" works as 15). Strips a
    /// trailing "m"/"min"/"mins"/"minute(s)" unit if present.
    private static func numberValue(_ token: String) -> Int? {
        var t = token
        for unit in ["minutes", "minute", "mins", "min", "m"] where t.hasSuffix(unit) && t != unit {
            t = String(t.dropLast(unit.count))
            break
        }
        if let n = Int(t), n > 0, n <= 1440 { return n }
        return numberWords[t]
    }
}
