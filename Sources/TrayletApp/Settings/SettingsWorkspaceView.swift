import AppKit
import SwiftUI

@MainActor struct SettingsWorkspaceView: View {
    @ObservedObject var preferences: PreferencesStore
    @ObservedObject var shortcuts: ShortcutManager
    @ObservedObject var ocr: OCRConfiguration
    @ObservedObject var translation: TranslationConfiguration
    let languagePacks: TranslationLanguagePackController
    let clipboard: ClipboardFeature
    @ObservedObject var navigation: SettingsNavigation
    @ObservedObject var actions: SettingsActions
    @ObservedObject var updater: UpdateController
    var onRequestQuitForUpdate: @MainActor () -> Void
    @ObservedObject var localization: Localization

    init(
        preferences: PreferencesStore,
        shortcuts: ShortcutManager,
        ocr: OCRConfiguration = OCRConfiguration(),
        translation: TranslationConfiguration,
        languagePacks: TranslationLanguagePackController,
        clipboard: ClipboardFeature,
        navigation: SettingsNavigation,
        actions: SettingsActions,
        updater: UpdateController? = nil,
        onRequestQuitForUpdate: @MainActor @escaping () -> Void = { NSApp.terminate(nil) },
        localization: Localization = .shared
    ) {
        self.preferences = preferences
        self.shortcuts = shortcuts
        self.ocr = ocr
        self.translation = translation
        self.languagePacks = languagePacks
        self.clipboard = clipboard
        self.navigation = navigation
        self.actions = actions
        self.updater = updater ?? UpdateController(preferences: preferences, actions: actions)
        self.onRequestQuitForUpdate = onRequestQuitForUpdate
        self.localization = localization
    }
    @StateObject private var permissionStatus = PermissionStatus()
    @State private var confirmPreferenceRecovery = false
    @State private var copiedVersionInfo = false
    @State private var copyFeedbackTask: Task<Void, Never>?
    @State private var showLicenseSheet = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var english: Bool { localization.english }
    private func text(_ chinese: String, _ english: String) -> String { self.english ? english : chinese }
    var body: some View {
        GeometryReader { geometry in
            HStack(alignment: .top, spacing: 0) {
                sidebar
                    .frame(width: geometry.size.width < 660 ? (english ? 176 : 168) : Design.Layout.settingsSidebarWidth)
                    .mac27SidebarSurface()
                Divider()
                VStack(spacing: 0) {
                    toolbar
                    detail
                }
                .mac27ContentSurface()
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(ShortcutRecordingResponder(manager: shortcuts).frame(width: 0, height: 0))
        .preferredColorScheme(preferences.value.appearance == .system ? nil : preferences.value.appearance == .dark ? .dark : .light)
        .environment(\.locale, Locale(identifier: english ? "en" : "zh-Hans"))
        .alert(text("快捷键已被占用", "Shortcut already assigned"), isPresented: Binding(get: { shortcuts.conflict != nil }, set: { if !$0 && shortcuts.conflict != nil { shortcuts.keepExisting() } })) {
            Button(text("保留原绑定", "Keep existing"), role: .cancel) { shortcuts.keepExisting() }
            Button(text("替换原绑定", "Replace existing"), role: .destructive) { shortcuts.replaceExisting() }
            Button(text("重新录入", "Record another")) { shortcuts.retry() }
        } message: {
            if let conflict = shortcuts.conflict {
                Text("\(conflict.proposed.display) · \(actionTitle(conflict.occupiedBy))\n" + text("替换后，该动作的原快捷键将被清空。", "Replacing clears the shortcut of the action above."))
            }
        }
        .onChange(of: navigation.current) { _, _ in shortcuts.cancel() }
        .onDisappear {
            shortcuts.cancel()
            copyFeedbackTask?.cancel()
        }
        .sheet(isPresented: $showLicenseSheet) { aboutLicenseSheet }
    }

    static let repositoryURL = URL(string: "https://github.com/isharechat/traylet")!
    static let releasesURL = URL(string: "https://github.com/isharechat/traylet/releases")!
    static let issuesURL = URL(string: "https://github.com/isharechat/traylet/issues")!

    static func appSummary(english: Bool) -> String {
        english
            ? "Lightweight native macOS menu bar utility for screenshot annotation, translation, OCR, and clipboard history."
            : "轻量原生 macOS 菜单栏工具，集成截图标注、翻译、OCR 与剪贴板历史。"
    }

    static func currentMacOSVersionString() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.patchVersion > 0
            ? "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
            : "macOS \(v.majorVersion).\(v.minorVersion)"
    }

    static func diagnosticVersionString(version: String, build: String, osVersion: String = currentMacOSVersionString()) -> String {
        "Traylet \(version) (Build \(build)) · \(osVersion)"
    }

    static func thirdPartyNoticeText(english: Bool) -> String {
        english
            ? "Uses Apple-provided macOS system frameworks only. Package.swift declares no third-party Swift package dependencies and bundles no paid third-party components."
            : "仅使用 Apple 提供的 macOS 系统框架，Package.swift 未声明第三方 Swift 包依赖，无第三方付费组件。"
    }

    static func lastCheckedCaption(date: Date, english: Bool, calendar: Calendar = .current, now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        if calendar.isDate(date, inSameDayAs: now) {
            formatter.dateFormat = "HH:mm"
            let time = formatter.string(from: date)
            return english
                ? "Last checked: Today \(time)"
                : "上次检查：今天 \(time)"
        }
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let dateTime = formatter.string(from: date)
        return english
            ? "Last checked: \(dateTime)"
            : "上次检查：\(dateTime)"
    }

    private var toolbar: some View {
        Mac27ToolbarBar {
            Text(navigation.current.title(english: english))
                .font(.system(size: 13, weight: .bold))
            Spacer(minLength: 8)
            if navigation.current == .shortcuts, shortcuts.recordingAction != nil {
                Mac27GlassCapsule(spacing: 4, horizontalPadding: 10) {
                    Button(text("取消录入", "Cancel Recording")) { shortcuts.cancel() }
                        .buttonStyle(.plain)
                        .font(.callout)
                }
            } else if navigation.current == .clipboard {
                Mac27GlassCapsule(spacing: 4, horizontalPadding: 10) {
                    Button(text("打开剪贴板", "Open Clipboard")) { clipboard.present() }
                        .buttonStyle(.plain)
                        .font(.callout)
                        .fixedSize()
                }
            }
        }
    }

    /// macOS 27 full-height translucent sidebar with monochrome accent icons and neutral pill selection.
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear
                .frame(height: 36)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(SettingsSectionGroup.allCases) { group in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.title(english: english))
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.bottom, 3)
                            ForEach(group.sections) { section in
                                SettingsSidebarRow(
                                    section: section,
                                    title: section.title(english: english),
                                    selected: navigation.current == section
                                ) {
                                    withAnimation(Design.Animation.snappy) {
                                        navigation.navigate(to: section)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, 14)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
    private var detail: some View {
        Group {
            switch navigation.current {
            case .general: general
            case .shortcuts: shortcutSettings
            case .ocr:
                OCRConfigurationView(
                    configuration: ocr,
                    canReuseTranslation: isAIConfigurationReady(
                        provider: translation.provider,
                        endpoint: translation.endpoint,
                        credential: translation.credential
                    ),
                    onReuseTranslation: {
                        ocr.provider = translation.provider
                        ocr.endpoint = translation.endpoint
                        ocr.credential = translation.credential
                    }
                )
            case .translation:
                TranslationConfigurationView(
                    configuration: translation,
                    languagePacks: languagePacks,
                    canReuseOCR: isAIConfigurationReady(
                        provider: ocr.provider,
                        endpoint: ocr.endpoint,
                        credential: ocr.credential
                    ),
                    onReuseOCR: {
                        translation.provider = ocr.provider
                        translation.endpoint = ocr.endpoint
                        translation.credential = ocr.credential
                    }
                )
            case .clipboard: ClipboardFeatureSettingsView(feature: clipboard)
            case .permissions: PermissionsSettingsView(status: permissionStatus, actions: actions)
            case .about: about
            }
        }
        .formStyle(.grouped).scrollContentBackground(.hidden).toggleStyle(.switch)
        .id(navigation.current)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    private var general: some View {
        Form {
            Section(text("界面", "Interface")) {
                Picker(text("语言", "Language"), selection: Binding(get: { preferences.value.language }, set: actions.setLanguage)) {
                    Text(text("跟随系统", "System")).tag(Language.system)
                    Text("简体中文").tag(Language.simplifiedChinese)
                    Text("English").tag(Language.english)
                }
                Picker(text("外观", "Appearance"), selection: Binding(get: { preferences.value.appearance }, set: actions.setAppearance)) {
                    Text(text("系统", "System")).tag(Appearance.system)
                    Text(text("浅色", "Light")).tag(Appearance.light)
                    Text(text("深色", "Dark")).tag(Appearance.dark)
                }.pickerStyle(.segmented)
                Toggle(text("玻璃效果", "Glass effects"), isOn: Binding(get: { preferences.value.glassEnabled }, set: actions.setGlass))
            }
            if preferences.failure != nil || actions.issue != nil {
                Section {
                    if let failure = preferences.failure {
                        Label(L(failure), systemImage: "exclamationmark.triangle")
                        Button(text("备份并恢复默认…", "Back up and restore defaults…")) { confirmPreferenceRecovery = true }
                    }
                    if let issue = actions.issue { Label(L(issue), systemImage: "exclamationmark.triangle") }
                }
            }
        }
        .alert(text("恢复新版本默认设置？", "Restore new-version defaults?"), isPresented: $confirmPreferenceRecovery) {
            Button(text("取消", "Cancel"), role: .cancel) {}
            Button(text("备份并恢复默认", "Back up and restore defaults"), role: .destructive) { actions.recoverPreferences(shortcuts: shortcuts) }
        } message: {
            Text(text("先备份损坏的文件，再恢复语言、外观和快捷键。其他数据不受影响。", "The damaged file is backed up first, then language, appearance and shortcuts are reset. Other data is unaffected."))
        }
    }
    private var shortcutSettings: some View {
        Form {
            Section(text("截图", "Capture")) {
                ForEach([Action.regionCapture, .screenCapture, .scrollingCapture], id: \.self, content: shortcutRow)
            }
            Section(text("翻译与识别", "Translation & OCR")) {
                ForEach([Action.inputTranslation, .captureTranslation, .ocr], id: \.self, content: shortcutRow)
            }
            if let message = shortcuts.message {
                Section(text("剪贴板", "Clipboard")) {
                    shortcutRow(.clipboard)
                }
                Section {
                    Label(L(message), systemImage: shortcuts.recordingAction == nil ? "exclamationmark.triangle" : "keyboard")
                        .textSelection(.enabled)
                } footer: {
                    shortcutFooterActions
                }
            } else {
                Section {
                    shortcutRow(.clipboard)
                } header: {
                    Text(text("剪贴板", "Clipboard"))
                } footer: {
                    shortcutFooterActions
                }
            }
        }
    }

    @ViewBuilder
    private func shortcutRow(_ action: Action) -> some View {
        let chord = preferences.value.shortcuts.first(where: { $0.action == action })?.chord
        let recording = shortcuts.recordingAction == action
        ShortcutSettingsRow(
            title: actionTitle(action),
            chordDisplay: chord?.display,
            recording: recording,
            promptText: text("请按组合键…", "Press shortcut…"),
            emptyText: text("未设置", "Not set"),
            helpText: text("录入快捷键；Esc 取消", "Record shortcut; Escape cancels"),
            clearHelpText: text("清空", "Clear") + " " + actionTitle(action),
            accessibilitySuffix: text("快捷键", " shortcut"),
            onBegin: { shortcuts.begin(action) },
            onClear: { shortcuts.clear(action) }
        )
    }

    private var shortcutFooterActions: some View {
        HStack {
            Spacer()
            if shortcuts.recordingAction != nil {
                Button(text("取消录入", "Cancel Recording")) { shortcuts.cancel() }
                    .buttonStyle(.borderless)
            }
            Button(text("恢复默认", "Restore Defaults")) { shortcuts.restoreDefaults() }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 4)
    }
    private func actionTitle(_ action: Action) -> String {
        L(action.title)
    }
    private var about: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 14) {
                aboutHero
                aboutUpdatesSection
                aboutOpenSourceSection
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
    }

    private var aboutHero: some View {
        VStack(spacing: 8) {
            BrandIcon(size: 64)
                .shadow(color: Color.accentColor.opacity(0.22), radius: 8, y: 3)
            Text("Traylet")
                .font(.system(size: 18, weight: .bold))
            VersionCopyPill(
                label: version,
                copied: copiedVersionInfo,
                copiedText: text("已复制", "Copied"),
                helpText: text("点击复制版本与系统诊断信息", "Click to copy version and system diagnostic info")
            ) {
                copyDiagnosticVersionInfo()
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 4)
    }

    private var aboutUpdatesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text("软件更新", "Software Updates"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
            AboutGroupedCard {
                updateStatusRow
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                Divider()
                HStack(spacing: 12) {
                    Text(text("自动检查更新", "Check for updates automatically"))
                        .font(.body)
                    Spacer(minLength: 8)
                    Toggle(text("自动检查更新", "Check for updates automatically"),
                           isOn: Binding(get: { preferences.value.autoCheckUpdates }, set: actions.setAutoCheckUpdates))
                        .labelsHidden()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                Divider()
                HStack(spacing: 12) {
                    Text(text("包含开源预览版", "Include open-source preview releases"))
                        .font(.body)
                    Spacer(minLength: 8)
                    Toggle(
                        text("包含开源预览版", "Include open-source preview releases"),
                        isOn: Binding(
                            get: { preferences.value.includePreviewUpdates },
                            set: { value in
                                actions.setIncludePreviewUpdates(value)
                                Task { await updater.checkForUpdates(manual: false) }
                            }
                        )
                    )
                    .labelsHidden()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }
        }
    }

    private var aboutOpenSourceSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text("开源与许可", "Open Source & Legal"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
            AboutGroupedCard {
                HStack {
                    Text(text("GitHub 仓库", "GitHub Repository"))
                    Spacer()
                    aboutExternalLink("isharechat/traylet", destination: Self.repositoryURL)
                        .help(Self.repositoryURL.absoluteString)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                Divider()
                HStack {
                    Text(text("更新日志与问题反馈", "Changelog & Feedback"))
                    Spacer()
                    HStack(spacing: 6) {
                        aboutExternalLink("Releases", destination: Self.releasesURL)
                        Text("·").foregroundStyle(.tertiary)
                        aboutExternalLink("Issues", destination: diagnosticIssuesURL)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                Divider()
                AboutActionRow(
                    title: text("许可与第三方声明", "License & Third-Party Notices"),
                    trailingDetail: "MIT License"
                ) {
                    showLicenseSheet = true
                }
            }
        }
    }

    private func aboutExternalLink(_ label: String, destination: URL) -> some View {
        Link(destination: destination) {
            HStack(spacing: 3) {
                Text(label)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(Color.accentColor)
        }
    }

    private var aboutLicenseSheet: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(text("许可与第三方声明", "License & Third-Party Notices"))
                .font(.headline)
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 12)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("MIT License")
                        .font(.subheadline.weight(.semibold))
                    Text("Copyright (c) 2026 Traylet contributors")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: Design.Radius.control))
                Text(Self.thirdPartyNoticeText(english: english))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .padding(20)
            Divider()
            HStack {
                Spacer()
                Button(text("完成", "Done")) { showLicenseSheet = false }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 420)
    }

    @ViewBuilder
    private var updateStatusRow: some View {
        switch updater.state {
        case .idle:
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Circle().fill(Color.secondary.opacity(0.45)).frame(width: 8, height: 8)
                        Text(text("版本检查就绪", "Ready to check"))
                            .font(.body.weight(.semibold))
                    }
                    if let lastCheckedAt = updater.lastCheckedAt {
                        Text(Self.lastCheckedCaption(date: lastCheckedAt, english: english))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                checkUpdatesButton
            }
        case .checking:
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(text("正在检查更新…", "Checking for updates…"))
                        .font(.body.weight(.semibold))
                }
                Spacer(minLength: 8)
                Button(text("检查中…", "Checking…")) {}
                    .disabled(true)
            }
        case .upToDate(let date):
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Circle().fill(Color.green).frame(width: 8, height: 8)
                        Text(text("已是最新版本", "You're up to date"))
                            .font(.body.weight(.semibold))
                    }
                    Text(Self.lastCheckedCaption(date: date, english: english))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                checkUpdatesButton
            }
        case .available(let release):
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Circle().fill(Color.accentColor).frame(width: 8, height: 8)
                            Text(text("有可用更新", "Update available"))
                                .font(.body.weight(.semibold))
                        }
                        Text(text("发现新版本 \(release.displayVersion)", "Found version \(release.displayVersion)"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button(text("重新检查", "Recheck")) {
                        Task { await updater.checkForUpdates(manual: true) }
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(text("发现新版本", "Update available") + ": \(release.displayVersion)")
                        .font(.subheadline.weight(.semibold))
                    if !release.releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(release.releaseNotes)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(4)
                    }
                    HStack(spacing: 8) {
                        if release.downloadURL != nil && release.sha256URL != nil {
                            Button(text("下载并校验", "Download & Verify")) {
                                Task { await updater.downloadUpdate() }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        githubButton(for: release)
                        Button(text("跳过此版本", "Skip This Version")) {
                            updater.skipVersion(release)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: Design.Radius.control))
                .overlay(
                    RoundedRectangle(cornerRadius: Design.Radius.control)
                        .strokeBorder(Color.accentColor.opacity(0.22), lineWidth: 0.75)
                )
            }
        case .downloading(let release):
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(text("正在下载更新…", "Downloading update…"))
                            .font(.body.weight(.semibold))
                    }
                    Text(text("正在下载并校验 SHA-256", "Downloading and verifying SHA-256") + " (\(release.displayVersion))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
            }
        case .readyToInstall(let release, _, let canReplaceInPlace):
            VStack(alignment: .leading, spacing: 8) {
                Label(text("SHA-256 校验通过", "SHA-256 verified") + " (\(release.displayVersion))", systemImage: "checkmark.seal.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.green)
                Text(text("未公证的开源预览包若首次被系统拦截，可右键应用选择「打开」。",
                          "If macOS blocks an unnotarized open-source preview build on first launch, Control-click the app and choose Open."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button(canReplaceInPlace ? text("替换并重启", "Install and Relaunch") : text("在访达中显示", "Reveal in Finder")) {
                        updater.installStagedUpdate(requestQuit: onRequestQuitForUpdate)
                    }
                    .buttonStyle(.borderedProminent)
                    githubButton(for: release)
                }
            }
        case .failed(let message):
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Text(text("检查更新失败", "Update check failed"))
                            .font(.body.weight(.semibold))
                    }
                    Text(L(message))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button(text("重试", "Retry")) {
                    Task { await updater.checkForUpdates(manual: true) }
                }
            }
        }
    }

    private func copyDiagnosticVersionInfo() {
        let diagnostic = Self.diagnosticVersionString(version: releaseVersionString, build: buildNumberString)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(diagnostic, forType: .string)
        copyFeedbackTask?.cancel()
        if reduceMotion {
            copiedVersionInfo = true
        } else {
            withAnimation(Design.Animation.snappy) { copiedVersionInfo = true }
        }
        copyFeedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1600))
            guard !Task.isCancelled else { return }
            if reduceMotion {
                copiedVersionInfo = false
            } else {
                withAnimation(Design.Animation.snappy) { copiedVersionInfo = false }
            }
        }
    }

    private var checkUpdatesButton: some View {
        Button(text("检查更新", "Check for Updates")) {
            Task { await updater.checkForUpdates(manual: true) }
        }
        .help(text("仅从 GitHub Releases (api.github.com) 只读查询版本信息与校验文件，不上传任何本机数据。",
                   "Queries GitHub Releases (api.github.com) read-only for version metadata and checksums. No local data is uploaded."))
    }
    private func githubButton(for release: UpdateRelease) -> some View {
        Button(text("在 GitHub 查看", "View on GitHub")) { updater.openReleasePage(release) }
    }
    private var releaseVersionString: String {
        Bundle.main.trayletReleaseVersion ?? text("开发版", "Development")
    }
    private var diagnosticIssuesURL: URL {
        var components = URLComponents(url: Self.issuesURL.appendingPathComponent("new"), resolvingAgainstBaseURL: false)
        let diagnostic = Self.diagnosticVersionString(version: releaseVersionString, build: buildNumberString)
        components?.queryItems = [URLQueryItem(name: "body", value: "\n\n---\n\(diagnostic)")]
        return components?.url ?? Self.issuesURL
    }
    private var buildNumberString: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
    }
    private var version: String {
        "\(releaseVersionString) (\(text("构建", "build")) \(buildNumberString))"
    }
}

