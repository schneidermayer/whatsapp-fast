import SwiftUI

enum MessageFormatting {
    // Match whole runs only. Leave embedded underscores and URL paths intact.
    private static let markers = CharacterSet(charactersIn: "*_~`")
    private static let marks = try? NSRegularExpression(
        pattern: #"(?<!\S)(```|[*_~`])(?=\S)([^\n]+?)(?<!\s)\1(?=$|[\s.,!?:;])"#)

    static func render(_ source: String) -> AttributedString {
        guard source.utf8.count <= 8192, source.rangeOfCharacter(from: markers) != nil, let marks else {
            return AttributedString(source)
        }
        var result = AttributedString()
        var start = source.startIndex
        for match in marks.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let whole = Range(match.range, in: source), let inner = Range(match.range(at: 2), in: source)
            else { continue }
            result.append(AttributedString(source[start..<whole.lowerBound]))
            var run = AttributedString(source[inner])
            switch source[whole.lowerBound] {
            case "*": run.inlinePresentationIntent = .stronglyEmphasized
            case "_": run.inlinePresentationIntent = .emphasized
            case "~": run.strikethroughStyle = .single
            default: run.font = .system(size: 14, design: .monospaced)
            }
            result.append(run)
            start = whole.upperBound
        }
        result.append(AttributedString(source[start...]))
        return result
    }
}
