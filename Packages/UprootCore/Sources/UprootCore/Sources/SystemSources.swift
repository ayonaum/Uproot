import Foundation
import os

// MARK: - launchd

/// A job launchd starts from a property list.
struct LaunchJob: Sendable {
    var plistPath: String
    var label: String
    /// Executables the job runs.
    var programs: [String]
    var associatedBundleIDs: [String]
    /// Daemons run as root in the system domain; agents run in the user's session.
    var isSystemDomain: Bool
}

enum LaunchJobs {
    /// `unreadable` hears about a folder of jobs that exists but could not be read: the jobs in it
    /// are unknown, which is not the same as there being none.
    static func all(environment env: ScanEnvironment,
                    unreadable: (_ path: String, _ code: Int32) -> Void = { _, _ in }) -> [LaunchJob] {
        let folders: [(path: String, system: Bool)] = [
            (env.home + "/Library/LaunchAgents", false),
            (env.sys("/Library/LaunchAgents"), false),
            (env.sys("/Library/LaunchDaemons"), true),
        ]
        var jobs: [LaunchJob] = []
        for folder in folders {
            let names = Listing.names(atPath: folder.path, unreadable: unreadable) ?? []
            for name in names.sorted() where name.hasSuffix(".plist") {
                let path = folder.path + "/" + name
                guard let plist = PropertyList.dictionary(atPath: path) else { continue }
                var programs: [String] = []
                if let program = plist["Program"] as? String { programs.append(program) }
                if let arguments = plist["ProgramArguments"] as? [String], let first = arguments.first { programs.append(first) }
                if let bundleProgram = plist["BundleProgram"] as? String { programs.append(bundleProgram) }
                var associated: [String] = []
                if let ids = plist["AssociatedBundleIdentifiers"] as? [String] { associated = ids }
                if let id = plist["AssociatedBundleIdentifiers"] as? String { associated = [id] }
                jobs.append(LaunchJob(plistPath: path,
                                      label: (plist["Label"] as? String) ?? String(name.dropLast(".plist".count)),
                                      programs: programs,
                                      associatedBundleIDs: associated,
                                      isSystemDomain: folder.system))
            }
        }
        return jobs
    }
}

// MARK: - Processes

struct RunningProcess: Sendable {
    var pid: pid_t
    var executablePath: String
    var uid: uid_t
    /// When the process began, in microseconds since 1970; see `Processes.startTime(of:)`.
    var started: UInt64?
    var name: String { (executablePath as NSString).lastPathComponent }
}

enum Processes {
    static func all() -> [RunningProcess] {
        let capacity = Int(proc_listallpids(nil, 0))
        guard capacity > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: capacity + 64)
        let filled = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        guard filled > 0 else { return [] }

        let own = getpid()
        var result: [RunningProcess] = []
        for pid in pids.prefix(filled) where pid > 0 && pid != own {
            guard let path = executablePath(of: pid) else { continue }
            let info = bsdInfo(of: pid)
            result.append(RunningProcess(pid: pid, executablePath: path, uid: info?.pbi_uid ?? UInt32.max,
                                         started: info.map(startTime)))
        }
        return result
    }

    /// The program a process is running right now, or nil when there is no such process.
    static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(nullTerminated: buffer)
    }

    /// When a process began, in microseconds since 1970, or nil when there is no such process.
    /// A number taken over by a new process comes with a new start time.
    static func startTime(of pid: pid_t) -> UInt64? {
        bsdInfo(of: pid).map(startTime)
    }

    private static func startTime(_ info: proc_bsdinfo) -> UInt64 {
        info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }

    private static func bsdInfo(of pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }

    /// True for launchd and for anything running out of the system's own folders.
    static func isPartOfMacOS(_ process: RunningProcess) -> Bool {
        if process.pid == 1 { return true }
        let path = process.executablePath
        // "/usr/local" is where other software installs itself, unlike the rest of "/usr".
        if path.hasPrefix("/usr/local/") { return false }
        return ["/System/", "/usr/", "/bin/", "/sbin/", "/Library/Apple/"].contains { path.hasPrefix($0) }
    }

    static func isRunning(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }
}

// MARK: - Volumes

struct MountedVolume: Sendable {
    var mountPoint: String
    var name: String
    /// The disk image file behind the volume, when it is one.
    var imagePath: String?
    var isInternal: Bool
    /// What lies at the top of the volume, read when the scan made sure the volume answers.
    var topNames: [String] = []
}