private struct SettingsSidebarRow: View {
    let section: SettingsSection
    let title: String
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: section.symbol)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 20, height: 20)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.body.weight(selected ? .semibold : .regular))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(Color.primary)
            .background(
                selected ? Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.085)
                         : (hovering ? Color.primary.opacity(0.045) : Color.clear),
                in: RoundedRectangle(cornerRadius: Design.Radius.control)
            )
            .overlay {
                if selected && contrast == .increased {
                    RoundedRectangle(cornerRadius: Design.Radius.control)
                        .strokeBorder(Color.primary.opacity(0.65), lineWidth: 1)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: Design.Radius.control))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ShortcutRecorderButton: View {
    let title: String
    let chordDisplay: String?
    let recording: Bool
    let promptText: String
    let emptyText: String
    let helpText: String
    let accessibilitySuffix: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(recording ? promptText : chordDisplay ?? emptyText)
                .monospaced()
                .foregroundStyle(recording ? Color.accentColor : (chordDisplay == nil ? .secondary : .primary))
                .frame(minWidth: 102).padding(.horizontal, 10).frame(height: 26)
                .background(
                    recording ? Color.accentColor.opacity(0.12)
                              : Color(nsColor: hovering ? .tertiarySystemFill : .quaternarySystemFill),
                    in: RoundedRectangle(cornerRadius: Design.Radius.control)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Design.Radius.control)
                        .stroke(recording ? Color.accentColor : Color(nsColor: .separatorColor).opacity(hovering ? 0.55 : 0.35), lineWidth: recording ? 2 : 0.5)
                )
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
                .help(helpText)
                .accessibilityLabel(title + accessibilitySuffix)
    }
}

