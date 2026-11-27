import SwiftUI
import Aptabase

struct SettingsView: View {
    @Environment(RemoteAPIClient.self) private var apiClient
    @Environment(AppLanguageManager.self) private var languageManager
    @State private var serverSettings: ServerSettings?
    @State private var isLoading = true
    @State private var autoSaveTask: Task<Void, Never>?
    @State private var isSaving = false
    @State private var lastSavedTime: Date?
    @Binding var selection: NavigationItem?
    @State private var showingLogoutAlert = false
    
    private var appVersionString: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        return "v\(version) (\(languageManager.t("app.build_type")))"
    }
    
    var body: some View {
        Form {
            Section {
                Toggle("自动登录上一次的服务器", isOn: Bindable(ServerManager.shared).autoLoginLastServer)
                    .tint(Color("AccentColor"))
            }

            // These sections act on the currently selected server. When the
            // multi-server startup flow has no checkmark, keep them hidden.
            if ServerManager.shared.selectedServerId != nil {
                if isLoading {
                    ProgressView(languageManager.t("common.loading"))
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                } else {
                Section(header: Text(languageManager.t("settings.connection"))) {
                    NavigationLink(destination: ServerListView(selection: $selection)) {
                        LabeledContent(languageManager.t("settings.server"), value: ServerManager.shared.selectedServer?.name ?? languageManager.t("common.none"))
                    }
                    LabeledContent(languageManager.t("settings.version"), value: serverSettings?.version ?? languageManager.t("common.unknown"))
                }
                
                Section(languageManager.t("settings.account")) {
                    LabeledContent(languageManager.t("settings.currentUser"), value: apiClient.currentUser ?? languageManager.t("common.unknown"))
                    Button(languageManager.t("settings.logout"), role: .destructive) {
                        showingLogoutAlert = true
                    }
                }
                
                Section {
                    Toggle(languageManager.t("sidebar.processes"), isOn: featureBinding(\.processes))
                    Toggle(languageManager.t("sidebar.ports"), isOn: featureBinding(\.ports))
                    if serverSettings?.features?.firewall != nil || apiClient.firewallAvailable {
                        Toggle(languageManager.t("sidebar.firewall"), isOn: featureBinding(\.firewall))
                    }
                    Toggle(languageManager.t("sidebar.logs"), isOn: featureBinding(\.logs))
                    Toggle(languageManager.t("sidebar.configs"), isOn: featureBinding(\.configs))
                    Toggle(languageManager.t("sidebar.launchagent"), isOn: featureBinding(\.launchagent))
                    Toggle(languageManager.t("sidebar.docker"), isOn: featureBinding(\.docker))
                    Toggle(languageManager.t("sidebar.nginx"), isOn: featureBinding(\.nginx))
                } header: {
                    HStack {
                        Text(languageManager.t("settings.featureControl"))
                        Spacer()
                        if let serverName = ServerManager.shared.selectedServer?.name {
                            Text(serverName)
                                .textCase(.none)
                        }
                    }
                }
                
                Section(header: Text(languageManager.t("settings.aiConfig"))) {
                    NavigationLink(destination: AISettingsView(
                        languageManager: languageManager,
                        initialAIConfig: ServerManager.shared.sharedAIConfig,
                        onSave: { newValue in
                            ServerManager.shared.sharedAIConfig = newValue
                            apiClient.aiConfig = newValue
                        },
                        apiClient: apiClient
                    )) {
                        HStack {
                            Text(languageManager.t("settings.aiConfig"))
                            Spacer()
                            if !(ServerManager.shared.sharedAIConfig?.enabled ?? false) {
                                Text(languageManager.t("common.off"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(ServerManager.shared.sharedAIConfig?.usePublicService ?? true ? languageManager.t("settings.publicService") : (ServerManager.shared.sharedAIConfig?.model ?? languageManager.t("common.none")))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                }
            }

            Section(header: Text(languageManager.systemT("settings.language"))) {
                Picker(languageManager.systemT("settings.language"), selection: Bindable(languageManager).selectedLanguage) {
                    ForEach(AppLanguage.allCases) { lang in
                        Text(lang == .system ? languageManager.systemT(lang.displayNameKey) : lang.displayNameKey).tag(lang)
                    }
                }
            }

            Section {
                VStack(spacing: 8) {
                    Text(appVersionString)
                }
                .frame(maxWidth: .infinity)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .listRowBackground(Color.clear)
            }
        }
        .tint(Color("AccentColor"))
        .refreshable {
            await fetchData()
        }
        .navigationTitle(languageManager.t("sidebar.settings"))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if isSaving {
                    ProgressView().controlSize(.small)
                } else if let _ = lastSavedTime {
                    Text(languageManager.t("common.saveSuccess"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onAppear {
            Task { await fetchData() }
        }
        .alert(languageManager.t("settings.logoutConfirmTitle"), isPresented: $showingLogoutAlert) {
            Button(languageManager.t("settings.logout"), role: .destructive) {
                apiClient.logout(shouldClearCredentials: true)
            }
            Button(languageManager.t("common.cancel"), role: .cancel) { }
        } message: {
            Text(languageManager.t("settings.logoutConfirmMessage"))
        }
    }
    
    private func featureBinding(_ keyPath: WritableKeyPath<FeatureToggles, Bool?>) -> Binding<Bool> {
        Binding(
            get: { serverSettings?.features?[keyPath: keyPath] ?? true },
            set: { 
                serverSettings?.features?[keyPath: keyPath] = $0
                triggerAutoSave()
            }
        )
    }
    
    private func triggerAutoSave() {
        autoSaveTask?.cancel()
        autoSaveTask = Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000) // 1 second debounce
            guard !Task.isCancelled else { return }
            await saveSettings()
        }
    }
    
    func fetchData() async {
        if serverSettings == nil {
            isLoading = true
        }
        do {
            let response: ServerSettingsResponse = try await apiClient.request("/api/settings")
            await MainActor.run {
                self.serverSettings = response.data
                self.isLoading = false
            }
        } catch {
            print("Fetch settings failed: \(error)")
            await MainActor.run { self.isLoading = false }
        }
    }
    
    func saveSettings() async {
        guard let settings = serverSettings else { return }
        await MainActor.run { isSaving = true }
        do {
            var settings = settings
            settings.ai = nil // Do not send AI config to server, it's local only
            let _: ActionResponse = try await apiClient.request("/api/settings", method: "POST", encodableBody: settings)
            await MainActor.run {
                if let feats = settings.features {
                    apiClient.features = feats
                }
                Aptabase.shared.trackEvent("settings_modified")
                // self.isSaving = false ... handled below
            }
            await MainActor.run {
                self.isSaving = false
                self.lastSavedTime = Date()
            }
        } catch {
            print("Auto-save failed: \(error)")
            await MainActor.run {
                self.isSaving = false
            }
        }
    }
}
