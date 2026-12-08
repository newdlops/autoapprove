import Foundation
import AutoApproveCore

private struct DeletionGuardCase {
    let number: String
    let expected: SystemCommandRisk.Rule?
    let commands: [String]
    let cwd: String?

    init(_ number: String, _ expected: SystemCommandRisk.Rule?, _ commands: String..., cwd: String? = nil) {
        self.number = number
        self.expected = expected
        self.commands = commands
        self.cwd = cwd
    }
}

private enum GuardTestFiles {
    static let home = "/Users/guard-fixture"
    static let project = home + "/work/proj"

    static var context: GuardPaths {
        var entries: [String: GuardPaths.Node] = ["/": .directory]
        func add(_ path: String, _ node: GuardPaths.Node) {
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty && entries[parent] == nil {
                entries[parent] = .directory
                parent = (parent as NSString).deletingLastPathComponent
            }
            entries[path] = node
        }
        let directories = [
            home + "/Desktop", home + "/Documents", home + "/Downloads", home + "/Library/Caches",
            "/fixture-alternate-temp/cloned/.git", home + "/work/other-repo/.git", project + "/third_party/dep/.git",
            project + "/wt/feat-a/node_modules", project + "/wt/feat-b/node_modules", project + "/wt/busy",
            project + "/app/[id]", project + "/build", project + "/dist", project + "/node_modules",
            project + "/.git/worktrees/feat-a", "/private/tmp/x-clone/.git", "/private/tmp/x-wt-a/node_modules",
            home + "/work/x-wt-a/build", "/Library/Preferences", "/System/Library",
            "/private/etc", "/usr/bin", "/Volumes/Work/Library", "/Volumes/Work/dev/proj/wt"
        ]
        for path in directories { add(path, .directory) }
        let files = [
            home + "/Downloads/readme.txt", home + "/Downloads/release.dmg", home + "/Documents/note.md", project + "/.git/index.lock",
            project + "/wt/feat-a/.git", project + "/wt/busy/.git", home + "/work/proj-wt-b/.git",
            home + "/proj-wt/.git", "/private/tmp/x-dl.1/Fx-1", "/private/tmp/x-dl/Fx.zip",
            "/private/tmp/x-dl/Fx.zip.sha256", project + "/report (final)!.txt", project + "/notes~",
            "/private/etc/hosts", "/System/Library/fixture"
        ]
        for path in files { add(path, .file) }
        add("/Volumes/Work", .volume)
        add("/Volumes/External", .volume)
        let aliases = ["/etc": "/private/etc", "/tmp": "/private/tmp", project + "/links/system": "/System", project + "/links/checkout": home + "/work/other-repo", project + "/links/live": project + "/wt/busy"]
        for path in aliases.keys { add(path, .symlink) }

        for i in 0...1025 { add(project + "/bulk/stage-" + String(i), .directory) }
        let nodes = entries
        let children = Dictionary(grouping: nodes.keys.filter { $0 != "/" }.sorted()) { ($0 as NSString).deletingLastPathComponent }
        let physical: @Sendable (String) -> String = { path in
            for (link, destination) in aliases where path == link || path.hasPrefix(link + "/") {
                return destination + path.dropFirst(link.count)
            }
            return path
        }
        let fs = GuardPaths.FileSystem(physicalPath: physical, node: { path in
            nodes[path] ?? nodes[physical(path)]
        }, enumerate: { directory, visit in
            for child in children[physical(directory)] ?? [] {
                if !visit((child as NSString).lastPathComponent) { break }
            }
        })
        return GuardPaths(home: home, fileSystem: fs, temporaryDirectories: GuardPaths.temporaryRoots + ["/fixture-alternate-temp"])
    }
}

