import AppKit
import ClipForgeCore
import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case hotKeys
    case translation

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "通用"
        case .hotKeys: return "快捷键"
        case .translation: return "翻译"
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .hotKeys: return "command"
        case .translation: return "globe"
        }
    }
}

struct SettingsFeedback: Equatable {
    let message: String
    let isError: Bool
}

@MainActor
final class SettingsViewModel: ObservableObject {
    weak var regionPicker: NSView?
    weak var providerPicker: NSView?
    var onGuidedTranslationSaved: (() -> Void)?
    @Published var selectedTab: SettingsTab = .general {
        didSet { if selectedTab != .translation { onGuidedTranslationSaved = nil } }
    }

    // General
    @Published var defaultSaveDirectoryPath: String?
    @Published var generalStatus: SettingsFeedback?

    // HotKeys
    @Published var regionHotKey = HotKeyPreferences.defaults.region
    @Published var displayHotKey = HotKeyPreferences.defaults.display
    @Published var windowHotKey = HotKeyPreferences.defaults.window
    @Published var longCaptureHotKey = HotKeyPreferences.defaults.longCapture
    @Published var hotKeyStatus: SettingsFeedback?

    // Translation
    @Published var translationProvider: TranslationProviderKind = .apple {
        didSet { if oldValue != translationProvider { serviceChanged() } }
    }
    @Published var sourceLanguage: TranslationLanguage = .auto {
        didSet { if oldValue != sourceLanguage { invalidateTest() } }
    }
    @Published var targetLanguage: TranslationLanguage = .en {
        didSet { if oldValue != targetLanguage { invalidateTest() } }
    }
    @Published var openAIBaseURL: String = TranslationSettings.defaultOpenAIBaseURL {
        didSet { if oldValue != openAIBaseURL { serviceChanged() } }
    }
    @Published var openAIModel: String = TranslationSettings.defaultOpenAIModel {
        didSet { if oldValue != openAIModel { invalidateTest() } }
    }
    @Published var deepLEndpointMode: DeepLEndpointMode = .auto {
        didSet { if oldValue != deepLEndpointMode { invalidateTest() } }
    }

    private struct KeyDraft {
        let original: String?
        var text: String

        var value: String? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    @Published private var drafts: [TranslationKeyAccount: KeyDraft] = [:]
    @Published private(set) var keyReadError: String?
    private(set) var currentAccount: TranslationKeyAccount?
    @Published var showAPIKeyPlaintext = false
    @Published var translationStatus: SettingsFeedback?
    @Published var isTestingTranslation = false

    private let hotKeyManager: GlobalHotKeyManager
    private let onTranslationSettingsChanged: (() -> Void)?
    private let keyStore: any TranslationKeyStore
    private let translationDefaults: UserDefaults
    private let httpClient: any TranslationHTTPClient
    private var isReloading = false
    private(set) var testTask: Task<Void, Never>?

    init(
        hotKeyManager: GlobalHotKeyManager,
        keyStore: any TranslationKeyStore = KeychainStore(),
        translationDefaults: UserDefaults = .standard,
        httpClient: any TranslationHTTPClient = URLSessionTranslationHTTPClient(),
        onTranslationSettingsChanged: (() -> Void)? = nil
    ) {
        self.hotKeyManager = hotKeyManager
        self.keyStore = keyStore
        self.translationDefaults = translationDefaults
        self.httpClient = httpClient
        self.onTranslationSettingsChanged = onTranslationSettingsChanged
        reloadAll()
    }

    func reloadAll() {
        let general = GeneralSettings.load()
        defaultSaveDirectoryPath = general.defaultSaveDirectoryPath
        generalStatus = nil

        let hotKeys = hotKeyManager.preferences
        regionHotKey = hotKeys.region
        displayHotKey = hotKeys.display
        windowHotKey = hotKeys.window
        longCaptureHotKey = hotKeys.longCapture
        let conflicts = hotKeyManager.unavailable.map { hotKeys.option(for: $0).displayName }
        hotKeyStatus = conflicts.isEmpty ? nil : SettingsFeedback(
            message: "快捷键不可用，请更换组合：\(conflicts.joined(separator: "、"))", isError: true
        )

        isReloading = true
        drafts.removeAll()
        let translation = TranslationSettings.load(from: translationDefaults)
        translationProvider = translation.provider
        sourceLanguage = translation.sourceLanguage
        targetLanguage = translation.targetLanguage
        openAIBaseURL = translation.openAIBaseURL
        openAIModel = translation.openAIModel
        deepLEndpointMode = translation.deepLEndpointMode
        isReloading = false
        serviceChanged()
    }

