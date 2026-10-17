import Foundation
import CoreFoundation
import Dispatch

/// Thin bridge over the private MediaRemote framework — the same source the
/// system Now Playing widget uses. Needed because `artwork raw data` in
/// Music's AppleScript dictionary is broken on this OS build.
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

    /// Now Playing info as a plain dictionary (title/artist/artworkData).
    /// Calls the MR completion on a background queue and waits briefly.
    static func nowPlayingInfo(timeout: TimeInterval = 1.5) -> [String: Any]? {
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

    /// Artwork for the current Now Playing item, validated against the
    /// expected track's title AND artist (the title alone can update before
    /// the artwork payload during a track change, which would cache wrong art).
    /// Returns the image data plus MediaRemote's artwork identifier for
    /// cache-keying, so a stale identifier can never shadow fresh art.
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