extension ApprovalTests {
    func checkDeletionGuardTable() throws {
        let cases: [DeletionGuardCase] = [
            // Linked worktrees, source directories and known shell variables.
            .init("1", nil, "git worktree remove wt/feat-a"),
            .init("2", nil, "rm -rf wt/feat-a"),
            .init("3", nil, "rm -rf ../proj-wt-b"),
            .init("4", .workdir, "rm -rf wt/busy"),
            .init("5", .workdir, "rm -rf wt"),
            .init("6", nil, #"work=/private/tmp/x-work; unlink "$work/.runtime/link"; git worktree remove "$work""#),
            .init("7", .unresolved, #"git worktree remove "$work"; rm -rf "$work""#),
            .init("8", nil, #"rm -rf "$(git rev-parse --show-toplevel)/wt/feat-a""#),
            .init("9", .workdir, #"for d in wt/*; do rm -rf "$d"; done"#),
            .init("10", .unresolved, #"test -n "$WT" && rm -rf -- "$WT""#),
            .init("11", nil, "rm -rf ~/proj-wt"),

            // Values supplied by the shell at execution time keep their review decision.
            .init("12", .unresolved, #"rm -rf "$DIR/""#),
            .init("13", .unresolved, #"rm -rf "$DIR"/*"#),
            .init("14", .unresolved, #"rm -rf "${DIR:?}"/*"#),
            .init("15", .unresolved, #"rm -rf "$PREFIX/usr""#),
            .init("16", .unresolved, #"rm -rf "$HOME/$NAME""#),
            .init("17", nil, #"rm -rf "$HOME/.codex/worktrees/$ID/proj""#),
            .init("18", nil, #"rm -rf "$PWD/build""#),
            .init("19", .workdir, #"rm -rf "$PWD""#),

            .init("20", nil, "rm -rf wt/*/node_modules"),
            .init("21", nil, "rm -rf wt/{feat-a,feat-b}"),
            .init("22", nil, "rm -f /private/tmp/x-dl/Fx.zip{,.sha256}"),
            .init("23", nil, "rm -f /private/tmp/x-dl.*/Fx-* && rmdir /private/tmp/x-dl.*"),
            .init("24", nil, "rm -rf /private/tmp/x-wt-*/node_modules"),
            .init("25", nil, "rm -rf /private/tmp/*"),
            .init("26", .osPath, "rm -rf /private/tmp", "find /private/tmp -delete"),
            .init("27", nil, "find /private/tmp -name 'x-*' -delete"),
            .init("28", nil, "rm -rf 'app/[id]'"),
            .init("29", nil, "rm -f notes~", "rm -f 'report (final)!.txt'"),
            .init("30", nil, "rm -rf ~/work/x-wt-*/build"),

            .init("31", nil, "cd ~/work/proj; rm -rf wt/feat-a", cwd: GuardTestFiles.home),
            .init("32", nil, #"cd "$REPO" && rm -rf wt/feat-a"#),
            .init("33", .unresolved, #"cd "$REPO" && rm -rf ."#),
            .init("34", nil, "rm -rf wt/feat-a > /private/tmp/x.log 2>&1"),
            .init("35", nil, "pushd wt; rm -rf feat-a; popd"),
            .init("36", .stdinTargets, "ls -d ../x-wt-* | xargs rm -rf"),
            .init("37", .unresolved, #"python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" wt/feat-a"#),
            .init("38", .osPath, #"python3 -c 'import os; os.unlink("/etc/fixture")'"#),
            .init("39", nil, "rm -rf wt/feat-a", cwd: ""),
            .init("40", .unresolved, "rm -rf .", cwd: ""),

            .init("41", .osPath, "rm -rf /usr/bin/x", "rm -rf /Library/x", "rm /System/Library/fixture"),
            .init("42", .osPath, "rm -rf /Volumes/Work"),
            .init("43", nil, "rm -rf /Volumes/Work/dev/proj/wt"),
            .init("44", nil, "rm -rf /Volumes/Work/var/www/site", "rm -rf /Volumes/Work/bin"),
            .init("45", .osPath, "rm -rf /Volumes/Work/Library/x", "rm /Volumes/External/System/fixture"),
            .init("46", nil, "rm -rf /Volumes/Work/Users/x"),
            .init("47", nil, "rm -rf /Applications/X.app", "rm -rf /usr/local/x", "rm -rf /opt/homebrew/Cellar/x"),
            .init("48", .osPath, "rm harmless > /dev/null /System/fixture"),
            .init("49", .systemFile, "rm -rf wt/feat-a > /etc/x.log"),

            // Protect the requesting session, other live working directories, and original repositories.
            .init("50", .home, "rm -rf ~"),
            .init("51", .home, "rm -rf ~/*", "rm -rf $HOME/*"),
            .init("52", .home, "rm -rf ~/Desktop", "rm -rf ~/Library"),
            .init("53", .home, "rm -rf ~/Documents/*"),
            .init("54", nil, "rm -rf ~/Downloads/*.dmg"),
            .init("55", nil, "rm -rf ~/Library/Caches/x"),
            .init("56", nil, "rm -f ~/.zcompdump"),
            .init("57", .workdir, "rm -rf .", "rm -rf ~/work/proj"),
            .init("58", .workdir, "rm -rf *", "rm -rf ./*"),
            .init("59", .workdir, "rm -rf ..", "rm -rf ../*", "rm -rf ~/work"),
            .init("60", .workdir, "rm -rf .git", "rm -rf .git/*"),
            .init("61", nil, "rm -f .git/index.lock", "rm -rf .git/worktrees/feat-a"),
            .init("62", .repository, "rm -rf ~/work/other-repo"),
            .init("63", nil, "rm -rf /private/tmp/x-clone"),
            .init("64", nil, "rm -rf third_party/dep"),
            .init("65", nil, "rm -rf build dist node_modules"),
            .init("66", nil, "git clean -fdx", "find . -name '*.orig' -delete"),
            .init("67", .workdir, "find . -delete"),
            .init("68", .workdir, "find .. -name '*.log' -delete"),
            .init("69", .home, "find ~ -name '*.md' -delete"),
            .init("70", nil, "find ~/Library -name '*.log' -delete"),

            .init("71", nil, "rm -rf ~/work/x-wt; df -k /System/Volumes/Data"),
            .init("72", nil, "ls build/x-install-check && df -k /System/Volumes/Data"),
            .init("73", nil, "python3 - <<'PY'\nimport os\nenv = os.environ.copy()\nos.stat('/System/Volumes/Data')\nPY"),
            .init("74", nil, "cp /etc/hosts ./hosts.bak", "cat /etc/hosts > copy.txt", "ln -s /etc/hosts link"),
            .init("75", nil, "grep -rn x /etc/ssh/ > out.txt", #"echo "see /etc/ssh/sshd_config" >> NOTES.md"#),
            .init("76", nil, "git worktree remove ../x-wt && cat /etc/hosts"),
            .init("77", .systemFile, "cp hosts.new /etc/hosts", "echo x >> /etc/hosts", "tee /etc/x.conf < a",
                  "chmod 644 /etc/x.conf", "touch /Library/Preferences/x.plist"),
            .init("78", .systemFile, "mv /etc/hosts /private/tmp/h"),
            .init("79", .systemFile, "sed -i '' 's/a/b/' /etc/hosts"),
            .init("80a", .preferences, "defaults write com.apple.dock x 1"),
            .init("80b", .configuration, "pmset -a sleep 0"),

            .init("disk device", .diskErase, "diskutil eraseVolume APFS Fixture /dev/disk999", "dd if=/dev/zero of=/dev/rdisk999"),
            .init("device null", .osPath, "rm /dev/null > /dev/null", "rm harmless '>' /dev/null", "rm harmless > '' /dev/null"),
            .init("stderr", .osPath, "rm harmless 2>&1 /etc/fixture", "rm harmless &>/dev/null /System/fixture"),
            .init("quoted literal", nil, #"rm 'literal$NAME'"#, #"rm '`literal`'"#),
            .init("cd alternatives", .osPath, "cd /etc; rm fixture", "cd /private/tmp && cd /etc; rm fixture"),
            .init("workdir command", nil, "cd project ; rm relative"),
            .init("unknown", .unresolved, #"rm "$TARGET""#),
            .init("stdin", .stdinTargets, "xargs rm optional-file"),
            .init("file edit", .systemFile, "cp /tmp/input /etc/hosts", "perl -i -pe 's/a/b/' /etc/hosts"),
            .init("admin", .privileged, "sudo id"),
            .init("access", .security, "chmod 777 /etc/fixture"),
            .init("service", .service, "launchctl bootstrap gui/501 fixture.plist"),
            .init("strongest deletion", .osPath, "sudo rm /System/Library/fixture",
                  #"rm "$UNKNOWN" /System/Library/fixture"#, #"rm /System/Library/fixture "$UNKNOWN""#,
                  "echo fixture > /etc/x.conf; rm /System/Library/fixture",
                  "rm /System/Library/fixture; echo fixture > /etc/x.conf"),
            .init("fixed directory", .osPath, "cd /etc && unlink fixture", "find /Library -name '*.old' -delete", "git -C /System rm fixture",
                  "cd -- /etc && rm fixture", "rm -rf /Volumes/TestDisk"),
            .init("usual cleanup", nil, "rm file", "/bin/rm -rf 'old directory'", "cd project && rm old", "git -C project rm old",
                  "find . -name old -exec rm {} \\;", "sh -c 'unlink old'", "rm build/cache > /dev/null", "rm build/cache 2>/dev/null",
                  "rm build/cache >>/dev/null 2>&1", "cd -- '/Users/fixture/Project One' && rm ./build/cache", "rm harmless &> /dev/null",
                  "rm build/*.log", "rm *.tmp", "git clean -fd", "echo 'rm old'", "ls old", "git rm --cached file", "rm /tmp/old.txt",
                  "rm /tmp/*.log", "rm /Volumes/TestDisk/project/old.txt", "git clean -nfd", "chmod +x build.sh"),
            .init("alias descendant", .osPath, "rm links/system/Library/fixture", "rm links/*/Library/fixture"),
            .init("inactive repository git data", .repository, "rm -rf ~/work/other-repo/.git", "rm -rf ~/work/other-repo/.git/*"),
            .init("active linked worktree metadata", .workdir, "rm -rf wt/busy/.git", "git worktree remove wt/busy"),
            .init("command cwd differs from session", .repository, "cd ~/work/other-repo && rm -rf .", "rm -rf links/checkout/.git"),
            .init("inactive linked worktree and temporary repo", nil, "rm -rf ~/proj-wt", "rm -rf /fixture-alternate-temp/cloned", "unlink links/checkout"),
            .init("bounded enumeration keeps live parent", .workdir, "rm -rf bulk/stage-*"),
            .init("symlinked session", .workdir, "rm -rf wt/busy/.git", "rm -rf links/live/.git"),
            .init("effective cwd variable", .repository, #"cd ~/work/other-repo && rm -rf "$PWD""#),
            .init("effective cwd OS priority", .osPath, #"cd /etc && rm -rf "$PWD""#),
            .init("workdir conditional", .workdir, "find wt -name '*.log' -delete"),
            .init("inactive repo partial cleanup", nil, "find ~/work/other-repo -name '*.log' -delete", "rm -f ~/work/other-repo/.git/index.lock"),
            .init("unlink leaf", nil, "unlink links/system", "rm -f links/system"),

            // A name assigned once to a literal earlier in the same command is followed.
            .init("assigned scratch", nil, "S=/private/tmp/x-scratch; rm -f $S/t.txt $S/c.txt",
                  "SP=/private/tmp/x-scratch && cat > $SP/a.py <<'EOF'\nprint(1)\nEOF\npython3 $SP/a.py; rm -f $SP/a.py",
                  "S=/private/tmp/x && W=$S/wt_try && rm -rf $W/node_modules",
                  "export T=/private/tmp/x-scratch; rm -rf \"$T/out\"",
                  "G=/Users/guard-fixture/work/proj/wt; cd $G; find feat-* -name '__pycache__' -prune -exec rm -rf {} +"),
            .init("assigned protected", .osPath, "D=/System; rm -rf $D/Library", "R=/etc; cd $R && rm fixture"),
            .init("assigned workdir", .workdir, "P=/Users/guard-fixture/work/proj; rm -rf $P", "X='*'; rm -rf $X"),
            // `mktemp` creates a new entry, so removing what it named cannot destroy existing data.
            .init("fresh temporary", nil,
                  "D=$(mktemp -d \"${TMPDIR:-/var/tmp}/esig.XXXX\"); echo $D; cat > $D/q.py <<'EOF'\nprint(1)\nEOF\npython3 $D/q.py | grep -v x; rm -rf $D; echo \"removed $D\"",
                  "D=$(mktemp -d) && rm -rf \"$D\"",
                  "D=$(mktemp -d); cat > $D/q.py <<'EOF'\nprint(1)\nEOF\ncd /Users/guard-fixture/work/proj && gcloud compute ssh fixture-host --command \"sudo docker exec -i fixture .venv/bin/python manage.py shell\" < $D/q.py 2>&1 | grep -v x; rm -rf $D; echo \"removed $D\"", "F=`mktemp`; rm -f $F", "D=$(mktemp -d -t probe); cd $D && rm -rf build; rm -rf $D"),
            .init("fresh temporary misuse", .osPath, "D=$(mktemp -d); rm -rf $D/../../etc"),
            .init("fresh temporary contents", nil, "D=$(mktemp -d); rm -rf \"$D\"/*", "D=$(mktemp -d) || exit 1; rm -rf $D/*"),
            .init("computed value keeps review", .unresolved, "D=$(mktemp -d; echo /); rm -rf $D", "D=$(mktemp -d)$(pwd); rm -rf $D/",
                  "D=$(mktemp -d); D=/; rm -rf $D/", "D=$(echo /); rm -rf $D/"),
            // A `for` over listed items takes each item in turn.
            .init("loop items", nil,
                  "SP=/private/tmp/x; for l in $SP/wt/node_modules $SP/wt/client/node_modules; do [ -L \"$l\" ] && rm \"$l\"; done",
                  "S=/private/tmp/x && for w in wt639 wt610; do git worktree remove --force $S/$w 2>&1 | tail -1; done",
                  "for f in /private/tmp/x/*.pyc; do rm -f \"$f\"; done",
                  "for p in /private/tmp/a /private/tmp/b\ndo\n  rm -rf \"$p\"\ndone",
                  "for d in /private/tmp/a; do for f in $d/x $d/y; do rm -f \"$f\"; done; done"),
            .init("loop protected item", .osPath, "for d in /private/tmp/a /System/Library; do rm -rf \"$d\"; done",
                  "for d in /etc/*; do rm -rf \"$d\"; done"),
            .init("loop unknown items keep review", .unresolved, "for l in $(ls); do rm -rf \"$l\"; done",
                  "for l in \"$X\"; do rm -rf \"$l\"; done", "for l in /private/tmp/a; do l=/; rm -rf $l/; done",
                  "for l in /private/tmp/a; do :; done; for l in /; do :; done; rm -rf $l/",
                  "for l in /private/tmp/a; do :; done; rm -rf $l/", "for l; do rm -rf \"$l\"; done",
                  "X=/private/tmp/a; if true; then X=/; fi; rm -rf $X/", "X=/private/tmp/a; while read X; do rm -rf $X/; done"),
            // A path that skipped the only assignment runs with the name empty.
            .init("skipped assignment is empty", nil,
                  "cd /Users/guard-fixture/work/proj && B=/private/tmp/a.md && python3 - \"$B\" <<'EOF'\nimport sys\nEOF\ngh pr edit 1 --body-file $B >/dev/null && rm -f $B",
                  "S=/private/tmp/x && M=/Users/guard-fixture/work/proj && WM=$S/wt && cd $M && git worktree add -q --detach $WM HEAD && (cd $WM; true); rm $WM/node_modules; norm(){ grep x \"$1\" | sort -u; }; norm $S/a.txt"),
            .init("skipped assignment reaches root", .osPath, "true || X=/private/tmp/a; rm -rf $X/"),
            .init("conditional cd", .osPath, "if true; then cd /; fi; rm -rf *", "for d in /private/tmp/a; do cd /etc; done; rm -f fixture"),
            // Anything that may rebind the name, or run the assignment elsewhere, keeps it unknown.
            .init("rebinding keeps review", .unresolved, "X=/private/tmp/a; X=/; rm -rf $X",
                  "f() { X=/private/tmp/a; }; rm -rf $X/",
                  "(X=/private/tmp/a); rm -rf $X/", "X=/private/tmp/a & rm -rf $X/",
                  "if true; then X=/private/tmp/a; fi; rm -rf $X/", "read X; rm -rf $X/",
                  "for X in /private/tmp/a; do :; done; rm -rf $X/", "X=/private/tmp/a; eval 'X=/'; rm -rf $X/",
                  "X=/private/tmp/a; bash -c 'rm -rf $X/*'", "X=\"a /\"; rm -rf $X"),
            // An unknown value is held only when a plausible value names a protected path.
            .init("unknown concrete leaf", nil, "rm -f $S/t.txt", "rm -rf \"$W/node_modules\"", "rm -f /tmp/probe.$$",
                  "cd \"$R\" && cp a _base.py && rm -f _base.py"),
            // Without sudo an unknown destination cannot be a root-owned system path.
            .init("unprivileged opaque write", nil,
                  "python3 - <<'EOF'\nfont = '/System/Library/Fonts/Fixture.ttc'\ns = open(p).read().replace('a', 'b')\nopen(p, 'w').write(s)\nEOF",
                  "S=/private/tmp/x; cat > $S/sample.py <<'EOF'\nfont = '/System/Library/Fonts/Fixture.ttc'\nEOF"),
            .init("privileged opaque write", .privileged, #"sudo cp fixture "$DEST/etc/x""#),
            .init("unknown wide", .unresolved, "rm -rf $X", "rm -rf $X/*", "rm -rf \"$X/Library\"", "cd \"$R\" && rm -rf *")

        ]
        try GuardPaths.$current.withValue(GuardTestFiles.context) {
            var differences: [String] = []
            for row in cases {
                for command in row.commands {
                    let cwd = row.cwd ?? GuardTestFiles.project
                    let context = GuardPaths.current.withSessionDirectories(requesting: cwd, live: [GuardTestFiles.project + "/links/live", GuardTestFiles.project + "/bulk/stage-1025"])
                    let actual = GuardPaths.$current.withValue(context) { SystemCommandRisk.detect(command, cwd: cwd) }
                    let expectedDisposition: SystemCommandRisk.Disposition? = row.expected.map {
                        $0 == .osPath || $0 == .diskErase ? .block : .hold
                    }
                    if actual?.rule != row.expected || actual?.disposition != expectedDisposition {
                        let received = actual.map { $0.rule.rawValue + "/" + $0.disposition.rawValue } ?? "ordinary"
                        let expected = [row.expected?.rawValue, expectedDisposition?.rawValue].compactMap { $0 }.joined(separator: "/")
                        differences.append("\(row.number) \(command): \(received) != \(expected.isEmpty ? "ordinary" : expected)")
                    }
                }
            }
            for command in [#"sudo rm "$UNKNOWN""#, #"rm "$UNKNOWN"; echo fixture > /etc/x.conf"#] {
                let risk = SystemCommandRisk.detect(command, cwd: GuardTestFiles.project)
                if risk?.disposition != .hold { differences.append("combined review: \(command)") }
            }
            let tool = SystemCommandRisk.detect(tool: "assign_group_task", input: ["task": "Check /etc/ before deleting the project output"],
                                                summary: "설정 파일 삭제 여부 확인", cwd: GuardTestFiles.project)
            if let tool { differences.append("81 task text: \(tool.rule.rawValue)") }
            try expect(differences.isEmpty, differences.joined(separator: "\n"))
        }
    }
}
