import Foundation

public enum FileState: Sendable { case missing, file, folder }

public struct Action: Equatable, Sendable {
    public enum Level: Int, Sendable { case danger, change, run, read }
    public let level: Level
    public let verb: String
    public let target: String
    public let note: String?
}

public struct CommandSummary: Equatable, Sendable {
    public let actions: [Action]
    /// False when part of the command could not be followed.
    public let complete: Bool
}

/// Says in plain words what a shell command does. It reads the text and never runs it.
public func summarize(_ command: String, cwd: String?, home: String, temp: String, state: @escaping (String) -> FileState) -> CommandSummary {
    func pass(_ unstable: Set<String>, _ strays: Set<Stray>) -> Summarizer {
        let s = Summarizer(cwd: cwd, home: home, temp: temp, unstable: unstable, strays: strays, state: state)
        s.reader.read(command)
        s.finish()
        return s
    }
    // A pass can find variables and folders that change, which matters before the change too, as loops
    // run again. So read again until nothing new turns up.
    var unstable: Set<String> = [], strays: Set<Stray> = []
    for _ in 0..<4 {
        let s = pass(unstable, strays)
        if s.reader.unstable == unstable, s.found.isSubset(of: strays) { return s.summary }
        unstable = s.reader.unstable
        strays.formUnion(s.found)
    }
    return pass(unstable, strays).summary
}

public func fileState(_ path: String) -> FileState {
    var folder: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &folder) ? (folder.boolValue ? .folder : .file) : .missing
}

/// Steps that can run in another folder than the one they are written in.
private enum Stray: Hashable { case functions, traps, loop(Int), movingFunction }

private final class Summarizer {
    let reader: ShellReader
    private let base: String?, home: String, temp: String
    private let disk: (String) -> FileState
    private var actions: [Action] = []
    private var reads: [String] = []
    private var admin = false
    private var depth = 0
    /// Inside xargs, which adds file names from the previous step.
    private var listed = false
    /// What earlier steps in this command would leave behind.
    private var changed: [String: FileState] = [:]
    private var made: Set<String> = []
    private struct Block {
        enum Kind { case branch, function, group }
        let kind: Kind, start: String?, chain: ShellReader.Chain
        var name = ""
        var loop: Int?
        /// The folder its steps are read in, and whether an earlier branch left it.
        var entry: String?
        var left = false
    }
    private var blocks: [Block] = []
    private var movingFunctions: Set<String> = []
    private var loopCount = 0
    private let strays: Set<Stray>
    private(set) var found: Set<Stray> = []
    private var functionStarts: [String?] = [], trapStarts: [String?] = []
    private var chainAlwaysReaches = true
    /// Settings given to the current step alone, as in "NODE_ENV=production node x".
    private var settings: [String] = []
    private var loops: [Word] = []
    /// The current download as written, as its row names only the site.
    private var written = ""
    private var moved = false
    /// The current step works on a whole folder, so the folder needs naming.
    private var namesFolder = false

    init(cwd: String?, home: String, temp: String, unstable: Set<String>, strays: Set<Stray>, state: @escaping (String) -> FileState) {
        self.strays = strays
        base = cwd; self.home = home; disk = state
        self.temp = temp.hasSuffix("/") ? String(temp.dropLast()) : temp
        reader = ShellReader(cwd: cwd, home: home, temp: temp, unstable: unstable)
        reader.run = { [unowned self] in run($0) }
        reader.nextArm = { [unowned self] in nextBranch() }
    }

    func finish() { if trapStarts.contains(where: { $0 != reader.cwd }) { found.formUnion([.traps, .functions]) } }

    private func open(_ kind: Block.Kind, name: String = "", loops: Bool = false) {
        var block = Block(kind: kind, start: reader.cwd, chain: reader.chain, name: name, entry: reader.cwd)
        if loops { loopCount += 1; block.loop = loopCount }
        if kind == .function { functionStarts.append(reader.cwd) }
        if kind == .function && strays.contains(.functions) || block.loop.map({ strays.contains(.loop($0)) }) == true { reader.cwd = nil; block.entry = nil; moved = true }
        reader.chain.later = nil
        blocks.append(block)
    }

    private func nextBranch() {
        guard let block = blocks.last, block.kind == .branch else { return }
        if reader.cwd != block.entry { blocks[blocks.count - 1].left = true }
        reader.cwd = block.entry
    }

    var summary: CommandSummary {
        var all = actions
        let commits = all.filter { $0.verb == "Commit" }.map(\.note)
        all.removeAll { $0.verb == "Stage" && commits.contains($0.note) }
        if !reads.isEmpty { all.append(Action(level: .read, verb: "Only read:", target: reads.joined(separator: ", "), note: nil)) }
        let sorted = all.enumerated().sorted { ($0.element.level.rawValue, $0.offset) < ($1.element.level.rawValue, $1.offset) }
        return CommandSummary(actions: sorted.map(\.element), complete: reader.complete)
    }

    private func add(_ level: Action.Level, _ verb: String, _ target: String, _ note: String? = nil) {
        var notes = [note, admin ? "as administrator" : nil].compactMap { $0 }
        let mentions = ([target, written] + settings).joined(separator: " ")
        for word in loops where mentions.contains(word.eachName!) {
            let values = "for each of: " + word.each!.joined(separator: ", ")
            if !notes.contains(where: { $0.contains(values) }) { notes.append(values) }
        }
        if !settings.isEmpty { notes.append("with " + settings.joined(separator: ", ")) }
        if namesFolder, moved, reader.cwd != base || base == nil { notes.append(reader.cwd.map { "in " + short($0) } ?? "folder unknown") }
        func oneLine(_ s: String) -> String { s.replacingOccurrences(of: "\n", with: " ⏎ ") }
        let action = Action(level: level, verb: verb, target: oneLine(target), note: notes.isEmpty ? nil : oneLine(notes.joined(separator: "; ")))
        if !actions.contains(action) { actions.append(action) }
    }
    /// Settings can make a reader run a program, as PATH, GIT_PAGER and LESSOPEN do.
    private var settingsMayRunCode: Bool {
        !settings.allSatisfy { $0.contains(/^(LC_[A-Z]+|LANG|TZ|IFS|TERM|COLUMNS|NO_COLOR|FORCE_COLOR|GIT_OPTIONAL_LOCKS)=|^(GIT_|GH_)?PAGER=(cat)?$/) }
    }
    private func read(_ name: String) {
        if settingsMayRunCode { return add(.run, "Run", name) }
        if !reads.contains(name) { reads.append(name) }
    }