private struct ShortcutSettingsRow: View {
    let title: String
    let chordDisplay: String?
    let recording: Bool
    let promptText: String
    let emptyText: String
    let helpText: String
    let clearHelpText: String
    let accessibilitySuffix: String
    let onBegin: () -> Void
    let onClear: () -> Void
    @State private var hovering = false

    var body: some View {
        let showClear = chordDisplay != nil && (hovering || recording)
        LabeledContent(title) {
            HStack(spacing: 6) {
                ShortcutRecorderButton(
                    title: title,
                    chordDisplay: chordDisplay,
                    recording: recording,
                    promptText: promptText,
                    emptyText: emptyText,
                    helpText: helpText,
                    accessibilitySuffix: accessibilitySuffix,
                    action: onBegin
                )
                Button(action: onClear) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.borderless)
                .help(clearHelpText)
                .accessibilityLabel(clearHelpText)
                .disabled(!showClear)
                .opacity(showClear ? 1 : 0)
            }
        }
        .onHover { hovering = $0 }
    }
}

private struct AboutGroupedCard<Content: View>: View {
    @ViewBuilder var content: () -> Content
    @ObservedObject private var appearance = AppearanceState.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private var usesGlass: Bool { appearance.glassActive && !reduceTransparency && contrast != .increased }