    // MARK: - General

    var displaySaveDirectory: String {
        guard let path = defaultSaveDirectoryPath, path.isEmpty == false else {
            return "未指定（沿用系统上次保存位置）"
        }
        return (path as NSString).abbreviatingWithTildeInPath
    }

    var isSaveDirectoryMissing: Bool {
        guard let path = defaultSaveDirectoryPath, path.isEmpty == false else {
            return false
        }
        var isDirectory: ObjCBool = false
        return !(FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue)
    }

    func chooseSaveDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择截屏默认保存文件夹"
        panel.prompt = "选择"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let existingURL = GeneralSettings(defaultSaveDirectoryPath: defaultSaveDirectoryPath).resolvedSaveDirectoryURL() {
            panel.directoryURL = existingURL
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }

        defaultSaveDirectoryPath = url.path
        if GeneralSettings(defaultSaveDirectoryPath: url.path).save() {
            generalStatus = SettingsFeedback(message: "已更新默认保存位置。", isError: false)
        } else {
            generalStatus = SettingsFeedback(message: "保存设置失败。", isError: true)
        }
    }

    func resetSaveDirectory() {
        defaultSaveDirectoryPath = nil
        if GeneralSettings(defaultSaveDirectoryPath: nil).save() {
            generalStatus = SettingsFeedback(message: "已恢复为系统默认保存位置。", isError: false)
        } else {
            generalStatus = SettingsFeedback(message: "保存设置失败。", isError: true)
        }
    }

    // MARK: - HotKeys

    var currentHotKeys: HotKeyPreferences {
        HotKeyPreferences(
            region: regionHotKey,
            display: displayHotKey,
            window: windowHotKey,
            longCapture: longCaptureHotKey
        )
    }

    func saveHotKeys() {
        let preferences = currentHotKeys
        guard !preferences.hasDuplicates else {
            hotKeyStatus = SettingsFeedback(message: "每个功能必须使用不同的快捷键。", isError: true)
            return
        }
        guard hotKeyManager.apply(preferences) else {
            hotKeyStatus = SettingsFeedback(message: "快捷键注册失败，可能与系统或其他应用冲突，原配置已保留。", isError: true)
            return
        }
        guard preferences.save() else {
            hotKeyStatus = SettingsFeedback(message: "快捷键已生效，但写入配置失败。", isError: true)
            return
        }
        hotKeyStatus = SettingsFeedback(message: "快捷键已保存并生效。", isError: false)
    }

    func resetHotKeysToDefaults() {
        let defaults = HotKeyPreferences.defaults
        regionHotKey = defaults.region
        displayHotKey = defaults.display
        windowHotKey = defaults.window
        longCaptureHotKey = defaults.longCapture
        saveHotKeys()
    }

    // MARK: - Translation

    private func invalidateTest() {
        testTask?.cancel()
        testTask = nil
        isTestingTranslation = false
        translationStatus = nil
    }

    func serviceChanged() {
        guard !isReloading else { return }
        invalidateTest()
        showAPIKeyPlaintext = false
        currentAccount = nil
        keyReadError = nil
        do {
            guard let account = try TranslationKeyAccount(settings: currentTranslationSettingsSnapshot()) else { return }
            if drafts[account] == nil {
                let saved = try keyStore.loadAPIKey(for: account)
                drafts[account] = KeyDraft(original: saved, text: saved ?? "")
            }
            currentAccount = account
        } catch {
            keyReadError = error.localizedDescription
        }
    }

    var currentAPIKeyBinding: Binding<String> {
        // SwiftUI can finish editing the old field after the address changed.
        // Bind each field to the account it was created for, never the next one.
        guard let account = currentAccount else { return .constant("") }
        return Binding(
            get: { [weak self] in
                guard let self, self.currentAccount == account else { return "" }
                return self.drafts[account]?.text ?? ""
            },
            set: { [weak self] newValue in
                guard let self, self.currentAccount == account, self.drafts[account]?.text != newValue else { return }
                self.invalidateTest()
                self.drafts[account]?.text = newValue
            }
        )
    }

    func applyOpenAIPreset(baseURL: String, model: String) {
        openAIBaseURL = baseURL
        openAIModel = model
        translationStatus = nil
    }

    func currentTranslationSettingsSnapshot() -> TranslationSettings {
        TranslationSettings(
            provider: translationProvider,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            openAIBaseURL: openAIBaseURL,
            openAIModel: openAIModel,
            deepLEndpointMode: deepLEndpointMode
        ).sanitized()
    }