    /// Shows a step as it was written. Anything not positively understood ends up here,
    /// so no step disappears.
    private func show(_ level: Action.Level, _ words: [Word], verb: String = "Run", prefix: String = "", _ note: String? = nil) {
        let outer = namesFolder
        namesFolder = true
        defer { namesFolder = outer }
        let text = words.map { $0.text.hasPrefix("/") ? short($0.text) : $0.text }.joined(separator: " ")
        if text.count <= 300 { return add(level, verb, prefix + text, note) }
        add(.danger, verb, prefix + text.prefix(200) + " … " + text.suffix(80), "cut short, see the full command")
    }

    // MARK: - Places

    private struct Place { let name: String, path: String?, state: FileState?, note: String?, made: Bool }

    /// `whole` spells out paths inside the starting folder too, for steps that can't be undone.
    private func short(_ path: String, whole: Bool = false) -> String {
        func under(_ root: String) -> String? { path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : nil }
        if !whole, let base { if path == base { return "." }; if let p = under(base) { return p } }
        if let pad = path.range(of: #"^(/private)?/tmp/claude-[^/]+/[^/]+/[^/]+/scratchpad(?=/|$)"#, options: .regularExpression) {
            return "Claude's scratchpad" + path[pad.upperBound...]
        }
        if path == temp { return "temp folder" }
        if let p = under(temp) { return "temp folder/" + p }
        if path == home { return "~" }
        return under(home).map { "~/" + $0 } ?? path
    }

    private func path(_ text: String) -> String? {
        if text.hasPrefix("/") { return URL(filePath: text).standardizedFileURL.path }
        return reader.cwd.map { URL(filePath: $0 + "/" + text).standardizedFileURL.path }
    }

    private func state(_ path: String) -> FileState { changed[path] ?? disk(path) }

    private func place(_ word: Word) -> Place {
        let raw = word.text.hasPrefix("/") ? short(word.text) : word.text
        if let each = word.each { return Place(name: raw, path: nil, state: nil, note: "for each of: " + each.joined(separator: ", "), made: false) }
        guard word.known, let path = path(word.text) else { return Place(name: raw, path: nil, state: nil, note: "exact location unknown", made: false) }
        if word.glob { return Place(name: short(path), path: nil, state: nil, note: "every match", made: false) }
        return Place(name: short(path), path: path, state: state(path), note: nil, made: made.contains(path))
    }

    /// The note to add when `wholeName` cannot give a full path for these. No words means the current folder.
    private func unknown(_ words: [Word]) -> [String] {
        let unsure = words.isEmpty ? reader.cwd == nil : words.contains { $0.each == nil && (!$0.known || path($0.text) == nil) }
        return unsure ? ["exact location unknown"] : []
    }

    /// The full path when it can be worked out, else the word as written.
    private func wholeName(_ word: Word) -> String {
        guard word.known, let path = path(word.text) else { return place(word).name }
        return short(path, whole: true)
    }

