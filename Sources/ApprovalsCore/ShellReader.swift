import Foundation

/// One word of a command, with variables filled in where their value is written in the command.
struct Word {
    var text = ""
    /// False when part of the value only exists once the command runs.
    var known = true
    var glob = false
    var quoted = false
    /// Set when the word uses a loop variable whose values are all written out.
    var each: [String]?
    /// That variable as written, such as "$f".
    var eachName: String?
}

struct ShellCommand {
    enum Link { case end, and, or, pipe, background }
    /// How this command is joined to the ones around it.
    var before = Link.end, after = Link.end
    /// The first command after "name()".
    var startsFunction = false
    var words: [Word] = []
    var writes: [Word] = []
    var appends: [Word] = []
    /// Input comes from a pipe, or from text written in the command itself.
    var piped = false
    var hereText = false
}

/// Splits shell text into the simple commands it runs, wherever they are nested.
/// Not a full shell: anything it cannot follow sets `complete` to false or marks a
/// word unknown, so the summary admits the gap instead of guessing.
final class ShellReader {
    enum Value: Equatable { case one(String), each([String]), unknown }

    var cwd: String?
    private(set) var complete = true
    private(set) var functions: Set<String> = []
    /// The last `cd` may not have happened, so its folder only holds until the end of the line's chain.
    var folderIsUnsure = false
    /// Steps joined by "&&", "||" or "|".
    struct Chain {
        /// Where it began. "a && b &" leaves later steps there.
        var start: String?
        /// Set by "cd to || ...": what follows "||" still runs where it was, and later steps run in `to`.
        var later: (was: String?, to: String?)?
    }
    var chain = Chain()
    /// Called between the branches of a "case".
    var nextArm: () -> Void = {}
    /// Variables with more than one possible value anywhere in the command.
    private(set) var unstable: Set<String>
    var run: (ShellCommand) -> Void = { _ in }

    private var values: [String: Value]
    private var assigned: Set<String> = []
    private var depth = 0

    init(cwd: String?, home: String, temp: String, unstable: Set<String> = []) {
        self.cwd = cwd
        self.unstable = unstable
        values = ["HOME": .one(home), "TMPDIR": .one(temp.hasSuffix("/") ? temp : temp + "/")]
    }

    func assign(_ name: String, _ value: Value) {
        // Two different values means the one in use depends on the path taken.
        if assigned.contains(name), values[name] != value { unstable.insert(name) }
        assigned.insert(name)
        values[name] = value
    }

    /// Something other than a plain assignment sets this variable.
    func forget(_ name: String) { unstable.insert(name) }

    /// A sourced script can set anything.
    func forgetAll() {
        for name in assigned { values[name] = .unknown }
        assigned = []
    }

    func addFunction(_ name: String) { functions.insert(name) }
    func fail() { complete = false }

    private func forgetNames(in text: String) {
        for match in text.matches(of: /[A-Za-z_][A-Za-z0-9_]*/) { forget(String(match.output)) }
    }

    /// Reads a nested piece of shell. Folder changes inside it do not leak out.
    func nested(_ text: String) {
        guard depth < 8 else { complete = false; return }
        depth += 1
        let outer = (cwd, chain, folderIsUnsure)
        read(text)
        (cwd, chain, folderIsUnsure) = outer
        depth -= 1
    }

    // MARK: - Reading

    private typealias Scalars = [Unicode.Scalar]
    private struct HereText { let end: String, literal: Bool, indented: Bool }

