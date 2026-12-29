import Foundation
import Testing
@testable import ApprovalsCore

@Suite struct SummaryTests {
    /// Files that exist in these tests. Everything else is missing.
    private let disk: [String: FileState] = ["/repo/src/a.ts": .file, "/repo/dist": .folder, "/tmp/T/old.txt": .file]

    private func rows(_ command: String, cwd: String? = "/repo") -> [String] {
        summarize(command, cwd: cwd, home: "/Users/me", temp: "/tmp/T", state: { disk[$0] ?? .missing }).actions.map {
            [$0.verb, $0.target, $0.note.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")
        }
    }

    @Test func theScreenshotCase() {
        #expect(rows("R=${TMPDIR%/}/check; cat > $R/tools/a.js <<'EOF'\nrm -rf / ; for (const x of y) { a > b }\nEOF")
            == ["Write temp folder/check/tools/a.js (new file)"])
    }

    @Test(arguments: [
        ("rm -rf dist", ["Delete /repo/dist (whole folder)"]),
        ("rm src/a.ts gone.txt", ["Delete /repo/src/a.ts", "Delete /repo/gone.txt (not there right now)"]),
        ("rm -rf ~/x", ["Delete ~/x (not there right now)"]),
        ("rm *.log", ["Delete /repo/*.log (every match)"]),
        ("rm -rf \"$UNKNOWN/x\"", ["Delete $UNKNOWN/x (exact location unknown)"]),
        ("cd /repo/dist && rm a", ["Delete /repo/dist/a (not there right now)"]),
        ("(cd /elsewhere); rm src/a.ts", ["Delete /repo/src/a.ts"]),
        ("cd $(mktemp -d) && rm a", ["Delete a (exact location unknown)"]),
        ("for f in a b; do rm $f; done", ["Delete $f (for each of: a, b)"]),
        ("find . -name x -delete", ["Delete files found in /repo (every match)"]),
        ("ls | xargs rm -f", ["Delete files listed by the previous step", "Only read: ls"]),
        ("if true; then rm src/a.ts; fi", ["Delete /repo/src/a.ts"]),
        ("sudo rm src/a.ts", ["Delete /repo/src/a.ts (as administrator)"]),
        ("bash -c 'rm src/a.ts'", ["Delete /repo/src/a.ts"]),
        ("echo $(rm src/a.ts)", ["Delete /repo/src/a.ts"]),
        ("echo `rm src/a.ts`", ["Delete /repo/src/a.ts"]),
        ("cat <<EOF\n$(rm src/a.ts)\nEOF", ["Delete /repo/src/a.ts"]),
        ("trap 'rm src/a.ts' EXIT", ["Delete /repo/src/a.ts"]),
        ("clean() { rm src/a.ts; }; clean", ["Delete /repo/src/a.ts"]),
        ("case $1 in a) rm src/a.ts;; esac", ["Delete /repo/src/a.ts"]),
        ("case $1 in *a*|\"b\"*) ls;; *) rm src/a.ts; esac; rm gone", ["Delete /repo/src/a.ts", "Delete /repo/gone (not there right now)", "Only read: ls"]),
        ("for f in $L; do case $f in a|b|c) rm src/a.ts;; esac; done", ["Delete /repo/src/a.ts"]),
        ("X=a; X=b; rm $X", ["Delete $X (exact location unknown)"]),
        ("/bin/rm src/a.ts", ["Delete /repo/src/a.ts"]),
        ("\\rm src/a.ts", ["Delete /repo/src/a.ts"]),
        ("# rm nothing\ntrue && rm src/a.ts # why", ["Delete /repo/src/a.ts"]),
    ])
    func deletes(command: String, expected: [String]) { #expect(rows(command) == expected) }

    @Test(arguments: [
        ("echo hi > src/a.ts", ["Replace src/a.ts (already exists)"]),
        ("echo hi > new.txt 2>&1", ["Write new.txt (new file)"]),
        ("echo hi >> src/a.ts", ["Add to src/a.ts"]),
        ("ls 2>/dev/null >&2 | tee src/a.ts", ["Replace src/a.ts (already exists)", "Only read: ls"]),
        ("sed -i '' 's/a>b/c/' src/a.ts", ["Edit src/a.ts"]),
        ("perl -pi -e 's/a/b/' src/a.ts", ["Edit src/a.ts"]),
        ("cp src/a.ts b.ts", ["Copy src/a.ts → b.ts (new file)"]),
        ("cp b.ts src/a.ts", ["Copy b.ts → src/a.ts (replaces the existing file)"]),
        ("mv src/a.ts dist", ["Move src/a.ts → dist (into that folder)"]),
        ("echo x > /private/tmp/claude-501/-Users-me-repo/ab-12/scratchpad/r/x.mjs", ["Write Claude's scratchpad/r/x.mjs (new file)"]),
        ("[[ a > b ]] && mkdir -p out", ["Create folder out"]),
    ])
    func changesToFiles(command: String, expected: [String]) { #expect(rows(command) == expected) }

    @Test(arguments: [
        ("git add -A && git commit -m 'rm x; y > z'", ["Commit changes to git"]),
        ("git push origin main", ["Push origin main"]),
        ("git push --force-with-lease origin x", ["Force push origin x (rewrites the remote branch)"]),
        ("git push origin --delete x", ["Delete remote branch x"]),
        ("git -C /repo reset --hard HEAD~1", ["Discard unsaved changes in git (also moves the branch to HEAD~1)"]),
        ("git checkout -- src/a.ts", ["Discard unsaved changes to src/a.ts"]),
        ("cd $X; git checkout src/gone.ts", ["Discard unsaved changes to src/gone.ts (exact location unknown)"]),
        ("git checkout feat/x", ["Switch to branch feat/x"]),
        ("git branch -D x", ["Delete branch x"]),
        ("gh pr merge 12 --squash", ["Merge pull request 12"]),
        ("npm install left-pad", ["Install packages: npm install left-pad"]),
        ("curl -s https://x.com/a -d @f", ["Send data to x.com"]),
        ("curl -s https://x.com/a", ["Download from x.com"]),
        ("pnpm test --run", ["Run pnpm test --run"]),
        ("python3 - <<'E'\nimport os\nE", ["Run python3 code written in this command (can change files; not checked)"]),
        ("node -e 'x()'", ["Run node code written in this command (can change files; not checked)"]),
        ("$TOOL --go", ["Run $TOOL --go (program only known when it runs)"]),
        ("grep a b | while read f; do . ./env.sh; done", ["Run . ./env.sh", "Only read: grep"]),
        ("eval \"$X\"", ["Run code built while it runs (can't be checked)"]),
    ])
    func otherActions(command: String, expected: [String]) { #expect(rows(command) == expected) }

    @Test func readOnlyStepsAreFoldedTogetherAndComeLast() {
        #expect(rows("cat a | grep b; git status; rm src/a.ts; cat c") == ["Delete /repo/src/a.ts", "Only read: cat, grep, git status"])
    }

    @Test func themostDestructiveComesFirst() {
        #expect(rows("pnpm test; echo x > n; rm src/a.ts").map { $0.split(separator: " ")[0] } == ["Delete", "Write", "Run"])
    }

    @Test(arguments: ["echo 'unclosed", "echo $(ls", "cat <<EOF\nno end", "echo $(case x in a) rm b;; esac)", "echo \"$(ls\""])
    func admitsWhenItCannotReadTheCommand(command: String) {
        #expect(!summarize(command, cwd: "/repo", home: "/Users/me", temp: "/tmp/T", state: { _ in .missing }).complete)
    }

    // MARK: Transcripts

    private func transcript(at path: String, name: String = "Bash", padding: Int = 0) throws -> Transcript {
        let root = URL(filePath: NSTemporaryDirectory()).appending(path: "claude-\(UUID().uuidString)")
        let file = root.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let line = #"{"cwd":"/repo","message":{"content":[{"type":"tool_use","name":"\#(name)","id":"toolu_1","input":{"command":"ls","description":"List files"}}]}}"#
        try (String(repeating: "x", count: padding) + "\n" + line + "\n").write(to: file, atomically: true, encoding: .utf8)
        return Transcript(projects: root)
    }

    @Test(arguments: ["project/s.jsonl", "project/s/subagents/agent-1.jsonl"])
    func findsTheCallInASessionOrItsSubagents(path: String) throws {
        let t = try transcript(at: path, padding: 9_000_000)
        let found = try #require(t.call(session: "s", tool: "toolu_1", command: "ls", since: .now))
        #expect(found.note == "List files" && found.cwd == "/repo")
        #expect(t.call(session: "s", tool: "toolu_1", command: "rm x", since: .now) == nil)
        #expect(t.call(session: "../project/s", tool: "toolu_1", command: "ls", since: .now) == nil)
    }

    @Test func anotherToolWithACommandFieldIsNotAShellCommand() throws {
        #expect(try transcript(at: "p/s.jsonl", name: "mcp__ssh__exec").call(session: "s", tool: "toolu_1", command: "ls", since: .now) == nil)
    }
}
