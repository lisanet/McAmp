//
//  SMBMount.swift
//  McAmp
//
//  Resolves smb:// URLs to local /Volumes aliases so the rest of the app
//  can treat network shares like any other file path.
//

import Foundation

/// Mounts SMB shares through NetFS (loaded at runtime) and hands out the
/// resulting local file URLs.
///
/// A mount negotiation with an unresponsive server can block for the full
/// TCP timeout — callers must keep it off the main thread.

enum SMBMount {

    /// Local file URL for an `smb://` URL, mounting the share first when
    /// it is not mounted yet. `nil` if mounting fails or the file is missing.
    static func localURL(for url: URL) -> URL? {
        guard let resource = SMBResource(url: url) else { return nil }

        // Fast path: share already mounted at its usual place.
        let volumes = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        let alias = resource.fileURL(in: volumes)
        if fileExists(alias) { return alias }

        // Otherwise mount the share and trust the mountpoint NetFS reports
        // (it may be "/Volumes/<share>-1").
        guard let mountPoint = mountShare(resource) else { return nil }

        let resolved = resource.fileURL(in: mountPoint)
        guard fileExists(resolved) else {
            debugLog("SMBMount: mounted at \(mountPoint.path), file not found: \(resolved.path)")
            return nil
        }
        return resolved
    }

    /// `/Volumes/My Share/Musik/x.mp3` -> `smb://nas.local/My%20Share/Musik/x.mp3`
    ///
    /// Returns `nil` for local files and for volumes that are not SMB shares
    /// (AFP, NFS, ...). The user name is deliberately left out so the entry is
    /// not tied to your account; the password comes from the keychain.
    static func smbURL(forLocalFile fileURL: URL) -> URL? {
        // Cheap pre-check: network volumes are mounted below /Volumes.
        guard fileURL.isFileURL, fileURL.path.hasPrefix("/Volumes/") else { return nil }

        let keys: Set<URLResourceKey> = [.volumeIsLocalKey, .volumeURLKey, .volumeURLForRemountingKey]
        guard let values = try? fileURL.resourceValues(forKeys: keys),
              values.volumeIsLocal == false,
              let volume = values.volume,
              let remount = values.volumeURLForRemounting,
              let share = SMBResource(url: remount)          // nil unless smb://
        else { return nil }

        // Path of the file relative to the mountpoint.
        let volumeComponents = volume.standardizedFileURL.pathComponents      // ["/", "Volumes", "My Share"]
        let fileComponents = fileURL.standardizedFileURL.pathComponents
        guard fileComponents.count > volumeComponents.count,
              Array(fileComponents.prefix(volumeComponents.count)) == volumeComponents
        else { return nil }
        let relative = Array(fileComponents.dropFirst(volumeComponents.count))

        // share name + (sub path, if only a sub folder of the share was mounted) + relative path
        let subPath = share.filePath.split(separator: "/").map(String.init)
        var c = URLComponents()
        c.scheme = "smb"
        c.host = share.host
        c.port = share.port
        c.path = "/" + ([share.share] + subPath + relative).joined(separator: "/")  // encoded by URLComponents
        return c.url
    }
    
    /// Forget which shares failed to mount (e.g. after a network change).
    static func resetFailures() { failures.reset() }

    // MARK: - Mounting

    private typealias MountFunction = @convention(c) (
        CFURL?,                                    // url: smb://host/share
        CFURL?,                                    // mountpath
        CFString?,                                 // user
        CFString?,                                 // password
        CFMutableDictionary?,                      // open options (UIOption lives here)
        CFMutableDictionary?,                      // mount options
        UnsafeMutablePointer<Unmanaged<CFArray>?>? // mountpoints (+1)
    ) -> Int32

    private static func mountShare(_ resource: SMBResource) -> URL? {
        if failures.contains(resource.key) {
            debugLog("SMBMount: skipping \(resource.key), failed earlier in this session")
            return nil
        }
        guard let shareURL = resource.shareURL,
              let handle = frameworkHandle,
              let symbol = dlsym(handle, "NetFSMountURLSync") else {
            debugLog("SMBMount: NetFS unavailable or invalid share URL for \(resource.key)")
            return nil
        }
        let mountFn = unsafeBitCast(symbol, to: MountFunction.self)

        // 1st attempt silent (keychain only), 2nd may show the login dialog.
        for uiOption in ["NoUI", "AllowUI"] {
            let openOptions = NSMutableDictionary()
            openOptions["UIOption"] = uiOption

            var points: Unmanaged<CFArray>?
            let status = mountFn(shareURL as CFURL, nil, nil, nil,
                                 openOptions as CFMutableDictionary, nil, &points)
            let paths = (points?.takeRetainedValue() as? [String]) ?? []
            debugLog("SMBMount: \(shareURL.absoluteString) [\(uiOption)] -> status \(status), mountpoints \(paths)")

            if status == 0 || status == EEXIST {          // EEXIST: already mounted
                if let first = paths.first {
                    return URL(fileURLWithPath: first, isDirectory: true)
                }
                if let existing = existingMount(of: resource) { return existing }
            }
            // A dialog won't fix network problems.
            if status == ETIMEDOUT || status == EHOSTDOWN || status == EHOSTUNREACH { break }
        }

        failures.insert(resource.key)
        return nil
    }

    /// Already mounted volume for the same host and share, if any.
    private static func existingMount(of resource: SMBResource) -> URL? {
        let keys: [URLResourceKey] = [.volumeURLForRemountingKey]
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                            options: []) ?? []
        return volumes.first { vol in
            guard let remount = try? vol.resourceValues(forKeys: Set(keys)).volumeURLForRemounting,
                  let mounted = SMBResource(url: remount) else { return false }
            return mounted.isSameShare(as: resource)
        }
    }

    private static func fileExists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    // MARK: - Failure memory (thread-safe)

    private final class FailureSet: @unchecked Sendable {
        private let lock = NSLock()
        private var items = Set<String>()
        func contains(_ k: String) -> Bool { lock.lock(); defer { lock.unlock() }; return items.contains(k) }
        func insert(_ k: String) { lock.lock(); items.insert(k); lock.unlock() }
        func reset() { lock.lock(); items.removeAll(); lock.unlock() }
    }
    private static let failures = FailureSet()

    // MARK: - Framework loading

    private static let frameworkHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/Frameworks/NetFS.framework/NetFS", RTLD_NOW)
    }()
}