enum Volumes {
    /// Mount points of the local volumes under /Volumes, leaving out the startup disk and hidden volumes.
    ///
    /// Nothing here touches a volume itself: `getfsstat` with `MNT_NOWAIT` answers from what the
    /// kernel already knows. A network volume whose server went away blocks any call that reaches
    /// it, in the kernel, where cancelling the scan cannot help; such volumes are not installer
    /// leftovers anyway, so the scan leaves them out altogether.
    static func mountPoints(environment env: ScanEnvironment) -> [String] {
        let base = env.sys("/Volumes")
        guard env.systemRoot.isEmpty else {
            // A fixture has no real mounts; its folders under /Volumes stand in for them.
            let names = Listing.names(atPath: base) ?? []
            return names.filter { !$0.hasPrefix(".") }.sorted().map { base + "/" + $0 }
        }
        let capacity = getfsstat(nil, 0, MNT_NOWAIT)
        guard capacity > 0 else { return [] }
        var mounts = Array<statfs>(repeating: .init(), count: Int(capacity) + 8)
        let filled = mounts.withUnsafeMutableBufferPointer { buffer in
            getfsstat(buffer.baseAddress, Int32(buffer.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        }
        guard filled > 0 else { return [] }
        var result: [String] = []
        for var mount in mounts.prefix(Int(filled)) {
            let flags = UInt32(mount.f_flags)
            guard flags & UInt32(MNT_LOCAL) != 0, flags & UInt32(MNT_ROOTFS) == 0,
                  flags & UInt32(MNT_DONTBROWSE) == 0 else { continue }
            let mountPoint = withUnsafePointer(to: &mount.f_mntonname) { tuple in
                tuple.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            if mountPoint.hasPrefix(base + "/") { result.append(mountPoint) }
        }
        return result.sorted()
    }

    /// Name, kind and top-level names of a mounted volume, or nil when it cannot be read.
    /// This does reach the volume, so the scan calls it only under a time limit.
    static func describe(mountPoint: String, environment env: ScanEnvironment) -> MountedVolume? {
        guard let names = Listing.names(atPath: mountPoint) else { return nil }
        let fallback = (mountPoint as NSString).lastPathComponent
        guard env.systemRoot.isEmpty else {
            return MountedVolume(mountPoint: mountPoint, name: fallback, imagePath: nil, isInternal: false, topNames: names)
        }
        let values = try? URL(fileURLWithPath: mountPoint, isDirectory: true)
            .resourceValues(forKeys: [.volumeNameKey, .volumeIsInternalKey])
        return MountedVolume(mountPoint: mountPoint, name: values?.volumeName ?? fallback, imagePath: nil,
                             isInternal: values?.volumeIsInternal ?? false, topNames: names)
    }

    /// Describes every volume at once, each on a thread of its own, and waits at most `timeout`
    /// for all of them together. A volume that has not answered by then, such as a disk that
    /// stopped responding, is reported as silent and left out of the scan. Its thread is left to
    /// finish whenever the kernel lets it, since nothing can interrupt it.
    static func probe(_ mountPoints: [String], timeout: Duration,
                      describe: @escaping @Sendable (String) -> MountedVolume?) -> (answered: [MountedVolume], silent: [String]) {
        guard !mountPoints.isEmpty else { return ([], []) }
        let answers = OSAllocatedUnfairLock(initialState: [String: MountedVolume?]())
        let group = DispatchGroup()
        for mountPoint in mountPoints {
            group.enter()
            Thread.detachNewThread {
                let volume = CloudPlaceholders.leftInTheCloud { describe(mountPoint) }
                answers.withLock { $0[mountPoint] = .some(volume) }
                group.leave()
            }
        }
        let components = timeout.components
        let nanoseconds = components.seconds * 1_000_000_000 + components.attoseconds / 1_000_000_000
        _ = group.wait(timeout: .now() + .nanoseconds(Int(nanoseconds)))
        let known = answers.withLock { $0 }
        var answered: [MountedVolume] = []
        var silent: [String] = []
        for mountPoint in mountPoints {
            switch known[mountPoint] {
            case .some(.some(let volume)): answered.append(volume)
            case .some(.none): continue
            case .none: silent.append(mountPoint)
            }
        }
        return (answered, silent)
    }

    /// Mount point to disk image path, for the images attached right now.
    static func diskImages() -> [String: String] {
        guard let output = Shell.run("/usr/bin/hdiutil", ["info", "-plist"]), output.succeeded,
              let plist = (try? PropertyListSerialization.propertyList(from: Data(output.stdout.utf8), format: nil)) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { return [:] }
        var result: [String: String] = [:]
        for image in images {
            guard let path = image["image-path"] as? String,
                  let entities = image["system-entities"] as? [[String: Any]] else { continue }
            for entity in entities {
                if let mount = entity["mount-point"] as? String { result[mount] = path }
            }
        }
        return result
    }
}