    var body: some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                usesGlass
                    ? Color.primary.opacity(colorScheme == .dark ? 0.05 : 0.028)
                    : Design.SolidSurface.capsuleFill(for: colorScheme),
                in: RoundedRectangle(cornerRadius: Design.Radius.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Design.Radius.card)
                    .strokeBorder(
                        usesGlass
                            ? Color(nsColor: .separatorColor).opacity(contrast == .increased ? 0.85 : 0.35)
                            : Design.SolidSurface.capsuleStroke(for: colorScheme, highContrast: contrast == .increased),
                        lineWidth: contrast == .increased ? 1 : 0.75
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: Design.Radius.card))
    }
}

private struct VersionCopyPill: View {
    let label: String
    let copied: Bool
    let copiedText: String
    let helpText: String
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let tint: Color = copied ? .green : .accentColor
        Button(action: action) {
            HStack(spacing: 5) {
                if copied {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                }
                Text(copied ? copiedText : label)
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                if !copied {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10, weight: .medium))
                }
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 10)
            .frame(height: 22)
            .background(tint.opacity(hovering ? 0.16 : 0.11), in: Capsule())
            .overlay {
                if contrast == .increased {
                    Capsule().strokeBorder(tint.opacity(0.65), lineWidth: 1)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(helpText)
        .accessibilityLabel(copied ? copiedText : label)
    }
}

private struct AboutActionRow: View {
    let title: String
    let trailingDetail: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .foregroundStyle(.primary)
                Spacer()
                HStack(spacing: 5) {
                    Text(trailingDetail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hovering ? Color.primary.opacity(0.035) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
