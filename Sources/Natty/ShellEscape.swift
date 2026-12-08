import Foundation

/// Backslash escaping for text typed at a shell prompt, with the same character set as Ghostty's
/// `Ghostty.Shell.escape`. Used for files dropped on a terminal.
enum ShellEscape {
    static let specialCharacters: Set<Character> = [
        "\\", " ", "(", ")", "[", "]", "{", "}", "<", ">", "\"", "'", "`",
        "!", "#", "$", "&", ";", "|", "*", "?", "\t",
    ]

    static func escape(_ text: String) -> String {
        var result = ""
        var literal = ""
        func flushLiteral() {
            for character in literal {
                if ShellEscape.specialCharacters.contains(character) {
                    result.append("\\")
                }
                result.append(character)
            }
            literal = ""
        }
        for character in text {
            if let control = ShellEscape.controlEscape(character) {
                // A raw newline or return would be Enter. Splice an ANSI-C quote instead,
                // which bash and zsh accept in the middle of a word.
                flushLiteral()
                result.append(control)
            } else {
                literal.append(character)
            }
        }
        flushLiteral()
        return result
    }

    /// `$'\n'` form for bytes that must not be sent to the terminal as themselves. Tab stays in
    /// the backslash set above, matching Ghostty.
    private static func controlEscape(_ character: Character) -> String? {
        switch character {
        case "\n": return "$'\\n'"
        case "\r": return "$'\\r'"
        case "\t": return nil
        default:
            guard character.unicodeScalars.count == 1, let value = character.unicodeScalars.first?.value,
                  value < 0x20 || value == 0x7F else { return nil }
            return String(format: "$'\\x%02x'", value)
        }
    }

    /// Dropped files as shell words on one line.
    static func dropText(paths: [String]) -> String {
        paths.map { ShellEscape.escape($0) }.joined(separator: " ")
    }
}