    func saveTranslationSettings() {
        invalidateTest()
        let snapshot = currentTranslationSettingsSnapshot()
        do {
            _ = try currentKey(for: snapshot)
            try snapshot.save(to: translationDefaults) { try persistKeyEdits() }
        } catch {
            translationStatus = SettingsFeedback(message: error.localizedDescription, isError: true)
            return
        }

        openAIBaseURL = snapshot.openAIBaseURL
        openAIModel = snapshot.openAIModel
        translationStatus = SettingsFeedback(message: "翻译设置已保存并立即生效。", isError: false)
        onTranslationSettingsChanged?()
        let completion = onGuidedTranslationSaved
        onGuidedTranslationSaved = nil
        completion?()
    }

    private func currentKey(for settings: TranslationSettings) throws -> String {
        guard let account = try TranslationKeyAccount(settings: settings) else { return "" }
        guard currentAccount == account, let draft = drafts[account] else {
            throw TranslationError.failed(keyReadError ?? "请重新读取当前服务的 API Key。")
        }
        return draft.value ?? ""
    }

    private func persistKeyEdits() throws {
        let changes = drafts.filter { _, draft in
            draft.text != (draft.original ?? "") && draft.value != draft.original
        }
        var applied: [(TranslationKeyAccount, KeyDraft)] = []
        do {
            for (account, draft) in changes {
                try keyStore.saveAPIKey(draft.value, for: account)
                applied.append((account, draft))
            }
        } catch {
            var rollbackFailed = false
            for (account, draft) in applied.reversed() {
                do { try keyStore.saveAPIKey(draft.original, for: account) }
                catch { rollbackFailed = true }
            }
            if rollbackFailed {
                reloadAll()
                throw TranslationError.failed("翻译设置未保存，部分密钥未能恢复。请检查钥匙串中的密钥。")
            }
            throw error
        }
        for (account, draft) in applied {
            drafts[account] = KeyDraft(original: draft.value, text: draft.value ?? "")
        }
    }

    func testTranslation() {
        invalidateTest()
        let snapshot = currentTranslationSettingsSnapshot()
        let key: String
        do { key = try currentKey(for: snapshot) }
        catch {
            translationStatus = SettingsFeedback(message: error.localizedDescription, isError: true)
            return
        }
        let sampleText = (snapshot.targetLanguage == .zhHans || snapshot.targetLanguage == .zhHant)
            ? "Hello, Luma screenshot tool."
            : "你好，Luma 截屏工具。"
        let request = TranslationRequest(
            sourceText: sampleText,
            sourceLanguage: snapshot.sourceLanguage.requestIdentifier,
            targetLanguage: snapshot.targetLanguage.rawValue
        )

        isTestingTranslation = true
        translationStatus = SettingsFeedback(message: "正在测试 \(snapshot.provider.shortName) 连接…", isError: false)

        let service = ConfiguredTranslationService(
            overrideConfiguration: .init(settings: snapshot, apiKey: key),
            httpClient: httpClient,
            keyStore: keyStore
        )

        testTask = Task { @MainActor [weak self] in
            defer {
                if !Task.isCancelled { self?.isTestingTranslation = false }
            }
            do {
                let result = try await service.translate(request)
                try Task.checkCancellation()
                self?.translationStatus = SettingsFeedback(
                    message: "测试成功：\(result.translatedText)",
                    isError: false
                )
            } catch {
                guard !Task.isCancelled else { return }
                self?.translationStatus = SettingsFeedback(
                    message: "测试失败：\(error.localizedDescription)",
                    isError: true
                )
            }
        }
    }
}

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    let viewModel: SettingsViewModel
    private(set) var window: NSWindow?
    private weak var loweredPreview: NSWindow?

    convenience init(
        hotKeyManager: GlobalHotKeyManager,
        onTranslationSettingsChanged: (() -> Void)? = nil
    ) {
        self.init(viewModel: SettingsViewModel(
            hotKeyManager: hotKeyManager,
            onTranslationSettingsChanged: onTranslationSettingsChanged
        ))
    }

    init(viewModel: SettingsViewModel) {
        self.viewModel = viewModel
        super.init()
    }

    func show(tab: SettingsTab? = nil, above preview: NSWindow? = nil) {
        let window = prepareWindow(tab: tab, above: preview)
        window.makeKeyAndOrderFront(nil)
        window.layoutIfNeeded()
        NSApp.activate(ignoringOtherApps: true)
    }

    func prepareWindow(tab: SettingsTab?, above preview: NSWindow?) -> NSWindow {
        // An unsuccessful guide step must leave the editable shortcut selection intact.
        if window?.isVisible != true { viewModel.reloadAll() }
        if let tab {
            viewModel.selectedTab = tab
        }
        let window = makeWindowIfNeeded()
        if let preview, preview.level == .floating {
            loweredPreview = preview
            preview.level = .normal
        }
        return window
    }

    func windowWillClose(_ notification: Notification) {
        viewModel.onGuidedTranslationSaved = nil
        loweredPreview?.level = .floating
        loweredPreview = nil
    }

    private func makeWindowIfNeeded() -> NSWindow {
        if let window { return window }

        let initialSize = CGSize(width: 580, height: 520)
        let rect = CGRect(origin: .zero, size: initialSize)
        let hostingView = NSHostingView(rootView: SettingsRootView(viewModel: viewModel))
        hostingView.sizingOptions = []
        hostingView.autoresizingMask = [.width, .height]
        hostingView.frame = rect

        let window = SettingsClosableWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Luma 设置"
        window.delegate = self
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isReleasedWhenClosed = false

        if #available(macOS 26.0, *) {
            let glassView = NSGlassEffectView(frame: rect)
            glassView.style = .regular
            glassView.autoresizingMask = [.width, .height]
            glassView.contentView = hostingView
            window.contentView = glassView
        } else {
            let effectView = NSVisualEffectView(frame: rect)
            effectView.material = .hudWindow
            effectView.blendingMode = .behindWindow
            effectView.state = .active
            effectView.autoresizingMask = [.width, .height]
            effectView.addSubview(hostingView)
            window.contentView = effectView
        }

        window.setContentSize(initialSize)
        window.center()
        self.window = window
        return window
    }
}

