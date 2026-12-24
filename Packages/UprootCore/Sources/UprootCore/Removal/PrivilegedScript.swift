import Foundation

/// The one shell script that does everything needing administrator rights, so the user
/// is asked for a password once however many items are involved.
///
/// Every path and identifier enters the script as a single-quoted literal. The script
/// reports on each step with a line the app can parse, and decides success by looking
/// at the disk afterwards rather than trusting exit codes.
///
/// The script runs after the password prompt, seconds or minutes after the remover checked
/// what to remove, and anything the user's own programs can change may have changed by then.
/// So root never follows a path the user controls: it enters the folder an item is in, makes
/// sure that is the very folder the remover checked, and works by the item's name inside it.
struct PrivilegedScript: Sendable {
    enum Step: Sendable, Equatable {
        /// Moves `name` out of the folder `parent` into `trashFolder`, as "stem N.ext" when the
        /// name is taken there. `parent` and `trashFolder` are real paths, as `RemovalTarget`
        /// gives them. `service`: the label of a daemon to unload once its plist is gone.
        case trash(key: Int, parent: String, name: String, trashFolder: String, service: String?)
        case delete(key: Int, parent: String, name: String, service: String?)
        case forgetReceipt(key: Int, packageID: String)
        /// `started` is the process's start time as `startStamp` writes it: process numbers are
        /// reused, and the number alone may belong to another program by the time root acts.
        case stopProcess(key: Int, pid: Int32, started: String)
        /// Restarts the Audio Unit registrar so hosts stop listing removed components.
        case refreshAudioUnits
    }

    enum StepResult: Sendable, Equatable {
        case done(location: String?)
        /// Nothing was there to remove or stop.
        case alreadyGone
        /// The folder the item was in, or the Trash, is no longer the folder that was checked:
        /// something put a link or another folder in its place while the prompt was open.
        case locationChanged
        /// Something inside carries a lock only root may set; nothing was changed.
        case systemLocked
        /// The process outlived SIGKILL.
        case stillRunning
        case failed(message: String)
    }

    var steps: [Step]
    var uid: uid_t

    private static let marker = "@@UPROOT"