    func read(_ text: String) {
        let s = Scalars(text.unicodeScalars)
        var i = 0
        var command = ShellCommand()
        var word: Word?
        var redirect: String?
        var here: [HereText] = []
        var folders: [(cwd: String?, chain: Chain, unsure: Bool, isFunction: Bool)] = []
        var inTest = false
        var link = ShellCommand.Link.end
        chain = Chain(start: cwd)
        var functionNext = false
        var cases = 0
        var atPattern = false

        func peek(_ n: Int = 1) -> Unicode.Scalar? { i + n < s.count ? s[i + n] : nil }
        func add(_ c: Unicode.Scalar) { word = word ?? Word(); word!.text.unicodeScalars.append(c) }
        func endWord() {
            guard let w = word else { return }
            word = nil
            if let op = redirect {
                redirect = nil
                if op.hasPrefix(">>") || op == "&>>" { command.appends.append(w) } else if op != "<" { command.writes.append(w) }
                return
            }
            if !w.quoted, w.text == "[[", command.words.allSatisfy({ ["if", "elif", "while", "until", "!", "then", "do", "else", "{", "time"].contains($0.text) }) { inTest = true }
            if !w.quoted, w.text == "]]" { inTest = false }
            command.words.append(w)
            if !w.quoted, w.text == "in", command.words.dropLast(2).last?.text == "case" { cases += 1; atPattern = true }
            if !w.quoted, w.text == "esac", command.words.count == 1, cases > 0 { cases -= 1 }
        }
        func endCommand(_ after: ShellCommand.Link = .end) {
            endWord()
            var done = command
            command = ShellCommand()
            command.piped = after == .pipe
            if !done.words.isEmpty || !done.writes.isEmpty || !done.appends.isEmpty {
                (done.before, done.after, done.startsFunction) = (link, after, functionNext)
                functionNext = false
                run(done)
            }
            link = after
            if let later = chain.later {
                // Whether these steps run at all depends on the "cd", so past "&&" either folder is possible.
                if after == .and { cwd = nil }
                if after == .end || after == .background { cwd = cwd == later.was ? later.to : nil; chain.later = nil }
            }
            if folderIsUnsure, after != .and, after != .pipe { cwd = nil; folderIsUnsure = false }
            // "a && b &" runs apart from what follows.
            if after == .background { cwd = chain.start }
            if after == .end || after == .background { chain.start = cwd }
        }

        while i < s.count {
            let c = s[i]
            if atPattern, !" \t\n".unicodeScalars.contains(c) {
                atPattern = false
                // "case x in a)" on one line.
                if word != nil || !command.words.isEmpty { endCommand() }
                // Skip "a|b)" so its parts are not taken for commands.
                if string(s[i...].prefix(4)) != "esac" {
                    if c == "(" { i += 1 }
                    guard let end = s[i...].firstIndex(of: ")") else { complete = false; return }
                    command = ShellCommand()
                    i = end + 1
                    continue
                }
            }
            if inTest, "&|<>()".unicodeScalars.contains(c) { endWord(); i += 1; continue }
            switch c {
            case "\\":
                if let next = peek(), next != "\n" { add(next); word!.quoted = true }
                i += 2
            case "'":
                guard let end = s[(i + 1)...].firstIndex(of: "'") else { complete = false; return }
                word = word ?? Word(); word!.quoted = true
                word!.text.unicodeScalars.append(contentsOf: s[(i + 1)..<end])
                i = end + 1
            case "\"":
                word = word ?? Word(); word!.quoted = true
                i += 1
                while i < s.count, s[i] != "\"" {
                    if s[i] == "\\", let next = peek() {
                        if !"\"\\$`\n".unicodeScalars.contains(next) { add("\\") }
                        if next != "\n" { add(next) }
                        i += 2
                    } else if s[i] == "$" || s[i] == "`" {
                        guard let next = expand(s, i, &word!, quoted: true) else { complete = false; return }
                        i = next
                    } else { add(s[i]); i += 1 }
                }
                guard i < s.count else { complete = false; return }
                i += 1
            case "$", "`":
                word = word ?? Word()
                guard let next = expand(s, i, &word!) else { complete = false; return }
                i = next
            case " ", "\t", "\r":
                endWord(); i += 1
            case "\n":
                // After "&&", "||" or "|" the command carries on, on the next line.
                let carriesOn = [.and, .or, .pipe].contains(link) && word == nil && redirect == nil
                    && command.words.isEmpty && command.writes.isEmpty && command.appends.isEmpty
                if !carriesOn { endCommand() }
                i += 1
                for text in here {
                    guard let (body, next) = hereBody(s, i, text) else { complete = false; return }
                    if !text.literal { readSubstitutions(body) }
                    i = next
                }
                here = []
            case "#" where word == nil:
                while i < s.count, s[i] != "\n" { i += 1 }
            case ";":
                endCommand()
                if cases > 0, peek() == ";" || peek() == "&" { nextArm(); atPattern = true; i += 1 }
                i += 1
            case "&":
                if peek() == ">" {
                    endWord()
                    redirect = peek(2) == ">" ? "&>>" : "&>"
                    i += redirect!.count
                    if i < s.count, s[i] == "!" { i += 1 }
                } else { endCommand(peek() == "&" ? .and : .background); i += peek() == "&" ? 2 : 1 }
            case "|":
                let or = peek() == "|"
                endCommand(or ? .or : .pipe); i += or || peek() == "&" ? 2 : 1
            case "(":
                guard let end = closing(s, i) else { complete = false; return }
                let inside = s[(i + 1)..<end]
                // zsh's "*.log(N)" only narrows what the pattern matches, but with "e" or "+" it runs code.
                // "if(" and "!(" at the start of a command open a subshell instead.
                let keywords: Set = ["for", "if", "elif", "while", "until", "then", "do", "else", "time", "!", "{", "}"]
                let opensShell = word.map { !$0.quoted && keywords.contains($0.text) && command.words.allSatisfy { keywords.contains($0.text) } } ?? true
                if let w = word, !opensShell, !w.text.hasSuffix("{"), !w.text.hasSuffix("="), !inside.allSatisfy({ $0 == " " }) {
                    readSubstitutions(Scalars(inside))
                    // Qualifiers such as "(N)" add nothing worth showing, but "(a|b)" says what matches.
                    if !w.glob || inside.contains("|") { word!.text += "(" + string(inside) + ")" }
                    if inside.contains("$") || inside.contains("`") { word!.known = false }
                    word!.glob = true
                    let text = string(inside)
                    if !text.contains(/^[^e+]*$/), !text.contains(/^[A-Za-z0-9._*?-]+\|[A-Za-z0-9._*?|-]*$/) || text.contains(/^[^|]*e\|.*\|/) { complete = false }
                    i = end + 1
                    continue
                }
                if word?.text.hasSuffix("=") == true {
                    readSubstitutions(Scalars(inside)); word!.known = false; i = end + 1
                } else if inside.allSatisfy({ $0 == " " }), let name = word?.text ?? command.words.last?.text {
                    functions.insert(name); functionNext = true; word = nil; command = ShellCommand(); i = end + 1
                } else if peek() == "(" {
                    readSubstitutions(Scalars(inside)); forgetNames(in: string(inside)); endWord(); i = end + 1
                } else { 
                    endWord()
                    // "name() ( ... )" is a function too.
                    let isFunction = functionNext && command.words.isEmpty
                    if isFunction { functionNext = false; run(ShellCommand(startsFunction: true, words: [Word(text: "{")])) }
                    folders.append((cwd, chain, folderIsUnsure, isFunction))
                    chain.later = nil
                    i += 1
                }
            case ")":
                endCommand()
                if let outer = folders.popLast() {
                    (cwd, chain, folderIsUnsure) = (outer.cwd, outer.chain, outer.unsure)
                    if outer.isFunction { run(ShellCommand(words: [Word(text: "}")])) }
                } else { complete = false }
                i += 1
            case "<", ">":
                if peek() == "(" {
                    guard let end = closing(s, i + 1) else { complete = false; return }
                    nested(string(s[(i + 2)..<end]))
                    word = word ?? Word(); word!.known = false; word!.text += "(…)"
                    i = end + 1
                    continue
                }
                if let w = word, !w.quoted, !w.text.isEmpty, w.text.allSatisfy(\.isNumber) { word = nil } else { endWord() }
                if c == "<" {
                    if peek() == "<", peek(2) == "<" { command.hereText = true; redirect = "<"; i += 3 }
                    else if peek() == "<" {
                        guard let (text, next) = hereStart(s, i) else { complete = false; return }
                        here.append(text); command.hereText = true; i = next
                    } else if peek() == "&" { i += 3 } else { redirect = peek() == ">" ? ">" : "<"; i += peek() == ">" ? 2 : 1 }
                } else if peek() == "&", let next = peek(2), next == "-" || ("0"..."9").contains(next) {
                    i += 3
                } else {
                    redirect = peek() == ">" ? ">>" : ">"
                    i += peek() == ">" || peek() == "|" || peek() == "&" ? 2 : 1
                    // zsh writes ">!" for "replace even if noclobber is set".
                    if i < s.count, s[i] == "!" { i += 1 }
                }
            case "~" where (word == nil || word!.text.hasSuffix("=")) && (peek() == nil || "/ \n;)".unicodeScalars.contains(peek()!)):
                word = word ?? Word()
                put(lookup("HOME"), raw: "~", &word!, quoted: true)
                i += 1
            default:
                // "~bob", "~+" and "~-" are folders only the shell knows.
                if c == "~", word == nil { word = Word(); word!.known = false }
                add(c)
                if "*?[".unicodeScalars.contains(c) || (c == "{" && peek() != nil && !" \n".unicodeScalars.contains(peek()!)) { word!.glob = true }
                i += 1
            }
        }
        endCommand()
        if !here.isEmpty || !folders.isEmpty || cases > 0 { complete = false }
    }