    /// True when writing here changes no file. Bash's /dev/tcp and /dev/udp send what is written to them.
    private func isDevice(_ word: Word) -> Bool {
        if word.text.contains(/^\/dev\/(tcp|udp)\//) { add(.danger, "Send data", "to " + word.text); return true }
        return word.text.contains(/^\/dev\/(null|zero|tty|stdout|stderr|stdin|fd\/[0-9]+)$/)
    }

    private func nowExists(_ path: String?, _ kind: FileState) {
        guard let path else { return }
        if disk(path) == .missing { made.insert(path) }
        changed[path] = kind
    }

    private func write(_ word: Word) {
        if isDevice(word) { return }
        let p = place(word)
        switch p.state {
        case .missing: add(.change, "Write", p.name, "new file")
        case .file where p.made: add(.change, "Write", p.name, "made earlier in this command")
        case .file, .folder: add(.danger, "Replace", p.name, "already exists")
        case nil: add(.danger, "Write", p.name, p.note)
        }
        nowExists(p.path, .file)
    }

    private func append(_ word: Word) {
        if isDevice(word) { return }
        let p = place(word)
        add(.change, "Add to", p.name, p.state == .missing ? "new file" : p.note)
        nowExists(p.path, .file)
    }

    private func delete(_ words: [Word], _ all: [Word]) {
        if listed { add(.danger, "Delete", "files listed by the previous step") } else if words.isEmpty { show(.danger, all) }
        for word in words {
            let p = place(word)
            let note = switch p.state {
            case .missing: "not there right now"
            case _ where p.made: "made earlier in this command"
            case .folder: "whole folder"
            default: p.note
            }
            add(p.made && p.state != .missing ? .change : .danger, "Delete", wholeName(word), note)
            if let path = p.path { changed[path] = .missing }
        }
    }

    private func edit(_ words: [Word], _ all: [Word]) {
        if listed { add(.change, "Edit", "files listed by the previous step") } else if words.isEmpty { show(.change, all, "may change files") }
        for word in words { let p = place(word); add(.change, "Edit", p.name, p.note) }
    }

    private func makeFolder(_ word: Word) {
        let p = place(word)
        if p.state != .folder { add(.change, "Create folder", p.name, p.note) }
        var path = p.path
        while let next = path, next != "/", state(next) == .missing {
            nowExists(next, .folder)
            path = URL(filePath: next).deletingLastPathComponent().path
        }
    }

    private func transfer(_ verb: String, _ args: [Word], _ all: [Word]) {
        var words = args.filter { !$0.text.hasPrefix("-") }
        if let t = args.firstIndex(where: { $0.text == "-t" || $0.text == "--target-directory" }), t + 1 < args.count {
            words = args.enumerated().filter { !$0.element.text.hasPrefix("-") && $0.offset != t + 1 }.map(\.element) + [args[t + 1]]
        } else if args.contains(where: { $0.text.hasPrefix("--target-directory=") || $0.text.hasPrefix("-t") }) {
            return show(.danger, all, "may replace files")
        }
        guard words.count > 1, let last = words.last else { return show(.danger, all, "may replace files") }
        let to = place(last)
        if verb == "Link", to.state == .folder, args.contains(where: { $0.text.contains(/^-[A-Za-z]*[nh]/) }) {
            return add(.danger, verb, words.dropLast().map { place($0).name }.joined(separator: ", ") + " → " + to.name, "replaces it if it is a link, otherwise goes into that folder")
        }
        let sources = words.dropLast().map { ($0, place($0)) }
        var level = Action.Level.change
        var note = to.note
        switch to.state {
        case .file:
            level = to.made ? .change : .danger
            note = to.made ? "replaces a file made earlier in this command" : "replaces the existing file"
        case .missing:
            note = sources.contains { $0.1.state == .folder } ? "new folder" : "new file"
            nowExists(to.path, sources.contains { $0.1.state == .folder } ? .folder : .file)
        case .folder:
            var replaced: [String] = [], unsure = listed
            for (word, from) in sources {
                guard let source = from.path, let folder = to.path, !word.text.hasSuffix("/"), !word.text.hasSuffix("/.") else { unsure = true; continue }
                let name = URL(filePath: source).lastPathComponent
                switch state(folder + "/" + name) {
                case .file: if !made.contains(folder + "/" + name) { replaced.append(name) }
                case .folder: unsure = true
                case .missing: nowExists(folder + "/" + name, from.state == .folder ? .folder : .file)
                }
            }
            if !replaced.isEmpty { level = .danger; note = "replaces \(replaced.joined(separator: ", ")) there" }
            else { note = unsure ? "into that folder; may replace files there" : "into that folder" }
        case nil: level = .danger; note = [to.note, "may replace files"].compactMap { $0 }.joined(separator: "; ")
        }
        add(level, verb, sources.map(\.1.name).joined(separator: ", ") + " → " + to.name, note)
        if verb == "Move" { for (_, from) in sources { if let path = from.path { changed[path] = .missing } } }
    }

    // MARK: - Structure

    private static let readers: Set = [
        "ls", "cat", "head", "tail", "grep", "egrep", "fgrep", "rg", "wc", "sort", "uniq", "cut", "tr", "echo", "printf", "pwd", "test", "[", "[[",
        "true", "false", ":", "date", "stat", "file", "diff", "cmp", "comm", "which", "type", "jq", "basename", "dirname", "realpath", "readlink",
        "sleep", "wait", "exit", "return", "break", "continue", "set", "shopt", "shift", "du", "df", "ps", "pgrep", "lsof", "column", "nl",
        "shasum", "md5", "xxd", "od", "seq", "whoami", "uname", "id", "tree", "less", "more", "paste", "fold", "rev", "tac", "umask", "setopt", "unsetopt",
    ]
    /// Steps not worth naming, even in the "only read" line.
    private static let silent: Set = [
        "echo", "printf", "true", "false", ":", "test", "[", "[[", "sleep", "wait", "exit", "return", "break", "continue", "set", "shopt",
        "shift", "umask", "pwd", "seq", "date", "setopt", "unsetopt",
    ]
    private static let interpreters: Set = ["python", "python3", "node", "ruby", "perl", "php", "deno", "bun", "tsx", "osascript", "bash", "sh", "zsh"]
    private static let shells: Set = ["bash", "sh", "zsh"]
    /// Steps that cannot fail in practice, so a `cd` chained after them does happen.
    private static let sure: Set = ["mkdir", "cd", "set", "export", "true", ":", "echo", "printf", "pwd"]

    private func run(_ command: ShellCommand) {
        if command.before == .end || command.before == .background { chainAlwaysReaches = true }
        if command.before == .or { chainAlwaysReaches = false }
        var words = command.words[...]
        let blockStart = structure(&words, command)
        let given = words.prefix { assignment($0) != nil }
        words = words.dropFirst(given.count)
        if words.isEmpty { for word in given { if let (name, value) = assignment(word) { reader.assign(name, value) } } }
        let outer = (settings, loops, namesFolder)
        settings += given.map(setting)
        loops += command.words.filter { $0.each != nil }
        namesFolder = false
        if !words.isEmpty {
            classify(Array(words), command)
            if !Self.sure.contains(words.first!.text) { chainAlwaysReaches = false }
        }
        (settings, loops, namesFolder) = outer
        // A block's output is opened before the block runs, so before any "cd" in it.
        let after = reader.cwd
        if let folder = blockStart { reader.cwd = folder }
        command.writes.forEach(write)
        command.appends.forEach(append)
        reader.cwd = after
        // Piped or in the background, the block had its own shell.
        if let folder = blockStart, command.after == .pipe || command.after == .background {
            reader.cwd = folder
        }
    }

    private func setting(_ word: Word) -> String { word.text.count <= 200 ? word.text : word.text.prefix(200) + " … (cut short, see the full command)" }

    /// Takes the shell's own keywords off the front, leaving the command they apply to.
    /// When they close a block, returns the folder it started in.
    private func structure(_ words: inout ArraySlice<Word>, _ command: ShellCommand) -> String?? {
        var closed: String??
        while let first = words.first, !first.quoted {
            switch first.text {
            case "if", "while", "until": open(.branch, loops: first.text != "if")
            case "elif", "else": nextBranch()
            case "then", "do", "!": break
            case "fi", "done", "esac":
                if let block = blocks.popLast() {
                    reader.chain = block.chain
                    closed = .some(block.start)
                    let strayed = block.loop.map { strays.contains(.loop($0)) } ?? false
                    if block.left || strayed || reader.cwd != block.start {
                        if let loop = block.loop { found.insert(.loop(loop)) }
                        reader.cwd = nil
                    }
                }
            case "{": open(command.startsFunction ? .function : .group)
            case "}":
                if let block = blocks.popLast() {
                    reader.chain = block.chain
                    if block.kind == .function {
                        if reader.cwd != block.entry { movingFunctions.insert(block.name); found.insert(.movingFunction) }
                        reader.cwd = block.start
                    } else { closed = .some(block.start) }
                }
            case "time":
                words.removeFirst()
                words = words.drop { $0.text.hasPrefix("-") }
                continue
            case "function":
                words.removeFirst()
                guard let name = words.popFirst() else { return closed }
                reader.addFunction(name.text)
                if words.first?.text == "{" { words.removeFirst(); open(.function, name: name.text) }
                continue
            case "for", "select":
                open(.branch, loops: true)
                words.removeFirst()
                guard let name = words.popFirst() else { return closed }
                if words.first?.text == "in" {
                    let list = words.dropFirst()
                    reader.assign(name.text, !list.isEmpty && list.allSatisfy { $0.known && !$0.glob } ? .each(list.map(\.text)) : .unknown)
                    words = []
                } else { reader.forget(name.text) }
                continue
            case "case": open(.branch); words = []; return closed
            default: return closed
            }
            words.removeFirst()
        }
        return closed
    }

    private func assignment(_ word: Word) -> (String, ShellReader.Value)? {
        guard let eq = word.text.firstIndex(of: "=") else { return nil }
        let name = String(word.text[..<eq])
        if name.hasSuffix("+"), isName(String(name.dropLast())) { return (String(name.dropLast()), .unknown) }
        guard isName(name) else { return nil }
        return (name, word.known && !word.glob ? .one(String(word.text[word.text.index(after: eq)...])) : .unknown)
    }

    private func enter(_ word: Word?, _ command: ShellCommand) {
        // Its folder is not this command's folder.
        if command.piped || command.after == .pipe { return }
        moved = true
        let to = word.flatMap { $0.known && !$0.glob && $0.text != "-" ? path($0.text) : nil }
        if command.after == .or {
            let happens = to.map { state($0) == .folder } == true && reader.chain.later == nil && (command.before == .end || command.before == .and && chainAlwaysReaches)
            reader.chain.later = (reader.cwd, happens ? to : nil)
            return
        }
        guard let target = to else { reader.cwd = nil; return }
        let happens = state(target) == .folder && command.before != .or && (command.before != .and || chainAlwaysReaches)
        reader.cwd = target
        if !happens { reader.folderIsUnsure = true }
    }

    // MARK: - Commands

    private func classify(_ words: [Word], _ command: ShellCommand) {
        depth += 1
        defer { depth -= 1 }
        guard depth < 12 else { return reader.fail() }
        let first = words[0]
        let args = Array(words.dropFirst())
        guard first.known else { return show(.danger, words, "program only known when it runs") }
        let folder = first.text.contains("/") ? String(first.text[..<first.text.lastIndex(of: "/")!]) : nil
        let program = first.text.split(separator: "/").last.map(String.init) ?? first.text
        let isSystem = folder == nil || ["/bin", "/usr/bin", "/sbin", "/usr/sbin", "/usr/local/bin", "/opt/homebrew/bin"].contains(folder)
        let plain = args.filter { !$0.text.hasPrefix("-") || $0.text == "-" }
        /// Runs `body` in another folder, if one is given.
        func within(_ folder: String??, _ body: () -> Void) {
            guard let folder else { return body() }
            let outer = (reader.cwd, moved)
            (reader.cwd, moved) = (folder, true)
            body()
            (reader.cwd, moved) = outer
        }
        /// The folder a wrapper's own option asks for.
        func asked(_ flags: [String], before rest: ArraySlice<Word>) -> String?? {
            let own = Array(args.prefix(args.count - rest.count))
            for (n, word) in own.enumerated() {
                for flag in flags {
                    var value: Word?
                    if word.text == flag { value = n + 1 < own.count ? own[n + 1] : Word(known: false) }
                    else if flag.hasPrefix("--") ? word.text.hasPrefix(flag + "=") : word.text.hasPrefix(flag) {
                        value = Word(text: String(word.text.dropFirst(flag.count + (flag.hasPrefix("--") ? 1 : 0))), known: word.known)
                    }
                    if let value { return .some(value.known && !value.glob ? path(value.text) : nil) }
                }
            }
            return nil
        }
        func inner(_ rest: ArraySlice<Word>) { if !rest.isEmpty { classify(Array(rest), command) } }
        /// Drops a wrapper's own options, including the values some of them take.
        func options(_ valued: Set<String> = []) -> ArraySlice<Word> {
            var rest = args[...]
            while let flag = rest.first, flag.text.hasPrefix("-"), flag.text != "-" {
                rest.removeFirst()
                if flag.text == "--" { break }
                if valued.contains(flag.text) { rest = rest.dropFirst() }
            }
            return rest
        }

        switch program {
        case "sudo", "doas":
            let outer = admin
            admin = true
            let rest = options(["-u", "-g", "-p", "-C", "-h", "-U", "-r", "-t", "-D", "-R", "-T", "--user", "--group", "--chdir"])
            within(asked(["-D", "--chdir"], before: rest)) { inner(rest) }
            admin = outer
        case "command":
            if ["-v", "-V"].contains(args.first?.text) { return }
            inner(options())
        case "builtin", "exec", "nohup", "caffeinate", "setsid", "noglob", "nocorrect": inner(options(["-a", "-t", "-w"]))
        case "nice", "ionice": inner(options(["-n", "-c", "-p"]))
        case "stdbuf": inner(options(["-i", "-o", "-e"]))
        case "env":
            if args.contains(where: { $0.text.hasPrefix("-S") || $0.text.hasPrefix("--split-string") }) { return show(.danger, words, "can't be checked") }
            let rest = options(["-u", "-C", "-P", "--unset", "--chdir"])
            let given = rest.prefix { assignment($0) != nil }
            let outer = settings
            settings += given.map(setting)
            within(asked(["-C", "--chdir"], before: rest)) { inner(rest.dropFirst(given.count)) }
            settings = outer
        case "timeout", "gtimeout": inner(options(["-s", "-k", "--signal", "--kill-after"]).dropFirst())
        case "xargs": xargs(args, options(["-n", "-P", "-L", "-s", "-d", "-a", "-E", "-I", "-J", "-R", "-S", "--max-args", "--max-procs", "--max-lines", "--max-chars",
                                          "--delimiter", "--arg-file", "--replace"]), command)
        case "eval", "trap":
            guard let code = args.first, code.text != "-", !(program == "trap" && code.text.hasPrefix("-")) else { return }
            if program == "eval" ? !args.allSatisfy(\.known) : !code.known { return add(.danger, "Run", "code built while it runs", "can't be checked") }
            if program == "eval" {
                let text = args.map(\.text).joined(separator: " ")
                reader.nested(text)
                // Unlike other nested code, eval changes the folder for good.
                if text.contains(/\b(cd|pushd|popd)\b/) { reader.cwd = nil; moved = true }
                return
            }
            trapStarts.append(reader.cwd)
            within(strays.contains(.traps) ? .some(nil) : nil) { reader.nested(code.text) }
        case "source", ".":
            show(.run, words)
            reader.forgetAll()
        case "export", "local", "readonly", "declare", "typeset":
            for word in args {
                let exports = program == "export" || args.contains { $0.text.contains(/^-[A-Za-z]*x/) }
                guard let (name, value) = assignment(word) else {
                    if exports, isName(word.text) {
                        let now = if case .one(let v) = reader.value(of: word.text) { "=" + v } else { "" }
                        add(.run, "Set", setting(Word(text: word.text + now)), "for later steps")
                    }
                    continue
                }
                reader.assign(name, value)
                if exports { add(.run, "Set", setting(word), "for later steps") }
            }
        case "read", "mapfile", "readarray", "getopts", "unset", "let":
            for word in args { if let match = word.text.firstMatch(of: /^[A-Za-z_][A-Za-z0-9_]*/) { reader.forget(String(match.output)) } }
        case "printf" where args.first?.text == "-v": if args.count > 1 { reader.forget(args[1].text) }
        case "cd", "pushd": enter(plain.first ?? (program == "cd" ? Word(text: home) : nil), command)
        case "popd": reader.cwd = nil

        case "rm", "rmdir", "unlink", "trash", "shred": delete(plain, words)
        case "mkdir": options(["-m", "--mode"]).forEach(makeFolder)
        case "touch": plain.forEach { let p = place($0); if p.state != .file { add(.change, "Create", p.name, p.note) }; nowExists(p.path, .file) }
        case "install" where args.contains { $0.text == "-d" }: plain.forEach(makeFolder)
        case "install": show(.danger, words, "may replace files")
        case "cp", "ditto": transfer("Copy", args, words)
        case "mv": transfer("Move", args, words)
        case "ln": transfer("Link", args, words)
        case "chmod", "chown", "chgrp":
            let targets = args.filter { $0.text.firstMatch(of: /^-[RvfhHLPc]+$/) == nil && !$0.text.hasPrefix("--") }.dropFirst()
            targets.isEmpty ? show(.change, words) : add(.change, "Change permissions of", targets.map { place($0).name }.joined(separator: ", "))
        case "tee": plain.forEach(args.contains { $0.text == "-a" || $0.text == "--append" } ? append : write)
        case "mktemp":
            if args.contains(where: { $0.text.contains(/^-[a-z]*t/) || $0.text.hasPrefix("--tmpdir") }) { return }
            for word in plain where !word.text.hasPrefix("${TMPDIR:-/tmp}/") {
                let p = place(word)
                if let path = p.path, [temp + "/", "/tmp/", "/private/tmp/"].contains(where: path.hasPrefix) { continue }
                add(.change, "Create", p.name, p.note)
            }
        case "truncate", "dd": show(.danger, words, "can overwrite files")
        case "sed", "gsed": sed(args, words)
        case "awk", "gawk":
            var code = args
            while let flag = code.first, flag.text.hasPrefix("-F") || flag.text == "-v" { code.removeFirst(flag.text.count > 2 ? 1 : min(2, code.count)) }
            if code.contains(where: { $0.text.contains(/[>|]|system\s*\(/) || $0.text.hasPrefix("-i") || $0.text.hasPrefix("-f") || !$0.known }) {
                add(.run, "Run", "awk code written in this command", "can change files; not checked")
            } else { read("awk") }
        case "find": find(args, command)
        case "git": git(args, words)
        case "gh": gh(args, words)
        case "curl", "wget": download(program, args, words)
        case "ssh", "scp", "rsync", "sftp": show(.danger, words, verb: "Connect", "can change things on both ends")
        case "kill", "pkill", "killall": show(.change, words, verb: "Stop")
        case "npm", "pnpm", "yarn", "bun", "pip", "pip3", "brew", "uv", "cargo", "gem":
            if args.count == 1, ["-v", "-V", "--version"].contains(args[0].text) { return }
            let sub = plain.first?.text ?? (args.isEmpty ? "install" : "")
            if ["install", "i", "add", "ci", "update", "upgrade", "sync"].contains(sub) { show(.change, words, verb: "Install", prefix: "packages: ") }
            else if ["remove", "uninstall", "rm"].contains(sub) { show(.change, words, verb: "Remove", prefix: "packages: ") }
            else if ["publish", "deploy"].contains(sub) { show(.danger, words, verb: "Publish") }
            else { show(.run, words) }
        case _ where Self.interpreters.contains(program): interpret(program, args, words, command)
        case _ where Self.readers.contains(program) && isSystem:
            if canWrite(program, args, plain) { return show(.danger, words, "can write files or run code") }
            // "cat" with no file only passes text along.
            if !Self.silent.contains(program) || settingsMayRunCode && ["sleep", "seq", "date"].contains(program), !(program == "cat" && plain.isEmpty) { read(program) }
        case _ where folder == nil && reader.functions.contains(program):
            // Its steps were listed where it was written.
            if functionStarts.contains(where: { $0 != reader.cwd }) { found.insert(.functions) }
            if movingFunctions.contains(program) || movingFunctions.contains("") || strays.contains(.movingFunction) { reader.cwd = nil }
        default: show(.run, words)
        }
    }

    /// Options that make an otherwise harmless reader write a file or start a program.
    private func canWrite(_ program: String, _ args: [Word], _ plain: [Word]) -> Bool {
        func has(_ pattern: Regex<Substring>) -> Bool { args.contains { $0.text.firstMatch(of: pattern) != nil } }
        return switch program {
        case "sort": has(/^-[A-Za-z]*o|^--output|^--compress-program|^--files0/)
        case "uniq": plain.count > 1
        case "tree": has(/^-[A-Za-z]*o|^--output/)
        case "xxd": plain.count > 1 || has(/^-[a-z]*r/)
        case "rg": has(/^--pre(?:=|$)|^--hostname-bin/)
        case "less", "more": has(/^\+|^-[A-Za-z]*[oOk]|^--/)
        case "date": has(/^-s|^--set/)
        case "file": has(/^-C|^--compile/)
        default: false
        }
    }

    private func xargs(_ all: [Word], _ rest: ArraySlice<Word>, _ command: ShellCommand) {
        guard !rest.isEmpty else { return }
        let options = all.prefix(all.count - rest.count)
        var token: String?
        for (n, word) in options.enumerated() {
            if ["-I", "-J", "--replace"].contains(word.text) { token = n + 1 < options.count ? options[n + 1].text : "{}" }
            else if word.text.hasPrefix("-I") { token = String(word.text.dropFirst(2)) }
        }
        let outer = listed
        defer { listed = outer }
        listed = token == nil
        classify(rest.map { word in
            var w = word
            if let token, !token.isEmpty, w.text.contains(token) { w.known = false }
            return w
        }, command)
    }

    private func sed(_ args: [Word], _ words: [Word]) {
        let (scripts, files) = split(args, scriptFlags: "ef")
        if args.contains(where: { $0.text.contains(/^-[nErsuzal]*i|^--in-place/) }) { return edit(files, words) }
        // The w and e commands write files and run programs, so only scripts known to do neither count as reading.
        guard scripts.allSatisfy({ $0.known && ($0.text.contains(/^(-[nErsuzal]*e?|--expression|--quiet|--silent)$/) || Self.sedOnlyReads($0.text)) }) else {
            return show(.danger, words, "can write files or run code")
        }
        read("sed")
    }

    /// True for a script made only of printing, deleting and plain substitution.
    private static func sedOnlyReads(_ script: String) -> Bool {
        var rest = Substring(script.hasPrefix("--expression=") ? String(script.dropFirst(13)) : script)
        let address = /(?:[0-9]+|\$|\/(?:\\.|\[\^?\]?[^\]\/\n]*\]|[^\/\\\[\n])*\/)/
        let end = /[ \t]*(?=[;}\n]|$)/
        // A delimiter inside [brackets] is refused, as sed versions disagree on what it means.
        let substitute = /s([\/|#,:@~!])(?:\\.|\[\^?\]?(?:(?!\1)[^\]\n])*\]|(?!\1)[^\\\[\n])*\1(?:\\.|(?!\1)[^\\\n])*\1[gpI0-9]*/
        while true {
            rest = rest.drop { " \t\n;{}".contains($0) }
            if rest.isEmpty { return true }
            if let first = rest.prefixMatch(of: address) {
                rest = rest[first.range.upperBound...]
                if rest.first == "," {
                    guard let second = rest.dropFirst().prefixMatch(of: address) else { return false }
                    rest = rest[second.range.upperBound...]
                }
                rest = rest.drop { " \t!".contains($0) }
                if rest.first == "{" { continue }
            }
            if let match = rest.prefixMatch(of: substitute) { rest = rest[match.range.upperBound...] }
            else if let letter = rest.first, "pdqPDGHNhgx=".contains(letter) { rest = rest.dropFirst() }
            else { return false }
            guard let match = rest.prefixMatch(of: end) else { return false }
            rest = rest[match.range.upperBound...]
        }
    }

    /// Splits what sed or perl was given into its flags and script, and the files it works on.
    private func split(_ args: [Word], scriptFlags: String) -> (scripts: [Word], files: [Word]) {
        var scripts: [Word] = [], out: [Word] = [], scriptGiven = false, skip = false
        for word in args {
            if skip { skip = false; scripts.append(word); continue }
            if word.text.isEmpty { continue }
            if word.text.hasPrefix("-"), word.text.count > 1 {
                scripts.append(word)
                if word.text.hasPrefix("--expression=") || word.text.hasPrefix("--file=") { scriptGiven = true }
                else if ["--expression", "--file"].contains(word.text)
                    || word.text.contains(/^-[A-Za-z0-9]+$/) && !word.text.hasPrefix("-i") && scriptFlags.contains(word.text.last!) { skip = true; scriptGiven = true }
                continue
            }
            out.append(word)
        }
        return scriptGiven ? (scripts, out) : (scripts + out.prefix(1), Array(out.dropFirst()))
    }

    private func interpret(_ program: String, _ args: [Word], _ words: [Word], _ command: ShellCommand) {
        if args.count == 1, ["--version", "-V", "-v"].contains(args[0].text) { return }
        let shell = Self.shells.contains(program)
        func code(_ source: String, _ level: Action.Level, _ note: String) {
            namesFolder = true
            add(level, "Run", "\(program) code \(source)", note)
        }
        var n = 0
        // Only options before the script belong to the interpreter.
        while n < args.count, args[n].text.hasPrefix("-"), args[n].text != "-" {
            let flag = args[n].text
            if program == "perl", flag.contains(/^-[pnlaw0-9]*i/) { return edit(split(args, scriptFlags: "eE").files, words) }
            let isCode = switch program {
            case _ where shell: flag.contains(/^-[a-z]*c[a-z]*$/)
            case "python", "python3": flag.contains(/^-[A-Za-z]*c$/)
            case "perl", "ruby": flag.contains(/^-[A-Za-z0-9]*[eE]$/)
            default: ["-e", "-p", "-pe", "--eval", "--print", "-r"].contains(flag) && !(program != "php" && flag == "-r") || flag.hasPrefix("--eval=")
            }
            if isCode {
                guard shell else { return code("written in this command", .run, "can change files; not checked") }
                guard n + 1 < args.count, args[n + 1].known else { return add(.danger, "Run", "code built while it runs", "can't be checked") }
                return reader.nested(args[n + 1].text)
            }
            n += shell && ["-o", "+o", "-O"].contains(flag) ? 2 : 1
        }
        if n >= args.count || args[n].text == "-" || (shell && args.contains { $0.text == "-s" }) {
            if command.hereText { return code("written in this command", .run, "can change files; not checked") }
            if command.piped { return code("from the previous step", .danger, "can't be checked") }
        }
        if args.first?.text == "eval" { return code("written in this command", .run, "can change files; not checked") }
        show(.run, words)
    }

    private func find(_ args: [Word], _ command: ShellCommand) {
        let roots = args.drop { $0.text.contains(/^-[EHLPXdsx]+$|^-f$/) }.prefix { !$0.text.hasPrefix("-") && !["(", "!"].contains($0.text) }
        let place = "files found in " + (roots.isEmpty ? [Word(text: ".")] : Array(roots)).map(wholeName).joined(separator: ", ")
        let every = (["every match"] + unknown(Array(roots))).joined(separator: "; ")
        var harmless = true, n = 0
        while n < args.count {
            switch args[n].text {
            case "-delete": add(.danger, "Delete", place, every); harmless = false
            case "-fprint", "-fprint0", "-fprintf", "-fls":
                if n + 1 < args.count { write(args[n + 1]) }
                harmless = false
            case "-exec", "-execdir", "-ok", "-okdir":
                let inner = args[(n + 1)...].prefix { $0.text != ";" && $0.text != "+" }
                harmless = false
                // The "dir" forms run in the folder of each file found.
                let outer = (reader.cwd, moved)
                defer { (reader.cwd, moved) = outer }
                if args[n].text.hasSuffix("dir") { (reader.cwd, moved) = (nil, true) }
                n += inner.count
                if ["rm", "/bin/rm", "trash", "unlink"].contains(inner.first?.text) {
                    let named = inner.dropFirst().filter { !$0.text.hasPrefix("-") && !$0.text.contains("{}") }
                    if !named.isEmpty { delete(Array(named), Array(inner)) }
                    if named.isEmpty || inner.contains(where: { $0.text.contains("{}") }) { add(.danger, "Delete", place, every) }
                } else if !inner.isEmpty {
                    classify(inner.map { word in
                        var w = word
                        if w.text.contains("{}") { w.known = false; w.glob = false }
                        return w
                    }, command)
                }
            default: break
            }
            n += 1
        }
        if harmless { read("find") }
    }

    private func git(_ all: [Word], _ words: [Word]) {
        let outer = (reader.cwd, moved)
        defer { (reader.cwd, moved) = outer }
        namesFolder = true
        var args = all[...]
        var reconfigured = false
        while let flag = args.first, flag.text.hasPrefix("-") {
            args.removeFirst()
            if flag.text != "-c" { moved = true }
            switch flag.text {
            case "-C": let to = args.popFirst(); reader.cwd = to.flatMap { $0.known && !$0.glob ? path($0.text) : nil }
            case "-c", "--exec-path", "--config-env": args = args.dropFirst(); reconfigured = true
            case "--git-dir", "--work-tree": args = args.dropFirst(); reader.cwd = nil
            case _ where flag.text.hasPrefix("--work-tree=") || flag.text.hasPrefix("--git-dir="): reader.cwd = nil
            default: break
            }
        }
        guard let subcommand = args.popFirst() else { return }
        let sub = subcommand.text
        let plain = args.filter { !$0.text.hasPrefix("-") }
        let names = plain.map(\.text).joined(separator: " ")
        func has(_ pattern: Regex<Substring>) -> Bool { args.contains { $0.text.firstMatch(of: pattern) != nil } }
        func other() { show(.change, words) }
        /// Counts as reading only when nothing about it could change something.
        func reads(_ safe: Bool = true) { safe && !reconfigured && !has(/^--output|^--open-files|^-O|^--ext-diff|^--upload-pack/) ? read("git " + sub) : show(.change, words) }
        func discard(_ files: [Word]) { namesFolder = false; files.forEach { let p = place($0); add(.danger, "Discard", "unsaved changes to " + p.name, p.note) } }

        switch sub {
        case "status", "log", "diff", "show", "rev-parse", "ls-files", "ls-tree", "ls-remote", "merge-base", "rev-list", "cat-file", "blame",
             "grep", "describe", "for-each-ref", "check-ignore", "show-ref", "shortlog", "name-rev", "merge-tree", "diff-tree", "diff-index", "diff-files", "count-objects":
            reads()
        case "fetch": reads(!has(/^-[A-Za-z]*f|^--force/) && !plain.contains { $0.text.contains(":") && !$0.text.contains("://") && !$0.text.contains("@") || $0.text.hasPrefix("+") })
        case "reflog": reads(plain.isEmpty || ["show", "exists"].contains(plain[0].text))
        case "symbolic-ref": reads(plain.count <= 1 && !has(/^-d|^--delete/))
        case "add": add(.change, "Stage", "changes for a commit")
        case "commit": add(.change, "Commit", "changes to git", has(/^--amend/) ? "rewrites the last commit" : nil)
        case "push":
            if has(/^--delete|^-[A-Za-z]*d/) { return add(.danger, "Delete", "remote branch " + plain.dropFirst().map(\.text).joined(separator: " ")) }
            if let gone = plain.first(where: { $0.text.hasPrefix(":") }) { return add(.danger, "Delete", "remote branch " + gone.text.dropFirst()) }
            let force = has(/^-[A-Za-z]*f|^--force|^--mirror|^--prune|^\+/)
            let to = names.isEmpty ? "the current branch" : names
            force ? add(.danger, "Force push", to, "rewrites the remote branch") : add(.change, "Push", to)
        case "reset":
            let refs = plain.filter { $0.text != "HEAD" }
            if has(/^--hard/) { add(.danger, "Discard", "unsaved changes in git", refs.first.map { "also moves the branch to \($0.text)" }) }
            else if has(/^--(?:merge|keep|soft)/) || (refs.first.map { $0.text.contains(/[~^]|^[0-9a-f]{7,40}$|^origin\//) } ?? false) { show(.danger, words, "moves the branch") }
            else if let first = plain.first, first.text != "HEAD", !args.contains(where: { $0.text == "--" }), !plain.allSatisfy({ (place($0).state ?? .missing) != .missing }) {
                show(.danger, words, "moves the branch")
            } else { add(.change, "Unstage", names.isEmpty ? "changes in git" : names) }
        case "clean":
            if has(/^-[A-Za-z]*n|^--dry-run/) { return reads() }
            namesFolder = false
            add(.danger, "Delete", "files git doesn't track" + (reader.cwd.map { " in " + short($0, whole: true) } ?? ""), reader.cwd == nil ? "exact location unknown" : nil)
        case "restore":
            if has(/^--staged|^-S/), !has(/^--worktree|^-[A-Za-z]*W/) { return add(.change, "Unstage", names) }
            plain.isEmpty ? show(.danger, words) : discard(plain)
        case "checkout", "switch":
            let paths = sub == "switch" ? [] : args.firstIndex { $0.text == "--" }.map { Array(args[($0 + 1)...]) }
                ?? (has(/^-[bB]|^--orphan/) ? [] : plain.count > 1 ? Array(plain.dropFirst()) : plain.filter { $0.text == "." || $0.text.hasSuffix("/") || (place($0).state ?? .missing) != .missing || looksLikeFile($0.text) })
            if !paths.isEmpty { return discard(paths) }
            if has(/^-[A-Za-z]*[BC]|^--force-create/) { add(.danger, "Reset", "branch " + names, "drops commits only that branch had") }
            else if has(/^-[A-Za-z]*f|^--force|^--discard-changes/) { add(.danger, "Discard", "unsaved changes, then switch to " + names) }
            else { add(.change, "Switch", "to branch " + (names.isEmpty ? "(see the full command)" : names), sub == "checkout" && reader.cwd == nil && plain.count == 1 && !has(/^-b|^--orphan|^--detach/) ? "or discards changes to a folder of that name" : nil) }
        case "branch":
            if has(/^-[A-Za-z]*[dD]|^--delete/) { return add(.danger, "Delete", "branch " + names) }
            let listing = has(/^-l|^--list|^--contains|^--no-contains|^--merged|^--no-merged|^--points-at/)
            (plain.isEmpty || listing) && !has(/^-[A-Za-z]*[fmMcCu]|^--(?:force|move|copy|set|unset|edit|track)/) ? reads() : other()
        case "tag":
            if has(/^-d|^--delete/) { add(.danger, "Delete", "tag " + names) } else { reads(has(/^-l|^--list|^--contains|^--points-at/) || (plain.isEmpty && args.isEmpty)) }
        case "stash":
            switch plain.first?.text {
            case "list", "show": reads()
            case "drop", "clear": add(.danger, "Discard", "stashed changes")
            case "pop", "apply": add(.change, "Bring back", "stashed changes")
            case nil, "push", "save": add(.change, "Set aside", "unsaved changes (git stash)")
            default: other()
            }
        case "worktree":
            switch plain.first?.text {
            case "list": reads()
            case "remove": add(.danger, "Delete", "worktree " + plain.dropFirst().map(wholeName).joined(separator: ", "), ((has(/^-f|^--force/) ? ["even with unsaved work"] : []) + unknown(Array(plain.dropFirst()))).joined(separator: "; ").nonEmpty)
            default: other()
            }
        case "rm":
            if !has(/^--cached/) { namesFolder = false }
            has(/^--cached/) ? add(.change, "Stop tracking", names) : delete(Array(plain), words)
        case "mv": namesFolder = false; transfer("Move", Array(args), words)
        case "config": reads(has(/^--get|^--list|^-l$|^--show/) || (plain.count == 1 && args.count == 1) || ["get", "list"].contains(plain.first?.text))
        case "remote": reads(plain.isEmpty || ["show", "get-url"].contains(plain[0].text))
        default: other()
        }
    }

    private func looksLikeFile(_ name: String) -> Bool { name.contains(/\.[A-Za-z]{1,5}$/) }

    private func gh(_ all: [Word], _ words: [Word]) {
        var args: [Word] = [], skip = false
        for word in all {
            if skip { skip = false; continue }
            if ["-R", "--repo"].contains(word.text) { skip = true; continue }
            args.append(word)
        }
        let plain = args.filter { !$0.text.hasPrefix("-") }.map(\.text)
        namesFolder = true
        if plain.starts(with: ["pr", "merge"]) {
            let named = plain.dropFirst(2)
            return add(.danger, "Merge", "pull request " + (named.first { Int($0) != nil || $0.contains("/pull/") } ?? named.first ?? "for this branch"))
        }
        if plain.first == "api" {
            var method: String?, sends = false, changes = false
            for (n, word) in args.enumerated() {
                if word.text == "-X" || word.text == "--method" { method = n + 1 < args.count ? args[n + 1].text : "" }
                else if word.text.hasPrefix("--method=") { method = String(word.text.dropFirst(9)) }
                else if word.text.hasPrefix("-X") { method = String(word.text.dropFirst(2)) }
                else if word.text.contains(/^-[fF]|^--field|^--raw-field|^--input/) { sends = true }
                if word.text.contains("mutation") || word.text.contains("=@") || !word.known { changes = true }
            }
            let isRead = plain.contains("graphql") ? !changes && !args.contains { $0.text.hasPrefix("--input") } : method.map { $0.uppercased() == "GET" } ?? !sends
            return isRead ? read("gh api") : show(.danger, words, verb: "Change", prefix: "GitHub: ")
        }
        let verb = plain.dropFirst().first ?? plain.first ?? ""
        if ["view", "list", "diff", "checks", "status", "watch"].contains(verb) || plain.first == "search" { return read("gh " + plain.prefix(2).joined(separator: " ")) }
        show(["delete", "close", "archive"].contains(verb) ? .danger : .change, words, verb: "Change", prefix: "GitHub: ")
    }

    /// Long options of curl and wget whose next word is a value, not an address.
    private static let takesValue: Set = [
        "--data", "--data-raw", "--data-binary", "--data-ascii", "--data-urlencode", "--json", "--form", "--form-string", "--header", "--user", "--password",
        "--user-agent", "--referer", "--cookie", "--cookie-jar", "--cacert", "--cert", "--key", "--output", "--output-dir", "--output-document", "--output-file",
        "--directory-prefix", "--upload-file", "--request", "--method", "--post-data", "--post-file", "--body-data", "--body-file", "--max-time", "--connect-timeout",
        "--timeout", "--tries", "--retry", "--retry-delay", "--retry-max-time", "--resolve", "--proxy", "--write-out", "--dump-header", "--save-cookies",
        "--load-cookies", "--trace", "--trace-ascii", "--stderr", "--limit-rate", "--max-redirs", "--range", "--unix-socket", "--http-user", "--http-password",
        "--oauth2-bearer", "--connect-to", "--proxy-user", "--proxy-header", "--aws-sigv4",
    ]

    private func download(_ program: String, _ args: [Word], _ words: [Word]) {
        let curl = program == "curl"
        written = words.map(\.text).joined(separator: " ")
        // Short options that take a value, which may be stuck to them: -sofile, -XPOST.
        let valued = Set(curl ? "AbcCdDeEFHKmoPQrtTuUwxXyYz" : "OoaePtTwQiUABDIXRl")
        var sends = false, names = false, outputs: [Word] = [], others: [Word] = [], folder: Word?, n = 0
        func method(_ m: String) { if !["GET", "HEAD", "OPTIONS"].contains(m.uppercased()) { sends = true } }
        while n < args.count {
            let word = args[n]
            let next = n + 1 < args.count ? args[n + 1] : nil
            n += 1
            if word.text.hasPrefix("--") {
                let name = String(word.text.prefix { $0 != "=" })
                let value: Word? = name.count < word.text.count ? Word(text: String(word.text.dropFirst(name.count + 1)), known: word.known) : next
                if name.hasPrefix("--data") || name.hasPrefix("--form") || name.hasPrefix("--post") || name.hasPrefix("--body") || ["--json", "--upload-file"].contains(name) { sends = true }
                if ["--request", "--method"].contains(name) { method(value?.text ?? "") }
                if ["--output", "--dump-header", "--cookie-jar", "--output-document", "--output-file", "--save-cookies", "--trace", "--trace-ascii", "--stderr"].contains(name), let value { outputs.append(value) }
                if ["--output-dir", "--directory-prefix"].contains(name) { folder = value }
                if name == "--url", name.count < word.text.count, let value { others.append(value) }
                if name.hasPrefix("--remote-name") { names = true }
                if name.count == word.text.count, Self.takesValue.contains(name) { n += 1 }
                if ["--config", "--execute", "--input-file", "--next"].contains(name) { written = ""; return show(.danger, words, "not fully checked") }
                continue
            }
            guard word.text.hasPrefix("-"), word.text.count > 1 else { others.append(word); continue }
            var letters = word.text.dropFirst()
            while let letter = letters.popFirst() {
                guard valued.contains(letter) else { if curl && letter == "O" { names = true }; continue }
                let value: Word? = letters.isEmpty ? next : Word(text: String(letters), known: word.known)
                if letters.isEmpty { n += 1 }
                if curl {
                    if "dFT".contains(letter) { sends = true }
                    if letter == "X" { method(value?.text ?? "") }
                    if "oDc".contains(letter), let value { outputs.append(value) }
                    if letter == "K" { written = ""; return show(.danger, words, "not fully checked") }
                } else {
                    if "Ooa".contains(letter), let value { outputs.append(value) }
                    if letter == "P" { folder = value }
                    if "ie".contains(letter) { written = ""; return show(.danger, words, "not fully checked") }
                }
                break
            }
        }
        // Leaves out values of long options, such as the 5 in "--max-time 5".
        var urls = others.filter { !$0.known || $0.text.contains(/^[^\s\/]*:\/\/|^localhost|^[^\s\/]*[A-Za-z0-9\]][.:][^\s\/]+/) && Double($0.text) == nil }
        if urls.isEmpty { urls = args.filter { $0.text.contains("://") } }
        func url(_ word: Word) -> URL? { URL(string: word.text.contains("://") ? word.text : "http://" + word.text) }
        let hosts = urls.map { word in
            guard let host = url(word)?.host(), word.known || word.text.contains("://") else { return word.known ? word.text : "an address not written out (\(word.text))" }
            return host + (url(word)?.port.map { ":\($0)" } ?? "")
        }
        let to = hosts.isEmpty ? "an address not written out" : hosts.joined(separator: ", ")
        sends ? add(.danger, "Send data", "to " + to) : add(.run, "Download", "from " + to)
        written = ""
        func inFolder(_ word: Word) -> Word {
            guard let folder, !word.text.hasPrefix("/") else { return word }
            return Word(text: folder.text + "/" + word.text, known: folder.known && !folder.glob && word.known)
        }
        outputs.filter { $0.text != "-" }.forEach { write(curl ? inFolder($0) : $0) }
        if names || (!curl && outputs.isEmpty && !args.contains { $0.text == "--spider" }) {
            for word in urls {
                let name = url(word)?.lastPathComponent ?? ""
                write(inFolder(Word(text: name.isEmpty || name == "/" ? "index.html" : name, known: word.known)))
            }
            if urls.isEmpty { add(.danger, "Write", "a downloaded file", "exact location unknown") }
        }
    }
}

private extension String { var nonEmpty: String? { isEmpty ? nil : self } }