    func render() -> String {
        var lines = [
            "PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH",
            // A file name may hold a line break or a tab; printed raw it could pass for a report line.
            "plain() { printf %s \"$1\" | tr '\\n\\r\\t' '   '; }",
            // A location is reported encoded: no character of a name, however odd, can cut it short.
            "enc() { printf %s \"$1\" | base64 | tr -d '\\n'; }",
            "ok() { if [ -z \"$2\" ]; then printf '\(Self.marker)\\tOK\\t%s\\t\\n' \"$1\"; else printf '\(Self.marker)\\tOK\\t%s\\t%s\\n' \"$1\" \"$(enc \"$2\")\"; fi; }",
            "fail() { printf '\(Self.marker)\\tFAIL\\t%s\\t%s\\n' \"$1\" \"$(plain \"$2\")\"; }",
            "note() { printf '\(Self.marker)\\t%s\\t%s\\t\\n' \"$2\" \"$1\"; }",
            "absent() { [ ! -e \"$1\" ] && [ ! -L \"$1\" ]; }",
            "real() { (cd -P -- \"$1\" 2>/dev/null && pwd -P); }",
            // After this the shell stands in the folder itself: renaming or replacing a folder on
            // the way changes nothing, and a link put in its place fails the comparison.
            "enter() { cd -P -- \"$1\" 2>/dev/null && [ \"$(pwd -P)\" = \"$1\" ]; }",
            // The way in, or a report of why there is none: the folder went with the item, or it changed.
            "arrive() {",
            "  enter \"$2\" && return 0",
            "  if absent \"$2\"; then note \"$1\" GONE; else note \"$1\" MOVED; fi",
            "  return 1",
            "}",
            // Locks only root can set stay: SIP's "restricted", "sunlnk", the administrator's "schg" and
            // "sappnd". Removing around them would empty a folder halfway; lifting them overrules a decision.
            "locked() { [ -n \"$(find -x \"$1\" -flags +restricted,sunlnk,schg,sappnd -print -quit 2>/dev/null)\" ]; }",
            "unlock() { chflags -R nouchg,nouappnd -- \"$1\" 2>/dev/null; }",
            "unload() { [ -z \"$1\" ] || launchctl bootout \"system/$1\" 2>/dev/null; }",
            "del() {",
            "  arrive \"$1\" \"$2\" || return",
            "  if absent \"./$3\"; then note \"$1\" GONE; unload \"$4\"; return; fi",
            "  if locked \"./$3\"; then note \"$1\" LOCKED; return; fi",
            "  unlock \"./$3\"",
            "  err=$(rm -rf -- \"./$3\" 2>&1 | tr '\\n\\t' '  ')",
            "  if absent \"./$3\"; then ok \"$1\" ''; unload \"$4\"; else fail \"$1\" \"$err\"; fi",
            "}",
            "trash() {",
            "  arrive \"$1\" \"$2\" || return",
            "  if absent \"./$3\"; then note \"$1\" GONE; unload \"$7\"; return; fi",
            "  if locked \"./$3\"; then note \"$1\" LOCKED; return; fi",
            // The Trash must be the user's own folder where it was checked, not a link to a place root
            // would carry the item into. Nothing in it changes owner: a hard link to a file of root's
            // would hand that file to the user.
            "  if [ -L \"$4\" ] || [ ! -d \"$4\" ] || [ \"$(stat -f %u -- \"$4\")\" != \"\(uid)\" ] || [ \"$(real \"$4\")\" != \"$4\" ]; then",
            "    note \"$1\" MOVED; return",
            "  fi",
            "  dst=\"$4/$5$6\"; n=1",
            "  while ! absent \"$dst\"; do n=$((n+1)); dst=\"$4/$5 $n$6\"; done",
            "  chflags -h nouchg,nouappnd -- \"./$3\" 2>/dev/null",
            // -h: a link that appears under the chosen name is not followed into the folder it points
            // to; -n: nothing that appears there is overwritten, and the move then fails instead.
            "  err=$(mv -h -n -- \"./$3\" \"$dst\" 2>&1 | tr '\\n\\t' '  ')",
            "  if absent \"./$3\" && ! absent \"$dst\"; then ok \"$1\" \"$dst\"; unload \"$7\"; else fail \"$1\" \"$err\"; fi",
            "}",
            "forget() {",
            "  if ! pkgutil --pkg-info \"$2\" >/dev/null 2>&1; then note \"$1\" GONE; return; fi",
            "  err=$(pkgutil --forget \"$2\" 2>&1 | tr '\\n\\t' '  ')",
            "  if pkgutil --pkg-info \"$2\" >/dev/null 2>&1; then fail \"$1\" \"$err\"; else ok \"$1\" ''; fi",
            "}",
            // The start time of a live process, spaces left out; nothing for a finished one.
            "started() { LC_ALL=C TZ=UTC0 ps -o stat= -o lstart= -p \"$1\" 2>/dev/null | awk '$1 !~ /Z/ { $1 = \"\"; gsub(/ /, \"\"); print }'; }",
            "stop() {",
            "  if [ -z \"$3\" ] || [ \"$(started \"$2\")\" != \"$3\" ]; then note \"$1\" GONE; return; fi",
            "  kill -TERM \"$2\" 2>/dev/null; n=0",
            "  while [ \"$(started \"$2\")\" = \"$3\" ] && [ $n -lt 20 ]; do sleep 0.1; n=$((n+1)); done",
            // After KILL the process is given up to 3 s to disappear: on a busy machine a fixed pause
            // could call a process that is already dying ALIVE.
            "  if [ \"$(started \"$2\")\" = \"$3\" ]; then kill -KILL \"$2\" 2>/dev/null; n=0;",
            "    while [ \"$(started \"$2\")\" = \"$3\" ] && [ $n -lt 30 ]; do sleep 0.1; n=$((n+1)); done; fi",
            "  if [ \"$(started \"$2\")\" = \"$3\" ]; then note \"$1\" ALIVE; else ok \"$1\" ''; fi",
            "}",
        ]
        for step in steps {
            switch step {
            case .trash(let key, let parent, let name, let trashFolder, let service):
                let ext = (name as NSString).pathExtension
                let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
                lines.append("trash \(key) \(Self.quote(parent)) \(Self.quote(name)) \(Self.quote(trashFolder)) "
                             + "\(Self.quote(stem)) \(Self.quote(ext.isEmpty ? "" : "." + ext)) \(Self.quote(service ?? ""))")
            case .delete(let key, let parent, let name, let service):
                lines.append("del \(key) \(Self.quote(parent)) \(Self.quote(name)) \(Self.quote(service ?? ""))")
            case .forgetReceipt(let key, let packageID):
                lines.append("forget \(key) \(Self.quote(packageID))")
            case .stopProcess(let key, let pid, let started):
                lines.append("stop \(key) \(pid) \(Self.quote(started))")
            case .refreshAudioUnits:
                lines.append("killall -9 AudioComponentRegistrar 2>/dev/null")
            }
        }
        lines.append("exit 0")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Reads the script's report: one result per step key.
    static func parse(_ output: String) -> [Int: StepResult] {
        var results: [Int: StepResult] = [:]
        // Report lines end in "\n" and only there: `plain` takes it out of every text, while a
        // name may hold any other line separator. Bytes, not characters: "\n" followed by a
        // combining mark is one character in Swift, and that must not hide a line.
        for line in output.utf8.split(separator: UInt8(ascii: "\n")) {
            let fields = line.split(separator: UInt8(ascii: "\t"), omittingEmptySubsequences: false)
                .map { String(decoding: $0, as: UTF8.self) }
            guard fields.count >= 3, fields[0] == marker, let key = Int(fields[2]) else { continue }
            let text = fields.count > 3 ? fields[3...].joined(separator: " ") : ""
            switch fields[1] {
            case "OK":
                if text.isEmpty {
                    results[key] = .done(location: nil)
                } else if let data = Data(base64Encoded: text), let location = String(data: data, encoding: .utf8) {
                    results[key] = .done(location: location)
                } else {
                    results[key] = .failed(message: text)
                }
            case "GONE": results[key] = .alreadyGone
            case "MOVED": results[key] = .locationChanged
            case "LOCKED": results[key] = .systemLocked
            case "ALIVE": results[key] = .stillRunning
            default: results[key] = .failed(message: text.trimmingCharacters(in: .whitespaces))
            }
        }
        return results
    }

    /// Wraps text in single quotes for sh; the only character needing care is the quote itself.
    static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// A start time, in microseconds since 1970, written the way the script's `started` reads it
    /// back from `ps`: the C locale's "Sun Dec 20 03:01:41 2026" in UTC, with the spaces left out.
    static func startStamp(_ microseconds: UInt64) -> String {
        var seconds = time_t(microseconds / 1_000_000)
        var parts = tm()
        guard gmtime_r(&seconds, &parts) != nil else { return "" }
        let days = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        guard days.indices.contains(Int(parts.tm_wday)), months.indices.contains(Int(parts.tm_mon)) else { return "" }
        func two(_ value: Int32) -> String { value < 10 ? "0\(value)" : "\(value)" }
        return days[Int(parts.tm_wday)] + months[Int(parts.tm_mon)] + "\(parts.tm_mday)"
            + "\(two(parts.tm_hour)):\(two(parts.tm_min)):\(two(parts.tm_sec))\(parts.tm_year + 1900)"
    }

    /// The command that root runs, given the script as a file the app wrote and the SHA-256 of
    /// what it wrote, in hexadecimal.
    ///
    /// The script itself never appears on a command line, where any local user can read it
    /// with `ps`, and it has no size limit there. Root copies the file into one of its own,
    /// which no other program can change, checks that the copy is exactly what the app wrote,
    /// and runs that copy, and only that. A program that rewrites the app's file in the
    /// meantime gets nothing run at all.
    static func launchCommand(scriptPath: String, sha256: String) -> String {
        [
            "umask 077",
            "t=$(/usr/bin/mktemp /private/tmp/uproot.XXXXXXXX) || exit 97",
            "/bin/cat -- \(quote(scriptPath)) > \"$t\" || { /bin/rm -f \"$t\"; exit 97; }",
            "if [ \"$(/usr/bin/shasum -a 256 < \"$t\" | /usr/bin/cut -d ' ' -f 1)\" = \(quote(sha256)) ]; then /bin/sh \"$t\"; s=$?; else s=98; fi",
            "/bin/rm -f \"$t\"",
            "exit $s",
        ].joined(separator: "; ")
    }

    /// Exit statuses of `launchCommand` that mean the script never ran.
    static let unreadableScriptStatus: Int32 = 97
    static let alteredScriptStatus: Int32 = 98
}

/// How the app hands the privileged script to root; see `PrivilegedScript.launchCommand`.
public enum PrivilegedLaunch {
    /// The shell command root runs, given the script file the app wrote and the SHA-256 of what it
    /// wrote, in lowercase hexadecimal.
    public static func command(scriptPath: String, sha256: String) -> String {
        PrivilegedScript.launchCommand(scriptPath: scriptPath, sha256: sha256)
    }

    /// The command could not read the script file; nothing ran.
    public static let unreadableScriptStatus = PrivilegedScript.unreadableScriptStatus
    /// The script file was not what the app wrote; nothing ran.
    public static let alteredScriptStatus = PrivilegedScript.alteredScriptStatus
}