    /// Runs whatever sits in $(...) or backticks inside text that is otherwise data.
    private func readSubstitutions(_ s: Scalars) {
        var i = 0
        var ignored = Word()
        while i < s.count {
            if s[i] == "\\" { i += 2 } else if s[i] == "`" || (s[i] == "$" && i + 1 < s.count && "({".unicodeScalars.contains(s[i + 1])) {
                guard let next = expand(s, i, &ignored) else { complete = false; return }
                i = next
            } else { i += 1 }
        }
    }

    // MARK: - Expansion

    /// Expands what starts at `i` into `word` and returns where it ends, or nil if it never does.
    private func expand(_ s: Scalars, _ i: Int, _ word: inout Word, quoted: Bool = false) -> Int? {
        func unknown(_ raw: String) { word.text += raw; word.known = false }
        if s[i] == "`" {
            guard let end = s[(i + 1)...].firstIndex(of: "`") else { return nil }
            nested(string(s[(i + 1)..<end])); unknown("`…`")
            return end + 1
        }
        guard i + 1 < s.count else { word.text += "$"; return i + 1 }
        let next = s[i + 1]
        if next == "(" {
            guard let end = closing(s, i + 1) else { return nil }
            let inside = s[(i + 2)..<end]
            if inside.first == "(", inside.last == ")" {
                if string(inside).contains(/\+\+|--|[^=!<>]=[^=]/) { forgetNames(in: string(inside)) }
                readSubstitutions(Scalars(inside)); unknown("$((…))"); return end + 1 }
            nested(string(inside))
            unknown(inside.count <= 24 && !inside.contains("\n") ? "$(\(string(inside)))" : "$(…)")
            return end + 1
        }
        if next == "{" {
            var end = i + 2, level = 1
            while end < s.count { if s[end] == "{" { level += 1 }; if s[end] == "}" { level -= 1; if level == 0 { break } }; end += 1 }
            guard end < s.count else { return nil }
            let body = string(s[(i + 2)..<end])
            readSubstitutions(Scalars(s[(i + 2)..<end]))
            if isName(body) { put(lookup(body), raw: "${\(body)}", &word, quoted: quoted) }
            else if body.hasSuffix("%/"), isName(String(body.dropLast(2))), case .one(let v) = lookup(String(body.dropLast(2))) {
                word.text += v.hasSuffix("/") ? String(v.dropLast()) : v
            } else {
                if let match = body.firstMatch(of: /^([A-Za-z_][A-Za-z0-9_]*):?=/) { forget(String(match.output.1)) }
                unknown("${\(body)}")
            }
            return end + 1
        }
        if next == "'" {
            var end = i + 2
            while end < s.count, s[end] != "'" { end += s[end] == "\\" ? 2 : 1 }
            guard end < s.count else { return nil }
            word.text += string(s[(i + 2)..<end]); word.quoted = true
            return end + 1
        }
        var end = i + 1
        while end < s.count, isNameScalar(s[end]) { end += 1 }
        if end > i + 1, !("0"..."9").contains(next) {
            let name = string(s[(i + 1)..<end])
            put(lookup(name), raw: "$" + name, &word, quoted: quoted)
            return end
        }
        if "0123456789@*#?$!-".unicodeScalars.contains(next) { unknown("$" + String(next)); return i + 2 }
        word.text += "$"
        return i + 1
    }

