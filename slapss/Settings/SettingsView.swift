//
//  SettingsView.swift
//  slapss
//
//  Preferences window. Reachable via Cmd-, or the "Preferences…" entry in
//  the menu bar popover.
//

import AppKit
import EventKit
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var aggregator: CalendarAggregator
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var lm: LocalizationManager

    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    /// The About banner's mesh drifts only while this window is key.
    @Environment(\.controlActiveState) private var activeState

    @State private var launchAtLogin: Bool = LaunchAtLoginManager.isEnabled
    /// The join preference the user just switched on that still needs the
    /// Automation grant. Non-nil while the explanation alert is up; the
    /// preference is only written if the user chooses Continue.
    @State private var joiningNeedingPermission: JoiningPreference?
    /// Read with `AEDeterminePermissionToAutomateTarget(…, askUserIfNeeded:
    /// false)`, so opening Settings never asks the user for anything. The real
    /// prompt comes from macOS on the first join after they opt in.
    @State private var automationStatus: BrowserWindowOpener.AutomationStatus = .undetermined
    /// The default browser, resolved once per appearance rather than per body
    /// pass — identifying it costs a LaunchServices lookup plus reading another
    /// app's bundle off disk.
    @State private var browserFamily: BrowserFamily = .unknown
    @State private var browserName: String = ""

    var body: some View {
        TabView {
            generalTab
                .tabItem { Label(lm["settings.tab.general"], systemImage: "gearshape") }

            calendarsTab
                .tabItem { Label(lm["settings.tab.calendars"], systemImage: "calendar") }

            aboutTab
                .tabItem { Label(lm["settings.section.about"], systemImage: "info.circle") }
        }
        .frame(width: 480, height: 380)
        .task {
            aggregator.refreshSourcesIfNecessary()
            refreshBrowserState()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            aggregator.refreshSourcesIfNecessary()
            // Picks up a grant (or a revocation) the user just made in System
            // Settings, or a change of default browser, without needing the
            // window reopened.
            refreshBrowserState()
        }
    }

    // MARK: - Helpers

    /// Menu presets for the overlay lead time, in seconds. Short on purpose
    /// (the calendar-app pattern): anything else lives under "Custom…", so a
    /// new value never has to grow this list. 15 min is Can's cap.
    private static let overlayLeadPresets: [Int] = [0, 10, 30, 60, 120, 300, 600, 900]

    /// Values the Custom stepper walks through: 5–55 s in 5 s steps, then
    /// 1–15 whole minutes.
    private static let overlayLeadCustomSteps: [Int] =
        Array(stride(from: 5, through: 55, by: 5)) + (1...15).map { $0 * 60 }

    /// Picker tag for "Custom…". Never stored.
    private static let overlayLeadCustomTag = -1

    /// Set when the user picks "Custom…" while on a preset value. Otherwise
    /// the Custom row shows only for stored values outside the presets.
    @State private var overlayLeadCustomChosen = false

    private var overlayLeadIsCustom: Bool {
        overlayLeadCustomChosen || !Self.overlayLeadPresets.contains(settings.overlayLeadTimeSeconds)
    }

    private var overlayLeadSelection: Binding<Int> {
        Binding(
            get: { overlayLeadIsCustom ? Self.overlayLeadCustomTag : settings.overlayLeadTimeSeconds },
            set: { tag in
                if tag == Self.overlayLeadCustomTag {
                    overlayLeadCustomChosen = true
                } else {
                    overlayLeadCustomChosen = false
                    settings.overlayLeadTimeSeconds = tag
                }
            }
        )
    }

    /// Moves to the next custom step above/below the stored value. The
    /// stored value itself is never snapped: a legacy value off the steps
    /// (e.g. 45 s or 90 s from the v1.8.1 text field) keeps firing exactly
    /// as before until the user touches the stepper.
    private func stepOverlayLead(up: Bool) {
        let s = settings.overlayLeadTimeSeconds
        let steps = Self.overlayLeadCustomSteps
        if let next = up ? steps.first(where: { $0 > s }) : steps.last(where: { $0 < s }) {
            // Stay in Custom when a step lands on a preset (90 s → 2 min),
            // or the row would vanish under the user's pointer.
            overlayLeadCustomChosen = true
            settings.overlayLeadTimeSeconds = next
        }
    }

    /// Full sentence for a lead time ("30 seconds before", "1 minute
    /// before", "At meeting start"). Menu items, the Custom row and the
    /// VoiceOver value all use it, so nobody gets a bare, unit-less number.
    private func overlayLeadLabel(_ s: Int) -> String {
        if s == 0 { return lm["settings.alert.early.0"] }
        if s == 60 { return lm["settings.alert.early.1min"] }
        if s % 60 != 0 { return lm.t("settings.alert.early.secondsFormat", s) }
        return lm.t("settings.alert.early.minutesFormat", s / 60)
    }

    /// Marketing version from the bundle (e.g. "1.6").
    private var appVersionString: String {
        let info = Bundle.main.infoDictionary
        return info?["CFBundleShortVersionString"] as? String ?? "—"
    }

    // MARK: - Tabs

    /// Inline copy that explains the current reminder authorization state
    /// when the toggle is on but EventKit hasn't been granted access.
    private var reminderPermissionMessage: String {
        switch aggregator.reminderPermissionState {
        case .notDetermined:
            return lm["settings.reminders.notDetermined"]
        case .denied, .restricted:
            return lm["settings.reminders.denied"]
        case .granted:
            return ""
        }
    }

    private var generalTab: some View {
        Form {
            Section(lm["settings.section.language"]) {
                Picker(lm["settings.language.label"], selection: Binding(
                    get: { lm.language },
                    set: { lm.setLanguage($0) }
                )) {
                    ForEach(Language.allCases) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
                .pickerStyle(.menu)
            }

            Section(lm["settings.section.theme"]) {
                ThemeSwatchPicker()
                // No effect under Reduce Transparency, so don't offer it there.
                Toggle(lm["settings.alert.translucent"], isOn: $settings.translucentAlertBackdrop)
                    .disabled(reduceTransparency)
                Button {
                    AlertPreview.show(settings: settings, lm: lm)
                } label: {
                    Label(lm["settings.alert.preview"], systemImage: "play.rectangle")
                }
            }

            Section(lm["settings.section.alert"]) {
                Picker(lm["settings.leadTime.label"], selection: $settings.leadTimeMinutes) {
                    Text(lm["general.off"]).tag(0)
                    Text(lm["settings.leadTime.1before"]).tag(1)
                    Text(lm["settings.leadTime.5before"]).tag(5)
                    Text(lm["settings.leadTime.10before"]).tag(10)
                    Text(lm["settings.leadTime.15before"]).tag(15)
                    Text(lm["settings.leadTime.30before"]).tag(30)
                }
                .pickerStyle(.menu)
                // Caption disambiguating the two adjacent "lead time"
                // controls: this one is a standard notification…
                Text(lm["settings.leadTime.caption"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Picker(lm["settings.alert.showEarly"], selection: overlayLeadSelection) {
                    ForEach(Self.overlayLeadPresets, id: \.self) { s in
                        Text(overlayLeadLabel(s)).tag(s)
                    }
                    Divider()
                    Text(lm["settings.alert.early.custom"]).tag(Self.overlayLeadCustomTag)
                }
                .pickerStyle(.menu)
                if overlayLeadIsCustom {
                    LabeledContent(lm["settings.alert.early.customLabel"]) {
                        HStack(spacing: 6) {
                            Text(overlayLeadLabel(settings.overlayLeadTimeSeconds))
                                .monospacedDigit()
                            Stepper("") {
                                stepOverlayLead(up: true)
                            } onDecrement: {
                                stepOverlayLead(up: false)
                            }
                            .labelsHidden()
                            .accessibilityLabel(lm["settings.alert.early.customLabel"])
                            .accessibilityValue(overlayLeadLabel(settings.overlayLeadTimeSeconds))
                        }
                    }
                }
                // …and this one is the full-screen takeover alert.
                Text(lm["settings.alert.showEarly.caption"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle(lm["settings.alert.playSound"], isOn: $settings.alertSoundEnabled)
                Toggle(lm["settings.alert.allDisplays"], isOn: $settings.showAlertOnAllScreens)
                Toggle(lm["settings.alert.showReminders"], isOn: $settings.showReminders)
                    .onChange(of: settings.showReminders) { _, enabled in
                        aggregator.setRemindersEnabled(enabled)
                    }
                if settings.showReminders && aggregator.reminderPermissionState != .granted {
                    HStack(spacing: 8) {
                        Text(reminderPermissionMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if aggregator.reminderPermissionState == .notDetermined {
                            Button(lm["general.continue"]) {
                                Task { await aggregator.requestReminderAccess() }
                            }
                            .controlSize(.small)
                        } else {
                            Button(lm["general.openSystemSettings"]) {
                                SystemSettingsOpener.openRemindersPrivacy()
                            }
                            .controlSize(.small)
                        }
                    }
                }
                Toggle(lm["settings.alert.reminderOverlay"], isOn: $settings.showReminderOverlay)
                    .disabled(!settings.showReminders)
                Toggle(lm["settings.alert.pauseMedia"], isOn: $settings.pauseMediaOnJoin)
                Text(lm["settings.alert.pauseMedia.caption"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle(lm["settings.alert.onlyAccepted"], isOn: $settings.onlyAcceptedMeetings)
                // The filter fails open (unknown RSVP still fires) and is
                // scheduler-only — without this line users think it's broken
                // when a tentative meeting still shows up in the agenda.
                Text(lm["settings.alert.onlyAccepted.caption"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(lm["settings.alert.excludeKeywords"])
                    KeywordTokenField(
                        tokens: $settings.alertExcludedKeywords,
                        placeholder: lm["settings.alert.excludeKeywords.placeholder"]
                    )
                    .accessibilityLabel(lm["settings.alert.excludeKeywords"])
                }
                Text(lm["settings.alert.excludeKeywords.caption"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(lm["settings.section.menuBar"]) {
                Picker(lm["settings.menuBar.label"], selection: $settings.menuBarMeetingVisibility) {
                    Text(lm["general.off"]).tag(MenuBarMeetingVisibility.off)
                    Text(lm["settings.menuBar.whenClose"]).tag(MenuBarMeetingVisibility.whenClose)
                    Text(lm["settings.menuBar.allDay"]).tag(MenuBarMeetingVisibility.allDay)
                }
                .pickerStyle(.menu)
                Picker(lm["settings.menuBar.hideStarted"], selection: $settings.menuBarHideStartedMinutes) {
                    Text(lm["settings.menuBar.hideStarted.never"]).tag(AppSettings.neverHideStarted)
                    Text(lm["settings.menuBar.hideStarted.now"]).tag(0)
                    ForEach([5, 10, 15], id: \.self) { minutes in
                        Text(String(format: lm["settings.menuBar.hideStarted.after"], minutes)).tag(minutes)
                    }
                }
                .pickerStyle(.menu)
                Text(lm["settings.menuBar.caption"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(lm["settings.section.popover"]) {
                Toggle(lm["settings.popover.showEarlier"], isOn: $settings.showPastMeetingsToday)
            }

            Section(lm["settings.section.joining"]) {
                Toggle(lm["settings.joining.newWindow"], isOn: joiningBinding(.newWindow))
                Toggle(lm["settings.joining.builtInDisplay"], isOn: joiningBinding(.builtInDisplay))
                Text(lm["settings.joining.caption"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                // Only shown once a preference that needs the grant is on and
                // the grant is missing — otherwise the row is noise. Meetings
                // still open in this state, so the wording says so.
                if joiningNeedsAutomation, automationStatus == .denied {
                    HStack(spacing: 8) {
                        Text(lm.t("settings.joining.permissionDenied", browserDisplayName))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button(lm["general.openSystemSettings"]) {
                            SystemSettingsOpener.openAutomationPrivacy()
                        }
                        .controlSize(.small)
                    }
                }
                if joiningUnsupported {
                    Text(lm.t("settings.joining.unsupportedBrowser", browserDisplayName))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section(lm["settings.section.googleMeet"]) {
                Toggle(lm["settings.googleMeet.perCalendar"], isOn: $settings.enableGoogleAuthUser)
                Text(lm["settings.googleMeet.description"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle(lm["settings.googleMeet.chromeApp"], isOn: $settings.openMeetInChromeApp)
                Text(lm[MeetingURLOpener.chromeMeetAppURL == nil
                        ? "settings.googleMeet.chromeAppMissing"
                        : "settings.googleMeet.chromeAppDescription"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(lm["settings.section.startup"]) {
                Toggle(lm["settings.startup.launchAtLogin"], isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, newValue in
                        LaunchAtLoginManager.setEnabled(newValue)
                    }
            }

        }
        .formStyle(.grouped)
        .padding()
        .alert(
            lm.t("settings.joining.permissionTitle", browserDisplayName),
            isPresented: Binding(
                get: { joiningNeedingPermission != nil },
                set: { if !$0 { joiningNeedingPermission = nil } }
            )
        ) {
            Button(lm["general.continue"]) {
                if let preference = joiningNeedingPermission { setJoining(preference, true) }
                joiningNeedingPermission = nil
            }
            Button(lm["general.cancel"], role: .cancel) {
                joiningNeedingPermission = nil
            }
        } message: {
            Text(lm.t("settings.joining.permissionBody", browserDisplayName))
        }
    }

    // MARK: - Joining meetings

    /// The two join-in-browser preferences. Named rather than passed as a
    /// key path so the explanation alert can hold "which toggle is pending"
    /// in a single piece of `@State`.
    private enum JoiningPreference {
        case newWindow
        case builtInDisplay
    }

    private func refreshBrowserState() {
        automationStatus = BrowserWindowOpener.automationStatus()
        browserFamily = BrowserWindowOpener.defaultBrowserFamily()
        browserName = BrowserWindowOpener.defaultBrowserDisplayName() ?? ""
    }

    private var browserDisplayName: String {
        browserName.isEmpty ? lm["settings.joining.browserFallback"] : browserName
    }

    /// Whether the preferences as they stand need the Automation grant. Drives
    /// the denied-state row only — the toggles themselves ask about the
    /// placement they would produce, not the current one.
    private var joiningNeedsAutomation: Bool {
        settings.browserPlacement.requiresAutomation(in: browserFamily)
    }

    /// True when a preference is on that this browser cannot honour — today
    /// only Firefox, which has no scriptable window `bounds`. Saying so beats
    /// leaving a toggle that looks active and never does anything.
    private var joiningUnsupported: Bool {
        !settings.browserPlacement.isFullySupported(in: browserFamily)
    }

    private func joiningValue(_ preference: JoiningPreference) -> Bool {
        switch preference {
        case .newWindow: return settings.openMeetingsInNewWindow
        case .builtInDisplay: return settings.openMeetingsOnBuiltInDisplay
        }
    }

    private func setJoining(_ preference: JoiningPreference, _ value: Bool) {
        switch preference {
        case .newWindow: settings.openMeetingsInNewWindow = value
        case .builtInDisplay: settings.openMeetingsOnBuiltInDisplay = value
        }
    }

    /// The placement that would result from switching `preference` on, used to
    /// decide whether the grant is needed *before* writing the preference.
    /// The two interact: with Chromium, "new window" plus "built-in display"
    /// needs no permission, while "built-in display" alone does.
    private func placement(enabling preference: JoiningPreference) -> BrowserPlacement {
        var placement = settings.browserPlacement
        switch preference {
        case .newWindow: placement.opensNewWindow = true
        case .builtInDisplay: placement.forcesBuiltInDisplay = true
        }
        return placement
    }

    /// Switching a preference off is immediate. Switching one on that needs
    /// Apple events raises the in-app explanation first, so the system's own
    /// Automation prompt (which arrives later, on the first join) isn't the
    /// first the user hears of it.
    private func joiningBinding(_ preference: JoiningPreference) -> Binding<Bool> {
        Binding(
            get: { joiningValue(preference) },
            set: { newValue in
                guard newValue else {
                    setJoining(preference, false)
                    return
                }
                let needsGrant = placement(enabling: preference)
                    .requiresAutomation(in: browserFamily)
                if needsGrant, automationStatus != .granted {
                    joiningNeedingPermission = preference
                } else {
                    setJoining(preference, true)
                }
            }
        )
    }

    /// Split out from `generalTab` in v1.8 — the General tab had grown to 8
    /// sections crammed into a fixed-height window and scrolled awkwardly.
    /// About/version/support content doesn't relate to day-to-day settings
    /// anyway, so it gets its own tab rather than a taller window.
    private var aboutTab: some View {
        VStack(spacing: 0) {
            aboutBanner
            aboutForm
        }
    }

    /// Brand card on top of About, in the same theme-mesh surface as the
    /// popup's hero and the onboarding welcome card. Reuses the onboarding
    /// tagline, so no new strings.
    private var aboutBanner: some View {
        HStack(spacing: 14) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text("Slapss")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(settings.theme.accents.heroTitle)
                Text(lm["onboarding.welcome.tagline"])
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(settings.theme.accents.heroTime)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .meshCard(theme: settings.theme, cornerRadius: 14, energy: 0.3, animating: activeState == .key)
        .padding(.horizontal, 20)
        .padding(.top, 14)
    }

    private var aboutForm: some View {
        Form {
            Section(lm["settings.section.about"]) {
                LabeledContent(lm["settings.about.version"]) {
                    Text(appVersionString)
                        .foregroundStyle(.secondary)
                }

                LabeledContent(lm["settings.about.website"]) {
                    Button("slapss-app.com") {
                        if let url = URL(string: "https://www.slapss-app.com/") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.link)
                }

                LabeledContent(lm["settings.about.support"]) {
                    Button("info@slapss-app.com") {
                        if let url = URL(string: "mailto:info@slapss-app.com") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.link)
                }

                // Slapss claims your calendar never leaves the Mac. About is
                // where someone checks that kind of claim, so the source link
                // belongs here rather than buried in onboarding.
                LabeledContent(lm["settings.about.sourceCode"]) {
                    Button("github.com/theshiver/slapss-app") {
                        if let url = URL(string: "https://github.com/theshiver/slapss-app") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.link)
                }

                Button(lm["settings.about.tourAgain"]) {
                    settings.onboardingCompleted = false
                    // Capture Settings window BEFORE openWindow() — that call
                    // makes the new onboarding window key, so keyWindow would
                    // point to onboarding (and close it) if we wait until after.
                    let settingsWindow = NSApp.keyWindow
                    openWindow(id: WindowID.onboarding)
                    NSApp.activate(ignoringOtherApps: true)
                    settingsWindow?.close()
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private var calendarsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                eventKitSection
                Divider()
                GoogleSettingsSection(
                    google: aggregator.google,
                    binding: bindingForGoogle(id:),
                    onClearEmptySentinel: {
                        if settings.enabledGoogleCalendarIDs == ["__none__"] {
                            settings.enabledGoogleCalendarIDs = []
                            aggregator.setEnabledGoogleCalendars([])
                        }
                    }
                )
                Divider()
                MicrosoftSettingsSection(
                    graph: aggregator.graph,
                    binding: bindingForGraph(id:),
                    onClearEmptySentinel: {
                        if settings.enabledGraphCalendarIDs == ["__none__"] {
                            settings.enabledGraphCalendarIDs = []
                            aggregator.setEnabledGraphCalendars([])
                        }
                    },
                    onEmailAdmin: openAdminEmailDraft,
                    onCopyAdminLink: copyAdminConsentURL
                )
            }
            .padding()
        }
    }

    private var eventKitSection: some View {
        let calendars = aggregator.availableEventKitCalendars
        let pickerCalendarIDs = Self.googleAuthUserCalendarIDs(
            in: calendars.map { ($0.calendarIdentifier, $0.source.title) }
        )

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(lm["settings.calendars.macos.title"])
                    .font(.headline)
                Spacer()
                if aggregator.permissionState == .granted {
                    Toggle("", isOn: Binding(
                        get: { settings.appleCalendarEnabled },
                        set: { newValue in
                            if newValue && settings.enabledEventKitCalendarIDs == ["__none__"] {
                                settings.enabledEventKitCalendarIDs = []
                                aggregator.setEnabledEventKitCalendars([])
                            }
                            settings.appleCalendarEnabled = newValue
                            aggregator.setAppleCalendarEnabled(newValue)
                        }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .accessibilityLabel(lm["settings.calendars.macos.title"])
                }
            }
            Text(lm["settings.calendars.macos.description"])
                .font(.caption)
                .foregroundStyle(.secondary)

            // Without calendar permission the ForEach below is empty and the
            // tab dead-ends (title + description, no calendars, no way
            // forward). Mirror the popover's permission states so the user
            // can grant or fix access from right here.
            switch aggregator.permissionState {
            case .notDetermined:
                Button(lm["general.continue"]) {
                    Task { await aggregator.requestAccess() }
                }
                .controlSize(.small)
            case .denied, .restricted:
                Text(lm["popover.permissionDenied"])
                    .font(.caption)
                    .foregroundStyle(.red)
                Text(lm["popover.permissionDeniedHelp"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(lm["general.openSystemSettings"]) {
                    SystemSettingsOpener.openCalendarPrivacy()
                }
                .controlSize(.small)
            case .granted:
                if !settings.appleCalendarEnabled {
                    Text(lm["settings.calendars.macos.disabled"])
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(calendars, id: \.calendarIdentifier) { calendar in
                        VStack(alignment: .leading, spacing: 2) {
                            Toggle(isOn: bindingForEventKit(id: calendar.calendarIdentifier)) {
                                HStack {
                                    Circle()
                                        .fill(Color(cgColor: calendar.cgColor))
                                        .frame(width: 10, height: 10)
                                    Text(calendar.title)
                                    Spacer()
                                    Text(calendar.source.title)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .toggleStyle(.checkbox)

                            if settings.enableGoogleAuthUser,
                               pickerCalendarIDs.contains(calendar.calendarIdentifier) {
                                Picker(
                                    lm["settings.calendars.openMeetAs"],
                                    selection: authUserBinding(id: calendar.calendarIdentifier)
                                ) {
                                    Text(lm["settings.calendars.defaultAccount"]).tag(-1)
                                    ForEach(0..<5) { index in
                                        Text(lm.t("settings.calendars.account", index, index)).tag(index)
                                    }
                                }
                                .pickerStyle(.menu)
                                .controlSize(.small)
                                .padding(.leading, 18)
                            }
                        }
                    }

                    if settings.enableGoogleAuthUser {
                        Text(lm["settings.calendars.authUserHint"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                    }
                }
            }
        }
    }

    /// Which calendars show the Google `authuser` picker: all of them.
    ///
    /// Eligibility deliberately ignores `sourceTitle`. Public EventKit exposes
    /// no provider for a CalDAV source, so identifying Google calendars meant
    /// substring-matching the source title — which is the account's nickname in
    /// System Settings, and freely editable. A Google Workspace account renamed
    /// to something like "IN" failed the match, and the all-calendars fallback
    /// was global rather than per-account, so a second account that did match
    /// ("Gmail") suppressed the fallback everywhere. The picker then hid on
    /// exactly the calendars carrying Meet links.
    ///
    /// Offering it everywhere is safe: the setting is opt-in and off by
    /// default, and a value set on a non-Google calendar is inert because
    /// `MeetingURLOpener.applyAuthUserIfNeeded` rewrites `meet.google.com`
    /// URLs only. `sourceTitle` stays in the signature so the rule can be
    /// asserted against the account names that used to break it.
    static func googleAuthUserCalendarIDs(
        in calendars: [(id: String, sourceTitle: String)]
    ) -> Set<String> {
        Set(calendars.map(\.id))
    }

    /// Per-calendar Google `authuser` index. `-1` is the sentinel for
    /// "Default account" (no `authuser` applied) — distinct from index 0,
    /// which is a real, valid first account.
    private func authUserBinding(id: String) -> Binding<Int> {
        Binding(
            get: { settings.authUserByCalendar[id] ?? -1 },
            set: { newValue in
                if newValue < 0 {
                    settings.authUserByCalendar.removeValue(forKey: id)
                } else {
                    settings.authUserByCalendar[id] = newValue
                }
            }
        )
    }

    private func adminConsentURL() -> URL? {
        URL(string: "https://login.microsoftonline.com/organizations/adminconsent?client_id=\(MSALConfig.clientID)")
    }

    private func openAdminEmailDraft() {
        let consent = adminConsentURL()?.absoluteString ?? ""
        let subject = "Approval request: Slapss for macOS"
        let body = """
        Hi,

        I'd like to use Slapss, a macOS app that reminds me about upcoming meetings on my Mac. It needs to be approved on our tenant before I can sign in with my work account.

        What it requests:
        • Calendars.Read — read my calendar to schedule reminders
        • User.Read — display my name in the app

        It does NOT write to my calendar, send anything anywhere, or share data with any third party. All event data stays on my Mac.

        To approve it tenant-wide as an admin, sign in here in one click:
        \(consent)

        Thanks!
        """

        var components = URLComponents()
        components.scheme = "mailto"
        components.path = ""
        components.queryItems = [
            URLQueryItem(name: "subject", value: subject),
            URLQueryItem(name: "body", value: body),
        ]
        if let url = components.url {
            NSWorkspace.shared.open(url)
        }
    }

    private func copyAdminConsentURL() {
        guard let url = adminConsentURL() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    private func bindingForEventKit(id: String) -> Binding<Bool> {
        Binding(
            get: {
                settings.enabledEventKitCalendarIDs.isEmpty ||
                settings.enabledEventKitCalendarIDs.contains(id)
            },
            set: { newValue in
                if settings.enabledEventKitCalendarIDs.isEmpty {
                    let all = aggregator.availableEventKitCalendars.map(\.calendarIdentifier)
                    settings.enabledEventKitCalendarIDs = Set(all)
                }
                if newValue {
                    settings.enabledEventKitCalendarIDs.insert(id)
                } else {
                    settings.enabledEventKitCalendarIDs.remove(id)
                    if settings.enabledEventKitCalendarIDs.isEmpty {
                        settings.appleCalendarEnabled = false
                        aggregator.setAppleCalendarEnabled(false)
                        return
                    }
                }
                aggregator.setEnabledEventKitCalendars(settings.enabledEventKitCalendarIDs)
            }
        )
    }

    private func bindingForGraph(id: String) -> Binding<Bool> {
        calendarBinding(
            id: id,
            keyPath: \.enabledGraphCalendarIDs,
            allIDs: { aggregator.graph.availableCalendars.map(\.id) },
            apply: aggregator.setEnabledGraphCalendars
        )
    }

    private func bindingForGoogle(id: String) -> Binding<Bool> {
        calendarBinding(
            id: id,
            keyPath: \.enabledGoogleCalendarIDs,
            allIDs: { aggregator.google.availableCalendars.map(\.id) },
            apply: aggregator.setEnabledGoogleCalendars
        )
    }

    private func calendarBinding(
        id: String,
        keyPath: ReferenceWritableKeyPath<AppSettings, Set<String>>,
        allIDs: @escaping () -> [String],
        apply: @escaping (Set<String>) -> Void
    ) -> Binding<Bool> {
        Binding(
            get: {
                let current = settings[keyPath: keyPath]
                return current.isEmpty || current.contains(id)
            },
            set: { newValue in
                var updated = settings[keyPath: keyPath]
                if updated.isEmpty {
                    updated = Set(allIDs())
                }
                if newValue {
                    updated.remove("__none__")
                    updated.insert(id)
                } else {
                    updated.remove(id)
                    if updated.isEmpty {
                        updated = ["__none__"]
                    }
                }
                settings[keyPath: keyPath] = updated
                apply(updated)
            }
        )
    }
}

private func calendarColorFromHex(_ hex: String?) -> Color {
    guard var hex else { return .secondary }
    if hex.hasPrefix("#") { hex.removeFirst() }
    guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return .secondary }
    return Color(
        red: Double((value >> 16) & 0xFF) / 255,
        green: Double((value >> 8) & 0xFF) / 255,
        blue: Double(value & 0xFF) / 255
    )
}

private struct GoogleSettingsSection: View {
    @ObservedObject var google: GoogleSource
    let binding: (String) -> Binding<Bool>
    let onClearEmptySentinel: () -> Void
    @EnvironmentObject private var lm: LocalizationManager

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(lm["settings.google.title"])
                    .font(.headline)
                Spacer()
                actionButton
            }

            switch google.state {
            case .signedOut:
                Text(lm["settings.google.description"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

            case .signingIn:
                ProgressView(lm["settings.google.signingIn"])
                    .controlSize(.small)

            case .signedIn(let displayName):
                if let displayName {
                    Text(lm.t("settings.google.signedInAs", displayName))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(google.availableCalendars) { calendar in
                    Toggle(isOn: binding(calendar.id)) {
                        HStack {
                            Circle()
                                .fill(calendarColorFromHex(calendar.backgroundColor))
                                .frame(width: 10, height: 10)
                            Text(calendar.summaryOverride ?? calendar.summary ?? calendar.id)
                            if calendar.primary == true {
                                Text(lm["settings.google.primary"])
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                }

            case .error(let message):
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var actionButton: some View {
        switch google.state {
        case .signedOut, .error:
            Button(lm["settings.google.connect"]) {
                onClearEmptySentinel()
                Task { await google.signIn() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(!google.isConfigured)

        case .signingIn:
            EmptyView()

        case .signedIn:
            Button(lm["settings.google.signOut"]) {
                onClearEmptySentinel()
                Task { await google.signOut() }
            }
            .controlSize(.small)
        }
    }
}

private struct MicrosoftSettingsSection: View {
    @ObservedObject var graph: GraphSource
    let binding: (String) -> Binding<Bool>
    let onClearEmptySentinel: () -> Void
    let onEmailAdmin: () -> Void
    let onCopyAdminLink: () -> Void
    @EnvironmentObject private var lm: LocalizationManager

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(lm["settings.microsoft.title"])
                    .font(.headline)
                Spacer()
                actionButton
            }

            switch graph.state {
            case .signedOut:
                Text(lm["settings.microsoft.description"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                adminHelpDisclosure

            case .signingIn:
                ProgressView(lm["settings.microsoft.signingIn"])
                    .controlSize(.small)

            case .signedIn(let displayName):
                if let displayName {
                    Text(lm.t("settings.microsoft.signedInAs", displayName))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(graph.availableCalendars) { calendar in
                    Toggle(isOn: binding(calendar.id)) {
                        HStack {
                            Circle()
                                .fill(calendarColorFromHex(calendar.hexColor))
                                .frame(width: 10, height: 10)
                            Text(calendar.name)
                            if calendar.isDefaultCalendar == true {
                                Text(lm["settings.microsoft.default"])
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                }

            case .error(let message):
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                adminHelpDisclosure
            }
        }
    }

    private var adminHelpDisclosure: some View {
        DisclosureGroup(lm["settings.microsoft.adminHelp"]) {
            VStack(alignment: .leading, spacing: 8) {
                Text(lm["settings.microsoft.adminDescription"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    Button(lm["settings.microsoft.emailAdmin"]) { onEmailAdmin() }
                    Button(lm["settings.microsoft.copyLink"]) { onCopyAdminLink() }
                }
                .controlSize(.small)
            }
            .padding(.top, 4)
        }
        .font(.callout)
    }

    @ViewBuilder
    private var actionButton: some View {
        switch graph.state {
        case .signedOut, .error:
            Button(lm["settings.microsoft.connect"]) {
                onClearEmptySentinel()
                Task { await graph.signIn() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(!graph.isConfigured)

        case .signingIn:
            EmptyView()

        case .signedIn:
            Button(lm["settings.microsoft.signOut"]) {
                onClearEmptySentinel()
                Task { await graph.signOut() }
            }
            .controlSize(.small)
        }
    }
}

/// AppKit's token field (Mail's To: field): each word becomes a removable
/// chip on Return or comma. SwiftUI has no equivalent. Tokens are written back
/// only when a token is committed or editing ends, never per keystroke, so a
/// half-typed "l" never briefly silences every meeting with an L-word.
private struct KeywordTokenField: NSViewRepresentable {
    @Binding var tokens: [String]
    let placeholder: String

    func makeNSView(context: Context) -> NSTokenField {
        let field = NSTokenField()
        field.delegate = context.coordinator
        field.placeholderString = placeholder
        field.objectValue = tokens
        return field
    }

    func updateNSView(_ field: NSTokenField, context: Context) {
        context.coordinator.parent = self
        field.placeholderString = placeholder
        // Don't clobber text the user is still typing.
        if field.currentEditor() == nil, (field.objectValue as? [String]) != tokens {
            field.objectValue = tokens
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, NSTokenFieldDelegate {
        var parent: KeywordTokenField
        init(parent: KeywordTokenField) { self.parent = parent }

        func tokenField(_ tokenField: NSTokenField, shouldAdd tokens: [Any], at index: Int) -> [Any] {
            // objectValue doesn't include the new token until this returns.
            DispatchQueue.main.async { self.commit(tokenField) }
            return tokens
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            if let field = obj.object as? NSTokenField { commit(field) }
        }

        /// Trims, drops empties, and de-duplicates case-insensitively,
        /// keeping the first spelling.
        private func commit(_ field: NSTokenField) {
            var seen = Set<String>()
            let cleaned = (field.objectValue as? [Any] ?? [])
                .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
            if cleaned != parent.tokens { parent.tokens = cleaned }
        }
    }
}
