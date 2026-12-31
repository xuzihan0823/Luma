import AppKit
import LumaCore
import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case hotKeys
    case recording
    case translation

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return L10n.text("通用")
        case .hotKeys: return L10n.text("快捷键")
        case .recording: return L10n.text("录制")
        case .translation: return L10n.text("翻译")
        }
    }

    var guideTarget: GuideFeature.Target {
        switch self {
        case .general: .general
        case .hotKeys: .hotKeys
        case .recording: .recording
        case .translation: .translation
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .hotKeys: return "command"
        case .recording: return "record.circle"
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
    let guide = FeatureGuide(.settings)
    weak var regionPicker: NSView?
    weak var providerPicker: NSView?
    var onGuidedTranslationSaved: (() -> Void)?
    @Published var selectedTab: SettingsTab = .general {
        didSet {
            if selectedTab != .hotKeys { cancelHotKeyRecording() }
            if selectedTab != .translation {
                onGuidedTranslationSaved = nil
                cancelTranslationWork()
            }
        }
    }

    // General
    let historyRetention: HistoryRetention
    let recordingSettings: RecordingSettings
    let clipboardSettings: ClipboardSettings
    @Published var defaultSaveDirectoryPath: String?
    @Published var generalStatus: SettingsFeedback?
    @Published private(set) var interfaceLanguage: InterfaceLanguage
    private let languageDefaults: UserDefaults
    var onInterfaceLanguageChanged: (() -> Void)?

    // HotKeys
    @Published private(set) var currentHotKeys = HotKeyPreferences.defaults
    @Published private(set) var recordingCommand: GlobalHotKeyCommand?
    @Published private(set) var recordingHint = ""
    private var recordedKeyCode: UInt16?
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
    @Published private var modelLists: [String: OpenAIModelList] = [:]
    @Published private(set) var discoveredModels: [String] = []
    @Published private(set) var discoveryError: String?
    @Published private(set) var discoveryTask: Task<Void, Never>?
    @Published private(set) var testingModel: String?
    @Published private(set) var modelResults: [String: SettingsFeedback] = [:]

    private var modelListKey: String? {
        try? OpenAICompatibleTranslationService.modelListKey(for: openAIBaseURL)
    }

    private(set) var models: OpenAIModelList {
        get { modelListKey.flatMap { modelLists[$0] } ?? OpenAIModelList() }
        set {
            guard let key = modelListKey else { return }
            modelLists[key] = newValue.ids.isEmpty ? nil : newValue
        }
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
        historyRetention: HistoryRetention = HistoryRetention(),
        recordingSettings: RecordingSettings = RecordingSettings(),
        clipboardSettings: ClipboardSettings = ClipboardSettings(),
        keyStore: any TranslationKeyStore = KeychainStore(),
        languageDefaults: UserDefaults = .standard,
        translationDefaults: UserDefaults = .standard,
        httpClient: any TranslationHTTPClient = URLSessionTranslationHTTPClient(),
        onTranslationSettingsChanged: (() -> Void)? = nil
    ) {
        self.hotKeyManager = hotKeyManager
        self.historyRetention = historyRetention
        self.recordingSettings = recordingSettings
        self.clipboardSettings = clipboardSettings
        self.keyStore = keyStore
        self.languageDefaults = languageDefaults
        self.interfaceLanguage = InterfaceLanguage.load(from: languageDefaults)
        self.translationDefaults = translationDefaults
        self.httpClient = httpClient
        self.onTranslationSettingsChanged = onTranslationSettingsChanged
        reloadAll()
    }

    func reloadAll() {
        let general = GeneralSettings.load()
        defaultSaveDirectoryPath = general.defaultSaveDirectoryPath
        generalStatus = nil

        cancelHotKeyRecording()
        let hotKeys = hotKeyManager.preferences
        currentHotKeys = hotKeys
        let conflicts = hotKeyManager.unavailable.map { hotKeys.option(for: $0).displayName }
        hotKeyStatus = conflicts.isEmpty ? nil : SettingsFeedback(
            message: L10n.text("快捷键不可用，请更换组合：\(conflicts.joined(separator: L10n.text("、")))"), isError: true
        )

        isReloading = true
        drafts.removeAll()
        let translation = TranslationSettings.load(from: translationDefaults)
        translationProvider = translation.provider
        sourceLanguage = translation.sourceLanguage
        targetLanguage = translation.targetLanguage
        openAIBaseURL = translation.openAIBaseURL
        modelLists = translation.modelLists ?? [:]
        models.add(translation.openAIModel)
        models.select(translation.openAIModel)
        deepLEndpointMode = translation.deepLEndpointMode
        isReloading = false
        serviceChanged()
    }

    // MARK: - General

    func selectInterfaceLanguage(_ language: InterfaceLanguage) {
        guard interfaceLanguage != language else { return }
        language.save(to: languageDefaults)
        L10n.use(language)
        interfaceLanguage = language
        generalStatus = nil
        guide.dismiss()
        onInterfaceLanguageChanged?()
    }

    var displaySaveDirectory: String {
        guard let path = defaultSaveDirectoryPath, path.isEmpty == false else {
            return L10n.text("未指定（沿用系统上次保存位置）")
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
        panel.title = L10n.text("选择截屏默认保存文件夹")
        panel.prompt = L10n.text("选择")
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
            generalStatus = SettingsFeedback(message: L10n.text("已更新默认保存位置。"), isError: false)
        } else {
            generalStatus = SettingsFeedback(message: L10n.text("保存设置失败。"), isError: true)
        }
    }

    func resetSaveDirectory() {
        defaultSaveDirectoryPath = nil
        if GeneralSettings(defaultSaveDirectoryPath: nil).save() {
            generalStatus = SettingsFeedback(message: L10n.text("已恢复为系统默认保存位置。"), isError: false)
        } else {
            generalStatus = SettingsFeedback(message: L10n.text("保存设置失败。"), isError: true)
        }
    }

    // MARK: - Recording

    var displayRecordingFolder: String {
        (recordingSettings.folder.path as NSString).abbreviatingWithTildeInPath
    }

    func chooseRecordingFolder() {
        let panel = NSOpenPanel()
        panel.title = L10n.text("选择录制保存文件夹")
        panel.prompt = L10n.text("选择")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: recordingSettings.folder.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            panel.directoryURL = recordingSettings.folder
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        recordingSettings.folder = url
    }

    func resetRecordingFolder() {
        recordingSettings.resetFolder()
    }

    // MARK: - HotKeys

    func beginHotKeyRecording(_ command: GlobalHotKeyCommand) {
        guard selectedTab == .hotKeys, currentHotKeys.isEnabled(command) else { return }
        recordingCommand = command
        recordingHint = L10n.text("请按组合键…")
        hotKeyManager.onRecordedHotKey = { [weak self] option in
            self?.setHotKey(option, for: command)
        }
    }

    func cancelHotKeyRecording() {
        guard recordingCommand != nil else { return }
        recordingCommand = nil
        hotKeyManager.onRecordedHotKey = nil
    }

    func handleRecordingEvent(_ event: NSEvent) -> Bool {
        if event.type == .keyDown {
            // A held key can repeat after the first press has finished recording.
            if event.isARepeat { return recordingCommand != nil || recordedKeyCode == event.keyCode }
            recordedKeyCode = recordingCommand == nil ? nil : event.keyCode
        }
        guard let command = recordingCommand else { return false }
        if event.type == .flagsChanged {
            let modifiers = HotKeyOption.modifierPreview(event.modifierFlags)
            recordingHint = modifiers.isEmpty ? L10n.text("请按组合键…") : modifiers + " …"
            return true
        }
        guard event.type == .keyDown else { return false }
        if event.keyCode == 53 {
            cancelHotKeyRecording()
        } else if let option = HotKeyOption(keyCode: event.keyCode, flags: event.modifierFlags) {
            setHotKey(option, for: command)
        } else {
            recordingHint = L10n.text("请用 ⌘、⌥ 或 ⌃ 搭配其他键")
        }
        return true
    }

    func setHotKey(_ option: HotKeyOption, for command: GlobalHotKeyCommand) {
        cancelHotKeyRecording()
        currentHotKeys.set(option, for: command)
        updateHotKeyStatus()
    }

    func setHotKeysEnabled(_ enabled: Bool) {
        cancelHotKeyRecording()
        currentHotKeys.enabled = enabled
        updateHotKeyStatus()
    }

    func setHotKeyEnabled(_ enabled: Bool, for command: GlobalHotKeyCommand) {
        cancelHotKeyRecording()
        if enabled {
            currentHotKeys.disabled.remove(command)
        } else {
            currentHotKeys.disabled.insert(command)
        }
        updateHotKeyStatus()
    }

    private func updateHotKeyStatus() {
        if hotKeyManager.conflicts(currentHotKeys) {
            hotKeyStatus = SettingsFeedback(message: L10n.text("组合键重复，请调整后再保存。"), isError: true)
        } else {
            hotKeyStatus = currentHotKeys == hotKeyManager.preferences ? nil :
                SettingsFeedback(message: L10n.text("已修改，保存后生效。"), isError: false)
        }
    }

    func saveHotKeys(to defaults: UserDefaults = .standard) {
        cancelHotKeyRecording()
        let preferences = currentHotKeys
        guard !hotKeyManager.conflicts(preferences) else {
            hotKeyStatus = SettingsFeedback(message: L10n.text("每个功能必须使用不同的快捷键。"), isError: true)
            return
        }
        guard hotKeyManager.apply(preferences) else {
            hotKeyStatus = SettingsFeedback(message: L10n.text("快捷键注册失败，可能与系统或其他应用冲突，原配置已保留。"), isError: true)
            return
        }
        guard preferences.save(to: defaults) else {
            hotKeyStatus = SettingsFeedback(message: L10n.text("快捷键已生效，但写入配置失败。"), isError: true)
            return
        }
        hotKeyStatus = SettingsFeedback(message: L10n.text("快捷键已保存并生效。"), isError: false)
    }

    func resetHotKeysToDefaults() {
        currentHotKeys = .defaults
        saveHotKeys()
    }

    // MARK: - Translation

    func cancelTranslationWork() {
        cancelDiscovery()
        invalidateTest()
    }

    private func invalidateTest() {
        stopTesting()
        modelResults = [:]
    }

    func stopTesting() {
        testTask?.cancel()
        testingModel = nil
        testTask = nil
        isTestingTranslation = false
        translationStatus = nil
    }

    func serviceChanged() {
        guard !isReloading else { return }
        cancelTranslationWork()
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
                self.cancelTranslationWork()
                self.drafts[account]?.text = newValue
            }
        )
    }

    func applyOpenAIPreset(baseURL: String, model: String) {
        openAIBaseURL = baseURL
        if models.ids.isEmpty { addModel(model) }
    }

    func addModel(_ id: String) {
        stopTesting()
        models.add(id)
    }

    func removeModel(_ id: String) {
        stopTesting()
        models.remove(id)
        modelResults[id] = nil
    }

    func selectModel(_ id: String) {
        stopTesting()
        models.select(id)
    }

    func cancelDiscovery() {
        discoveryTask?.cancel()
        discoveryTask = nil
        discoveredModels = []
        discoveryError = nil
    }

    func discoverModels() {
        guard translationProvider == .openAICompatible else { return }
        cancelDiscovery()
        let snapshot = currentTranslationSettingsSnapshot()
        let key: String
        do { key = try currentKey(for: snapshot) }
        catch { discoveryError = error.localizedDescription; return }
        let service = OpenAICompatibleTranslationService(
            configuration: .init(baseURL: snapshot.openAIBaseURL, apiKey: key, model: snapshot.openAIModel),
            httpClient: httpClient
        )
        discoveryTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self?.discoveryTask = nil } }
            do {
                let ids = try await service.fetchModels()
                guard !Task.isCancelled else { return }
                self?.discoveredModels = ids
            } catch {
                guard !Task.isCancelled else { return }
                self?.discoveryError = error.localizedDescription
            }
        }
    }

    func currentTranslationSettingsSnapshot() -> TranslationSettings {
        var settings = TranslationSettings(
            provider: translationProvider,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            openAIBaseURL: openAIBaseURL,
            openAIModel: models.selected,
            deepLEndpointMode: deepLEndpointMode
        )
        settings.modelLists = modelLists.isEmpty ? nil : modelLists
        return settings.sanitized()
    }

    func saveTranslationSettings() {
        stopTesting()
        let snapshot = currentTranslationSettingsSnapshot()
        do {
            _ = try currentKey(for: snapshot)
            try snapshot.save(to: translationDefaults) { try persistKeyEdits() }
        } catch {
            translationStatus = SettingsFeedback(message: error.localizedDescription, isError: true)
            return
        }

        openAIBaseURL = snapshot.openAIBaseURL
        translationStatus = SettingsFeedback(message: L10n.text("翻译设置已保存并立即生效。"), isError: false)
        onTranslationSettingsChanged?()
        let completion = onGuidedTranslationSaved
        onGuidedTranslationSaved = nil
        completion?()
    }

    private func currentKey(for settings: TranslationSettings) throws -> String {
        guard let account = try TranslationKeyAccount(settings: settings) else { return "" }
        guard currentAccount == account, let draft = drafts[account] else {
            throw TranslationError.failed(keyReadError ?? L10n.text("请重新读取当前服务的 API Key。"))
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
                throw TranslationError.failed(L10n.text("翻译设置未保存，部分密钥未能恢复。请检查钥匙串中的密钥。"))
            }
            throw error
        }
        for (account, draft) in applied {
            drafts[account] = KeyDraft(original: draft.value, text: draft.value ?? "")
        }
    }

    func testTranslation() {
        runTests([models.selected])
    }

    func testModel(_ id: String) {
        guard translationProvider == .openAICompatible, models.ids.contains(id) else { return }
        runTests([id])
    }

    func testAllModels() {
        guard translationProvider == .openAICompatible else { return }
        runTests(models.ids)
    }

    private func runTests(_ ids: [String]) {
        stopTesting()
        let snapshot = currentTranslationSettingsSnapshot()
        let isOpenAI = snapshot.provider == .openAICompatible
        guard !ids.isEmpty, !isOpenAI || !ids.contains("") else {
            translationStatus = SettingsFeedback(message: L10n.text("请先添加一个翻译模型。"), isError: true)
            return
        }
        let key: String
        do { key = try currentKey(for: snapshot) }
        catch {
            translationStatus = SettingsFeedback(message: error.localizedDescription, isError: true)
            return
        }
        let request: TranslationRequest
        if snapshot.provider == .apple {
            let pair = AppleLanguagePair.sample(source: snapshot.sourceLanguage, target: snapshot.targetLanguage)
            request = TranslationRequest(sourceText: pair.sampleText, sourceLanguage: pair.source.rawValue,
                                         targetLanguage: pair.target.rawValue)
        } else {
            let sampleText = (snapshot.targetLanguage == .zhHans || snapshot.targetLanguage == .zhHant)
                ? "Hello, Luma screenshot tool."
                : "你好，Luma 截屏工具。"
            request = TranslationRequest(sourceText: sampleText, sourceLanguage: snapshot.sourceLanguage.requestIdentifier,
                                         targetLanguage: snapshot.targetLanguage.rawValue)
        }

        isTestingTranslation = true
        for id in ids { modelResults[id] = nil }
        testTask = Task { [weak self, httpClient, keyStore] in
            defer {
                if !Task.isCancelled {
                    self?.isTestingTranslation = false
                    self?.testingModel = nil
                    self?.testTask = nil
                }
            }
            var failures = 0
            for (index, id) in ids.enumerated() {
                guard !Task.isCancelled, self != nil else { return }
                var settings = snapshot
                if isOpenAI {
                    settings.openAIModel = id
                    self?.testingModel = id
                }
                let name = isOpenAI ? id : snapshot.provider.shortName
                self?.translationStatus = SettingsFeedback(
                    message: L10n.text("正在测试 \(index + 1)/\(ids.count) · \(name)"), isError: false
                )
                let service = ConfiguredTranslationService(
                    overrideConfiguration: .init(settings: settings, apiKey: key),
                    httpClient: httpClient, keyStore: keyStore
                )
                let start = ContinuousClock.now
                let feedback: SettingsFeedback
                do {
                    let result = try await service.translate(request)
                    let duration = start.duration(to: .now).formatted(.units(allowed: [.seconds, .milliseconds]))
                    feedback = SettingsFeedback(message: "\(duration) · \(result.translatedText)", isError: false)
                } catch {
                    failures += 1
                    feedback = SettingsFeedback(message: error.localizedDescription, isError: true)
                }
                guard !Task.isCancelled else { return }
                if isOpenAI { self?.modelResults[id] = feedback }
                if ids.count == 1 { self?.translationStatus = feedback }
            }
            if ids.count > 1 {
                self?.translationStatus = SettingsFeedback(
                    message: L10n.text("已测试 \(ids.count) 个模型，成功 \(ids.count - failures) 个，失败 \(failures) 个。"),
                    isError: failures > 0
                )
            }
        }
    }
}

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    let viewModel: SettingsViewModel
    private(set) var window: NSWindow?
    var onInterfaceLanguageChanged: (() -> Void)?
    private weak var loweredPreview: NSWindow?

    convenience init(
        hotKeyManager: GlobalHotKeyManager,
        historyRetention: HistoryRetention,
        recordingSettings: RecordingSettings = RecordingSettings(),
        clipboardSettings: ClipboardSettings = ClipboardSettings(),
        onTranslationSettingsChanged: (() -> Void)? = nil
    ) {
        self.init(viewModel: SettingsViewModel(
            hotKeyManager: hotKeyManager,
            historyRetention: historyRetention,
            recordingSettings: recordingSettings,
            clipboardSettings: clipboardSettings,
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

    func windowDidResignKey(_ notification: Notification) {
        viewModel.cancelHotKeyRecording()
    }

    func windowWillClose(_ notification: Notification) {
        viewModel.cancelHotKeyRecording()
        viewModel.cancelTranslationWork()
        viewModel.guide.dismiss()
        viewModel.onGuidedTranslationSaved = nil
        loweredPreview?.level = .floating
        loweredPreview = nil
        window = nil
    }

    private func makeWindowIfNeeded() -> NSWindow {
        if let window { return window }

        let window = GlassPanelWindow(
            title: L10n.text("Luma 设置"), initialSize: CGSize(width: 580, height: 520),
            rootView: SettingsRootView(viewModel: viewModel)
        )
        window.handleKeyEvent = { [weak viewModel] event in
            viewModel?.handleRecordingEvent(event) ?? false
        }
        window.delegate = self
        viewModel.onInterfaceLanguageChanged = { [weak self, weak window] in
            window?.title = L10n.text("Luma 设置")
            self?.onInterfaceLanguageChanged?()
        }
        self.window = window
        return window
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
        .id(viewModel.interfaceLanguage)
    }

    @ViewBuilder
    private func tabContent(for tab: SettingsTab) -> some View {
        switch tab {
        case .general:
            GeneralSettingsTabView(viewModel: viewModel)
        case .hotKeys:
            HotKeySettingsTabView(viewModel: viewModel)
        case .recording:
            RecordingSettingsTabView(viewModel: viewModel, recording: viewModel.recordingSettings)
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
                Text("Luma").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                FeatureGuideButton(guide: viewModel.guide)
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
                            .padding(.horizontal, 10)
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
                        .guideTarget(tab.guideTarget, in: viewModel.guide)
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
                        .padding(.horizontal, 10)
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
                    .guideTarget(tab.guideTarget, in: viewModel.guide)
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
                .buttonBorderShape(.capsule)
                .controlSize(.large)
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
                LabeledContent(L10n.text("界面语言")) {
                    Picker(L10n.text("界面语言"), selection: Binding(
                        get: { viewModel.interfaceLanguage },
                        set: viewModel.selectInterfaceLanguage
                    )) {
                        ForEach(InterfaceLanguage.allCases, id: \.self) { language in
                            Text(language.title).tag(language)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .menuStyle(.button)
                    .modifier(SettingsGlassButtonModifier(prominent: false))
                    .fixedSize()
                }
            }
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.text("默认保存位置"))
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
                        Label(L10n.text("该目录当前不存在，保存截图时将自动回退到系统默认位置。"), systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    HStack(spacing: 10) {
                        Button(L10n.text("选择文件夹…")) {
                            viewModel.chooseSaveDirectory()
                        }
                        .modifier(SettingsGlassButtonModifier(prominent: false))
                        if viewModel.defaultSaveDirectoryPath != nil {
                            Button(L10n.text("恢复默认")) {
                                viewModel.resetSaveDirectory()
                            }
                            .modifier(SettingsGlassButtonModifier(prominent: false))
                        }
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text(L10n.text("截屏保存"))
            } footer: {
                Text(L10n.text("点击保存截图（⌘S）时，保存面板会自动定位到这里。"))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ClipboardSettingsSection(settings: viewModel.clipboardSettings)
            HistoryRetentionSection(retention: viewModel.historyRetention)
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

private struct RecordingSettingsTabView: View {
    @ObservedObject var viewModel: SettingsViewModel
    @ObservedObject var recording: RecordingSettings

    var body: some View {
        Form {
            Section {
                Picker(L10n.text("帧率"), selection: $recording.options.fps) {
                    ForEach(RecordingSettings.frameRates, id: \.self) { rate in
                        Text("\(rate) fps").tag(rate)
                    }
                }
                Picker(L10n.text("画质"), selection: $recording.options.quality) {
                    ForEach(RecordingQuality.allCases, id: \.self) { quality in
                        Text(quality.title).tag(quality)
                    }
                }
                Picker(L10n.text("声音"), selection: $recording.options.sound) {
                    ForEach(RecordingSound.allCases, id: \.self) { sound in
                        Text(sound.title).tag(sound)
                    }
                }
                if recording.options.sound.micEnabled {
                    RecordingMicrophonePicker(selection: $recording.options.microphoneID)
                }
                Picker(L10n.text("倒计时"), selection: $recording.options.countdown) {
                    ForEach(RecordingSettings.countdownOptions, id: \.self) { seconds in
                        Text(seconds == 0 ? L10n.text("不倒计时") : L10n.text("\(seconds) 秒")).tag(seconds)
                    }
                }
                Toggle(L10n.text("显示鼠标"), isOn: $recording.options.cursor)
            } header: {
                Text(L10n.text("录制选项"))
            } footer: {
                Text(L10n.text("修改后立即保存，在下一次录制时生效。"))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "folder")
                            .foregroundStyle(.secondary)
                        Text(viewModel.displayRecordingFolder)
                            .font(.callout)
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
                    .help(recording.folder.path)

                    HStack(spacing: 10) {
                        Button(L10n.text("选择文件夹…")) {
                            viewModel.chooseRecordingFolder()
                        }
                        .modifier(SettingsGlassButtonModifier(prominent: false))
                        if !recording.isDefaultFolder {
                            Button(L10n.text("恢复默认")) {
                                viewModel.resetRecordingFolder()
                            }
                            .modifier(SettingsGlassButtonModifier(prominent: false))
                        }
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text(L10n.text("录制保存位置"))
            } footer: {
                Text(L10n.text("录制的 MP4 文件会保存到这个文件夹，完成后会在访达中显示。"))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }
}

private struct TranslationSettingsTabView: View {
    @ObservedObject var viewModel: SettingsViewModel

    var body: some View {
        VStack(spacing: 0) {
            settingsForm
            SettingsGlassActionBar(
                status: viewModel.translationStatus,
                isBusy: viewModel.isTestingTranslation
            ) {
                if viewModel.isTestingTranslation {
                    Button(L10n.text("停止测试")) { viewModel.stopTesting() }
                        .modifier(SettingsGlassButtonModifier(prominent: false))
                } else {
                    Button(L10n.text("测试翻译")) { viewModel.testTranslation() }
                        .help(viewModel.translationProvider == .openAICompatible ? L10n.text("测试默认模型") : L10n.text("发送示例文字测试翻译"))
                        .modifier(SettingsGlassButtonModifier(prominent: false))
                        .disabled(viewModel.translationProvider == .openAICompatible && viewModel.models.ids.isEmpty)
                }

                Button(L10n.text("保存")) {
                    viewModel.saveTranslationSettings()
                }
                .modifier(SettingsGlassButtonModifier(prominent: true))
            }
        }
    }

    private var settingsForm: some View {
        Form {
            Section(L10n.text("翻译服务")) {
                Picker(L10n.text("当前服务"), selection: $viewModel.translationProvider) {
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

            if viewModel.translationProvider == .openAICompatible {
                TranslationModelsSection(viewModel: viewModel)
            }

            Section(L10n.text("默认语言")) {
                Picker(L10n.text("源语言"), selection: $viewModel.sourceLanguage) {
                    ForEach(TranslationLanguage.sourceLanguages) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
                Picker(L10n.text("目标语言"), selection: $viewModel.targetLanguage) {
                    ForEach(TranslationLanguage.targetLanguages) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder private var appleProviderDetails: some View {
        if #available(macOS 26.0, *) {
            let pair = AppleLanguagePair.sample(source: viewModel.sourceLanguage, target: viewModel.targetLanguage)
            VStack(alignment: .leading, spacing: 6) {
                AppleLanguagePackView(pair: pair).id(pair)
                Text(viewModel.sourceLanguage == .auto
                     ? L10n.text("自动检测时，这里检查测试用的语言组合。翻译时会根据原文重新检查。")
                     : L10n.text("Apple 在本机翻译，无需 API Key。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        } else {
            Text(L10n.text("Apple 系统翻译需要 macOS 26 或更高版本，请选择第三方翻译服务。"))
                .foregroundStyle(.orange)
        }
    }

    private var openAIProviderDetails: some View {
        Group {
            TextField("Base URL", text: $viewModel.openAIBaseURL, prompt: Text("https://api.openai.com/v1"))
                .textFieldStyle(.roundedBorder)

            HStack(spacing: 6) {
                Text(L10n.text("快捷预设"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                presetButton("OpenAI", baseURL: "https://api.openai.com/v1", model: "gpt-4o-mini")
                presetButton("Gemini", baseURL: "https://generativelanguage.googleapis.com/v1beta/openai",
                             model: "models/gemini-3.1-flash-lite")
                presetButton("DeepSeek", baseURL: "https://api.deepseek.com/v1", model: "deepseek-chat")
                presetButton("OpenRouter", baseURL: "https://openrouter.ai/api/v1", model: "openai/gpt-4o-mini")
                presetButton(L10n.text("本地 Ollama"), baseURL: "http://127.0.0.1:11434/v1", model: "qwen2.5:7b")
            }

            apiKeyRow(placeholder: L10n.text("sk-...（本机地址可留空）"))
        }
    }

    private var deepLProviderDetails: some View {
        Group {
            apiKeyRow(placeholder: "DeepL Auth Key")
            Picker(L10n.text("接口模式"), selection: $viewModel.deepLEndpointMode) {
                ForEach(DeepLEndpointMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
        }
    }

    private var googleProviderDetails: some View {
        Group {
            apiKeyRow(placeholder: "Google Cloud Translation API Key")
            Text(L10n.text("调用 Google Cloud Translation API v2，请确认项目已启用 Cloud Translation API。"))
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
                .help(viewModel.showAPIKeyPlaintext ? L10n.text("隐藏密钥") : L10n.text("显示密钥"))
            }
            .id(viewModel.currentAccount)
            .disabled(viewModel.currentAccount == nil)
            if let error = viewModel.keyReadError {
                HStack {
                    Text(error).foregroundStyle(.red)
                    Button(L10n.text("重试")) { viewModel.serviceChanged() }
                }
                .font(.caption)
            } else {
                Text(viewModel.translationProvider == .openAICompatible
                    ? L10n.text("密钥按协议、主机和端口分别保存。旧版密钥需在确认地址后重新输入。")
                    : L10n.text("密钥按服务商独立加密存储在 macOS 钥匙串中。"))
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
