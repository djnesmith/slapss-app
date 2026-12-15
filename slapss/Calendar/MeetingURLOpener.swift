//
//  MeetingURLOpener.swift
//  slapss
//
//  Single entry point for opening a meeting join URL. Centralized so both
//  the alert overlay's "Join" button and the menu bar popover go through
//  the same native-app-preferring path.
//
//  Behavior:
//   - Microsoft Teams URLs are rewritten to `msteams://` so the desktop app
//     handles them directly. Falls back to https if Teams.app isn't installed.
//   - Google Meet URLs open in the Chrome-installed Google Meet web app when
//     the user turned on Settings → Google Meet → "Open in the Chrome Google Meet
//     app" and that app is installed. Otherwise the default browser.
//   - Zoom / Webex / others: their https join pages already redirect to the
//     native app on launch via their own custom URL schemes, so opening the
//     original URL is sufficient.
//   - When the user has turned on either browser-window preference, the https
//     open is handed to `BrowserWindowOpener` instead. See `BrowserPlacement`.
//

import AppKit
import Foundation

@MainActor
enum MeetingURLOpener {
    /// Google Meet's Chrome web-app id. Fixed for Meet, so it is the same on
    /// every Mac.
    private static let chromeMeetAppID = "kjgfgldnnfoeklkmfkjfagphfepbbdan"

    /// Bundle identifiers the Google Meet web app that Chrome installs into
    /// `~/Applications/Chrome Apps.localized/` can have, most likely first.
    /// Chrome builds them in `GetBundleIdentifierForShim`
    /// (chrome/browser/web_applications/os_integration/mac/web_app_shortcut_mac.mm):
    /// `com.google.Chrome.app.<app id>` for a multi-profile shim, or
    /// `com.google.Chrome.app.<profile folder, spaces as hyphens>-<app id>`
    /// for a shim tied to one profile. Profile folders are "Default" and
    /// "Profile N"; the first few cover nearly everyone.
    ///
    /// The app is a thin shim: LaunchServices hands it the URL and Chrome
    /// opens it in the Meet app window, since meet.google.com is inside the
    /// app's scope.
    static let chromeMeetAppBundleIDs: [String] = {
        let base = "com.google.Chrome.app."
        let profiles = ["Default"] + (1...9).map { "Profile-\($0)" }
        return [base + chromeMeetAppID] + profiles.map { base + $0 + "-" + chromeMeetAppID }
    }()

    /// The installed Chrome Meet app, or nil. LaunchServices lookups, so this
    /// works inside the sandbox without a file-access entitlement.
    static var chromeMeetAppURL: URL? {
        for bundleID in chromeMeetAppBundleIDs {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                return url
            }
        }
        return nil
    }

    /// - Parameter authUser: the Google `authuser` index for this meeting's
    ///   calendar, if the user configured one. When set and the URL is a
    ///   `meet.google.com` link, `?authuser=N` is applied so the meeting opens
    ///   in the matching Google account. Ignored for non-Meet URLs.
    /// - Parameter placement: the user's new-window / built-in-display
    ///   preferences. `.browserDecides` is the plain `NSWorkspace.open`.
    /// - Parameter pauseMedia: pause whatever is playing audio before opening.
    ///   Passed in rather than read here so this stays free of settings
    ///   plumbing.
    ///
    /// `placement` and `pauseMedia` deliberately have no defaults. Upstream's
    /// signature is `open(_:authUser:)`, so every upstream merge brings call
    /// sites written against it; with defaults they compile and silently
    /// ignore both settings (the 2.1.1 row Join and the 2.2.0 hero Join both
    /// arrived that way). Without defaults the merge fails to build instead.
    static func open(
        _ url: URL,
        authUser: String? = nil,
        placement: BrowserPlacement,
        pauseMedia: Bool
    ) {
        // A link outside the allowlist opens nothing, so it must not pause
        // anything either.
        guard let provider = MeetingProvider.resolve(url) else { return }
        // Ahead of every branch below, so it applies whether the meeting opens
        // in Teams, in the Chrome Meet app, in a placed browser window, or in
        // the plain workspace open. The open waits for the pause: run the other
        // way round, the new meeting tab's own video could be one of the things
        // paused.
        guard pauseMedia else {
            openWithoutPausing(url, provider: provider, authUser: authUser, placement: placement)
            return
        }
        MediaPauser.pausePlayingMedia {
            openWithoutPausing(url, provider: provider, authUser: authUser, placement: placement)
        }
    }

    private static func openWithoutPausing(
        _ url: URL,
        provider: MeetingProvider,
        authUser: String?,
        placement: BrowserPlacement
    ) {
        let target = applyAuthUserIfNeeded(url, provider: provider, authUser: authUser)

        if provider == .teams || provider == .teamsLive {
            if var components = URLComponents(url: target, resolvingAgainstBaseURL: false) {
                components.scheme = "msteams"
                if let deepLink = components.url,
                   NSWorkspace.shared.urlForApplication(toOpen: deepLink) != nil {
                    NSWorkspace.shared.open(deepLink)
                    return
                }
            }
        }

        if provider == .googleMeet,
           UserDefaults.standard.bool(forKey: AppSettings.openMeetInChromeAppKey),
           let meetApp = chromeMeetAppURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.open([target], withApplicationAt: meetApp, configuration: configuration) { _, error in
                // The shim can fail to launch (Chrome removed but the shim
                // left behind). Don't lose the join: use the default browser.
                guard error != nil else { return }
                Task { @MainActor in NSWorkspace.shared.open(target) }
            }
            return
        }

        // Placement is a browser-window concern, so it deliberately does not
        // apply to the msteams:// branch or the Chrome Meet app above — a
        // native Teams window or an installed web app is not a browser window
        // the user asked to place, and the Meet app setting is the more
        // specific choice for a Meet link.
        if BrowserWindowOpener.open(target, placement: placement) { return }

        NSWorkspace.shared.open(target)
    }

    /// Opens a calendar event directly in Calendar.app.
    ///
    /// ⚠️ Uses `ical://ekevent/<identifier>` — an **undocumented** URL scheme
    /// (not part of any public Apple API). It's widely reported to work
    /// across recent macOS versions, but Apple could change or drop it in a
    /// future release without notice. If "Open in Calendar" silently stops
    /// working after an OS update, this is the first place to check.
    static func openInCalendar(eventIdentifier: String) {
        guard let url = URL(string: "ical://ekevent/\(eventIdentifier)") else { return }
        NSWorkspace.shared.open(url)
    }

    /// Appends (or replaces) the `authuser` query parameter on Google Meet
    /// links. Leaves every other URL untouched. Replacing rather than blindly
    /// appending guards against a meeting link that already carries an
    /// `authuser` value.
    private static func applyAuthUserIfNeeded(_ url: URL, provider: MeetingProvider, authUser: String?) -> URL {
        guard provider == .googleMeet,
              let authUser, !authUser.isEmpty,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return url }

        var items = (components.queryItems ?? []).filter { $0.name != "authuser" }
        items.append(URLQueryItem(name: "authuser", value: authUser))
        components.queryItems = items
        return components.url ?? url
    }
}