private final class SettingsClosableWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags == .command, (event.charactersIgnoringModifiers?.lowercased() == "w" || event.keyCode == 13) {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private struct SettingsRootView: View {
    @ObservedObject var viewModel: SettingsViewModel
    @Namespace private var tabNamespace
    @State private var isMovingForward = true
    @State private var hoveredTab: SettingsTab?

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            ZStack {
                tabContent(for: viewModel.selectedTab)
                    .id(viewModel.selectedTab)
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: isMovingForward ? .trailing : .leading)
                                .combined(with: .opacity),
                            removal: .move(edge: isMovingForward ? .leading : .trailing)
                                .combined(with: .opacity)
                        )
                    )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: .top)
        .background(Color.clear)
    }

    @ViewBuilder
    private func tabContent(for tab: SettingsTab) -> some View {
        switch tab {
        case .general:
            GeneralSettingsTabView(viewModel: viewModel)
        case .hotKeys:
            HotKeySettingsTabView(viewModel: viewModel)
        case .translation:
            TranslationSettingsTabView(viewModel: viewModel)
        }
    }

    private func selectTab(_ target: SettingsTab) {
        guard target != viewModel.selectedTab else { return }
        let tabs = SettingsTab.allCases
        let currentIndex = tabs.firstIndex(of: viewModel.selectedTab) ?? 0
        let targetIndex = tabs.firstIndex(of: target) ?? 0
        isMovingForward = targetIndex >= currentIndex
        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
            viewModel.selectedTab = target
        }
    }

    private var headerBar: some View {
        ZStack {
            HStack {
                Spacer()
                Text("Luma")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)

            glassTabPicker
        }
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private var glassTabPicker: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 4) {
                HStack(spacing: 2) {
                    ForEach(SettingsTab.allCases) { tab in
                        let isSelected = viewModel.selectedTab == tab
                        let isHovered = hoveredTab == tab && !isSelected
                        Button {
                            selectTab(tab)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: tab.systemImage)
                                    .font(.system(size: 12, weight: .medium))
                                Text(tab.title)
                                    .font(.system(size: 12.5, weight: .medium))
                            }
                            .foregroundStyle(isSelected ? Color.primary : (isHovered ? Color.primary.opacity(0.88) : Color.secondary))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .contentShape(Capsule())
                            .background {
                                if isSelected {
                                    Capsule()
                                        .fill(Color.primary.opacity(0.001))
                                        .glassEffect(.regular.interactive(), in: .capsule)
                                        .glassEffectID("activeTab", in: tabNamespace)
                                        .matchedGeometryEffect(id: "activeTab", in: tabNamespace)
                                } else if isHovered {
                                    Capsule()
                                        .fill(Color.primary.opacity(0.06))
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering in
                            withAnimation(.easeOut(duration: 0.14)) {
                                hoveredTab = hovering ? tab : (hoveredTab == tab ? nil : hoveredTab)
                            }
                        }
                    }
                }
                .padding(3)
                .glassEffect(.regular, in: .capsule)
            }
        } else {
            HStack(spacing: 4) {
                ForEach(SettingsTab.allCases) { tab in
                    let isSelected = viewModel.selectedTab == tab
                    Button {
                        selectTab(tab)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: tab.systemImage)
                                .font(.system(size: 12, weight: .medium))
                            Text(tab.title)
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(Color.primary.opacity(0.14))
                                    .matchedGeometryEffect(id: "activeTab", in: tabNamespace)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(Capsule().fill(Color.primary.opacity(0.06)))
        }
    }
}