    func value(of name: String) -> Value { lookup(name) }

    private func lookup(_ name: String) -> Value {
        if unstable.contains(name) { return .unknown }
        return name == "PWD" ? cwd.map { .one($0) } ?? .unknown : values[name] ?? .unknown
    }

    private func put(_ value: Value, raw: String, _ word: inout Word, quoted: Bool) {
        switch value {
        // Unquoted, this may become several words, and shells differ on that.
        case .one(let v) where !quoted && v.contains(where: \.isWhitespace) && !(word.text.hasSuffix("=") && isName(String(word.text.dropLast()))):
            word.text += raw; word.known = false
        case .one(let v): word.text += v
        case .each(let all): word.text += raw; word.known = false; word.each = all; word.eachName = raw
        case .unknown: word.text += raw; word.known = false
        }
    }

    // MARK: - Finding where things end

    /// The index of the bracket matching the "(" at `start`, skipping quotes, comments and here-text.
    private func closing(_ s: Scalars, _ start: Int, nesting: Int = 0) -> Int? {
        guard nesting < 40 else { return nil }
        var i = start + 1, level = 1
        var here: [HereText] = []
        while i < s.count {
            switch s[i] {
            case "\\": i += 1
            case "'":
                guard let end = s[(i + 1)...].firstIndex(of: "'") else { return nil }
                i = end
            case "\"":
                i += 1
                while i < s.count, s[i] != "\"" {
                    if s[i] == "\\" { i += 1 } else if s[i] == "$", i + 1 < s.count, s[i + 1] == "(" {
                        guard let end = closing(s, i + 1, nesting: nesting + 1) else { return nil }
                        i = end
                    }
                    i += 1
                }
            case "#" where " \t\n;(".unicodeScalars.contains(s[i - 1]):
                while i + 1 < s.count, s[i + 1] != "\n" { i += 1 }
            case "<" where i + 2 < s.count && s[i + 1] == "<":
                if s[i + 2] == "<" { i += 2 } else if let (text, next) = hereStart(s, i) { here.append(text); i = next - 1 }
            case "\n":
                for text in here { guard let (_, next) = hereBody(s, i + 1, text) else { return nil }; i = next - 1 }
                here = []
            case "(": level += 1
            case ")": level -= 1; if level == 0 { return i }
            default: break
            }
            i += 1
        }
        return nil
    }

