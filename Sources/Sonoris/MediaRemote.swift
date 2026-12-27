import Foundation
import CoreFoundation
import Dispatch

/// Thin optional helper over MediaRemote for current artwork lookup when permitted.
enum MediaRemote {
    typealias NowPlayingInfoFn = @convention(c) (DispatchQueue, @escaping (CFDictionary?) -> Void) -> Void

    private static let bundle: CFBundle? = {
        let url = URL(fileURLWithPath: "/System/Library/PrivateFrameworks/MediaRemote.framework")
        return CFBundleCreate(kCFAllocatorDefault, url as CFURL)
    }()

    private static let getInfo: NowPlayingInfoFn? = {
        guard let bundle,
              let ptr = CFBundleGetFunctionPointerForName(bundle, "MRMediaRemoteGetNowPlayingInfo" as CFString)
        else { return nil }
        return unsafeBitCast(ptr, to: NowPlayingInfoFn.self)
    }()

    static func nowPlayingInfo(timeout: TimeInterval = 0.6) -> [String: Any]? {
        guard let f = getInfo else { return nil }
        var out: [String: Any]? = nil
        let sem = DispatchSemaphore(value: 0)
        f(.global(qos: .userInitiated)) { info in
            defer { sem.signal() }
            guard let raw = info else { return }
            out = raw as? [String: Any]
        }
        _ = sem.wait(timeout: .now() + timeout)
        return out
    }

    static func artwork(expectedTitle: String?, expectedArtist: String?) -> (data: Data, id: String)? {
        guard let info = nowPlayingInfo() else { return nil }
        if let expected = expectedTitle, !expected.isEmpty,
           let title = info["kMRMediaRemoteNowPlayingInfoTitle"] as? String {
            let a = title.lowercased(), b = expected.lowercased()
            guard a == b || a.hasPrefix(b) || b.hasPrefix(a) else { return nil }
        }
        if let expected = expectedArtist, !expected.isEmpty,
           let artist = info["kMRMediaRemoteNowPlayingInfoArtist"] as? String {
            let a = artist.lowercased(), b = expected.lowercased()
            guard a == b || a.contains(b) || b.contains(a) else { return nil }
        }
        guard let data = info["kMRMediaRemoteNowPlayingInfoArtworkData"] as? Data else { return nil }
        return (data, info["kMRMediaRemoteNowPlayingInfoArtworkIdentifier"] as? String ?? "")
    }
}
