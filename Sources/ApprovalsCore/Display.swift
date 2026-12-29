import Foundation

/// Shows control, invisible and direction-changing characters as codes, so a
/// command cannot look different from what will run.
public func visible(_ text: String) -> String {
    var out = String.UnicodeScalarView()
    var afterEmoji = false
    for s in text.unicodeScalars {
        let joinsEmoji = afterEmoji && (s == "\u{200D}" || s == "\u{FE0F}")
        defer { afterEmoji = joinsEmoji || (s.value > 0xFF && s.properties.isEmoji) }
        let hidden = switch s.properties.generalCategory {
        case .control: s != "\n" && s != "\t"
        case .format, .lineSeparator, .paragraphSeparator: true
        case .spaceSeparator: s != " "
        default: s.properties.isDefaultIgnorableCodePoint || s == "\u{2800}"
        }
        if hidden && !joinsEmoji { out.append(contentsOf: String(format: "⟨U+%04X⟩", s.value).unicodeScalars) } else { out.append(s) }
    }
    return String(out)
}

/// T3's own link form: t3code://threads/<environment>/<thread>.
public func threadLink(environment: String, thread: String) -> URL? {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.~"))
    guard let e = environment.addingPercentEncoding(withAllowedCharacters: allowed),
          let t = thread.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
    return URL(string: "t3code://threads/\(e)/\(t)")
}