    private func hereStart(_ s: Scalars, _ start: Int) -> (HereText, Int)? {
        var i = start + 2
        let indented = i < s.count && s[i] == "-"
        if indented { i += 1 }
        while i < s.count, s[i] == " " || s[i] == "\t" { i += 1 }
        var end = "", literal = false
        while i < s.count, !" \t\n;&|<>()".unicodeScalars.contains(s[i]) {
            if "'\"\\".unicodeScalars.contains(s[i]) { literal = true } else { end.unicodeScalars.append(s[i]) }
            i += 1
        }
        return end.isEmpty ? nil : (HereText(end: end, literal: literal, indented: indented), i)
    }

    private func hereBody(_ s: Scalars, _ start: Int, _ text: HereText) -> (Scalars, Int)? {
        var line = start
        while line < s.count {
            let end = s[line...].firstIndex(of: "\n") ?? s.count
            var content = s[line..<end]
            if text.indented { content = content.drop { $0 == "\t" } }
            if string(content) == text.end { return (Scalars(s[start..<line]), end) }
            line = end + 1
        }
        return nil
    }

    private func string(_ s: ArraySlice<Unicode.Scalar>) -> String { var v = String.UnicodeScalarView(); v.append(contentsOf: s); return String(v) }
}

func isNameScalar(_ c: Unicode.Scalar) -> Bool { c.isASCII && (c.properties.isAlphabetic || c == "_" || ("0"..."9").contains(c)) }
func isName(_ s: String) -> Bool { !s.isEmpty && s.unicodeScalars.allSatisfy(isNameScalar) && !s.first!.isNumber }