struct SettingsGlassActionBar<Actions: View>: View {
    let status: SettingsFeedback?
    let isBusy: Bool
    @ViewBuilder let actions: () -> Actions

    init(status: SettingsFeedback?, isBusy: Bool = false, @ViewBuilder actions: @escaping () -> Actions) {
        self.status = status
        self.isBusy = isBusy
        self.actions = actions
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            if isBusy || status != nil {
                statusBadge
            }
            Spacer(minLength: 8)
            actionButtons
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 18)
        .modifier(SettingsActionBarChromeModifier())
    }

    @ViewBuilder
    private var statusBadge: some View {
        let badge = HStack(spacing: 6) {
            if isBusy {
                ProgressView()
                    .controlSize(.small)
            } else if let status {
                Image(systemName: status.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(status.isError ? .red : .green)
            }
            if let status {
                Text(status.message)
                    .font(.callout)
                    .foregroundStyle(status.isError ? .red : .primary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)

        if #available(macOS 26.0, *) {
            badge.glassEffect(.regular, in: .capsule)
        } else {
            badge
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    actions()
                }
            }
        } else {
            HStack(spacing: 8) {
                actions()
            }
        }
    }
}

private struct SettingsActionBarChromeModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
        } else {
            content
                .background(.bar)
                .overlay(alignment: .top) { Divider() }
        }
    }
}

struct SettingsGlassButtonModifier: ViewModifier {
    let prominent: Bool

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            if prominent {
                content.buttonStyle(.glassProminent)
            } else {
                content.buttonStyle(.glass)
            }
        } else {
            if prominent {
                content.buttonStyle(.borderedProminent)
            } else {
                content.buttonStyle(.bordered)
            }
        }
    }
}

private struct GeneralSettingsTabView: View {
    @ObservedObject var viewModel: SettingsViewModel

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("默认保存位置")
                        .font(.headline)
                    HStack(spacing: 8) {
                        Image(systemName: "folder")
                            .foregroundStyle(.secondary)
                        Text(viewModel.displaySaveDirectory)
                            .font(.callout)
                            .foregroundStyle(viewModel.isSaveDirectoryMissing ? .orange : .primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )

                    if viewModel.isSaveDirectoryMissing {
                        Label("该目录当前不存在，保存截图时将自动回退到系统默认位置。", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    HStack(spacing: 10) {
                        Button("选择文件夹…") {
                            viewModel.chooseSaveDirectory()
                        }
                        .modifier(SettingsGlassButtonModifier(prominent: false))
                        if viewModel.defaultSaveDirectoryPath != nil {
                            Button("恢复默认") {
                                viewModel.resetSaveDirectory()
                            }
                            .modifier(SettingsGlassButtonModifier(prominent: false))
                        }
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("截屏保存")
            } footer: {
                Text("点击保存截图（⌘S）时，保存面板会自动定位到这里。")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom) {
            if viewModel.generalStatus != nil {
                SettingsGlassActionBar(status: viewModel.generalStatus) {
                    EmptyView()
                }
            }
        }
    }
}

private struct TranslationSettingsTabView: View {
    @ObservedObject var viewModel: SettingsViewModel

    var body: some View {
        Form {
            Section("翻译服务") {
                Picker("当前服务", selection: $viewModel.translationProvider) {
                    ForEach(TranslationProviderKind.allCases) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .background(SpotlightAnchor { viewModel.providerPicker = $0 })

                switch viewModel.translationProvider {
                case .apple:
                    appleProviderDetails
                case .openAICompatible:
                    openAIProviderDetails
                case .deepL:
                    deepLProviderDetails
                case .googleTranslate:
                    googleProviderDetails
                }
            }

            Section("默认语言") {
                Picker("源语言", selection: $viewModel.sourceLanguage) {
                    ForEach(TranslationLanguage.sourceLanguages) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
                Picker("目标语言", selection: $viewModel.targetLanguage) {
                    ForEach(TranslationLanguage.targetLanguages) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom) {
            SettingsGlassActionBar(
                status: viewModel.translationStatus,
                isBusy: viewModel.isTestingTranslation
            ) {
                Button("测试翻译") {
                    viewModel.testTranslation()
                }
                .modifier(SettingsGlassButtonModifier(prominent: false))
                .disabled(viewModel.isTestingTranslation)

                Button("保存") {
                    viewModel.saveTranslationSettings()
                }
                .modifier(SettingsGlassButtonModifier(prominent: true))
            }
        }
    }

    private var appleProviderDetails: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: ConfiguredTranslationService.isAppleTranslationAvailable ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(ConfiguredTranslationService.isAppleTranslationAvailable ? .green : .orange)
                Text(
                    ConfiguredTranslationService.isAppleTranslationAvailable
                        ? "当前系统支持 Apple 离线翻译（无需 API Key）。"
                        : "当前系统版本低于 macOS 26，请选择上方的第三方翻译服务。"
                )
                .font(.callout)
            }
            Text("系统翻译需要在「系统设置 → 通用 → 语言与地区 → 翻译语言」中提前下载对应语言包。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private var openAIProviderDetails: some View {
        Group {
            TextField("Base URL", text: $viewModel.openAIBaseURL, prompt: Text("https://api.openai.com/v1"))
                .textFieldStyle(.roundedBorder)

            HStack(spacing: 6) {
                Text("快捷预设")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                presetButton("OpenAI", baseURL: "https://api.openai.com/v1", model: "gpt-4o-mini")
                presetButton("DeepSeek", baseURL: "https://api.deepseek.com/v1", model: "deepseek-chat")
                presetButton("OpenRouter", baseURL: "https://openrouter.ai/api/v1", model: "openai/gpt-4o-mini")
                presetButton("本地 Ollama", baseURL: "http://127.0.0.1:11434/v1", model: "qwen2.5:7b")
            }

            TextField("模型名称", text: $viewModel.openAIModel, prompt: Text("gpt-4o-mini"))
                .textFieldStyle(.roundedBorder)

            apiKeyRow(placeholder: "sk-...（本机地址可留空）")
        }
    }

    private var deepLProviderDetails: some View {
        Group {
            apiKeyRow(placeholder: "DeepL Auth Key")
            Picker("接口模式", selection: $viewModel.deepLEndpointMode) {
                ForEach(DeepLEndpointMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
        }
    }

    private var googleProviderDetails: some View {
        Group {
            apiKeyRow(placeholder: "Google Cloud Translation API Key")
            Text("调用 Google Cloud Translation API v2，请确认项目已启用 Cloud Translation API。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func apiKeyRow(placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if viewModel.showAPIKeyPlaintext {
                    TextField("API Key", text: viewModel.currentAPIKeyBinding, prompt: Text(placeholder))
                        .textFieldStyle(.roundedBorder)
                } else {
                    SecureField("API Key", text: viewModel.currentAPIKeyBinding, prompt: Text(placeholder))
                        .textFieldStyle(.roundedBorder)
                }
                Button {
                    viewModel.showAPIKeyPlaintext.toggle()
                } label: {
                    Image(systemName: viewModel.showAPIKeyPlaintext ? "eye.slash" : "eye")
                }
                .buttonStyle(.borderless)
                .help(viewModel.showAPIKeyPlaintext ? "隐藏密钥" : "显示密钥")
            }
            .id(viewModel.currentAccount)
            .disabled(viewModel.currentAccount == nil)
            if let error = viewModel.keyReadError {
                HStack {
                    Text(error).foregroundStyle(.red)
                    Button("重试") { viewModel.serviceChanged() }
                }
                .font(.caption)
            } else {
                Text(viewModel.translationProvider == .openAICompatible
                    ? "密钥按协议、主机和端口分别保存。旧版密钥需在确认地址后重新输入。"
                    : "密钥按服务商独立加密存储在 macOS 钥匙串中。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func presetButton(_ title: String, baseURL: String, model: String) -> some View {
        Button(title) {
            viewModel.applyOpenAIPreset(baseURL: baseURL, model: model)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }
}
