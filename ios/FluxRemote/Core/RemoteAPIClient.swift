import Foundation
import Observation

// MARK: - Models

struct MetricPoint: Identifiable {
    let id = UUID()
    let date: Date
    let cpu: Double
    let memory: Double
    let netIn: Double
    let netOut: Double
}

// MARK: - Remote API Client

@MainActor
@Observable
class RemoteAPIClient {
    var baseURL: URL?
    var isAuthenticated: Bool = false
    var currentUser: String?
    var isLoading: Bool = false
    var errorMessage: String?
    var features: FeatureToggles = FeatureToggles()
    /// Whether the server has the PF firewall API. Servers deployed without config.example.json
    /// don't report `features.firewall`, so this is probed via /api/firewall (404 = not supported).
    var firewallAvailable = false

    var isFirewallEnabled: Bool {
        firewallAvailable && features.firewall != false
    }
    var aiConfig: AIConfig?
    var languageManager: AppLanguageManager?
    var isAutoLoggingIn: Bool { currentLoginTask != nil }
    private var currentLoginTask: Task<Bool, Never>?
    
    // Shared state for persistent content
    var dashboardStats: RemoteSystemStats? = nil
    var dashboardHistory: [MetricPoint] = []
    var dockerContainers: [DockerContainer] = []
    var nginxSites: [NginxSite] = []
    var launchAgents: [LaunchAgentItem] = []
    var logItems: [LogItem] = []
    var processItems: [RemoteProcess] = []
    var portGroups: [PortProcessGroup] = []
    var portSummary: PortSummary = .empty
    var configItems: [ConfigItem] = []
    
    let session: URLSession
    
    init() {
        let config = URLSessionConfiguration.default
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        self.session = URLSession(configuration: config)
        
        // Load selected server from ServerManager
        if let server = ServerManager.shared.selectedServer {
            self.baseURL = server.baseURL
            self.isAuthenticated = ServerManager.shared.isServerAuthenticated(server.id)
            self.currentUser = server.username
        }
        
        self.aiConfig = ServerManager.shared.sharedAIConfig
    }
    
    func switchServer(to server: ServerConfig) {
        // Reset state for new server
        self.baseURL = server.baseURL
        self.isAuthenticated = ServerManager.shared.isServerAuthenticated(server.id)
        self.currentUser = server.username
        
        // Clear cached data for previous server
        self.dashboardStats = nil
        self.dashboardHistory = []
        self.dockerContainers = []
        self.nginxSites = []
        self.launchAgents = []
        self.logItems = []
        self.processItems = []
        self.portGroups = []
        self.portSummary = .empty
        self.configItems = []
        self.features = FeatureToggles()
        self.firewallAvailable = false
        // self.aiConfig remains from shared config
        
        ServerManager.shared.selectServer(server)
        
        if isAuthenticated {
            Task { await fetchSettings() }
        } else if (server.autoLogin || ServerManager.shared.autoLoginLastServer),
                  let username = server.username,
                  let password = ServerManager.shared.getPassword(for: server.id) {
            // Attempt auto login
            print("RemoteAPIClient: Attempting auto-login for server \(server.name)")
            Task {
                await performSharedLogin(urlString: server.url, credentials: [
                    "username": username,
                    "password": password
                ], serverId: server.id, rememberPassword: server.rememberPassword, autoLogin: server.autoLogin)
            }
        }
    }
    
    @discardableResult
    private func performSharedLogin(urlString: String, credentials: [String: String], serverId: UUID? = nil, rememberPassword: Bool = false, autoLogin: Bool = false) async -> Bool {
        // If a login is already in progress, wait for it
        if let existingTask = currentLoginTask {
            return await existingTask.value
        }
        
        let loginTask = Task<Bool, Never> {
            await login(urlString: urlString, credentials: credentials, serverId: serverId, rememberPassword: rememberPassword, autoLogin: autoLogin)
            return self.isAuthenticated
        }
        
        currentLoginTask = loginTask
        let result = await loginTask.value
        currentLoginTask = nil
        return result
    }
    
    func login(urlString: String, credentials: [String: String], serverId: UUID? = nil, rememberPassword: Bool = false, autoLogin: Bool = false) async {
        isLoading = true
        errorMessage = nil
        
        var cleanURL = urlString
        if cleanURL.hasSuffix("/") { cleanURL.removeLast() }
        
        var finalURLString = cleanURL
        if !finalURLString.hasSuffix("/") { finalURLString += "/" }
        
        guard let url = URL(string: finalURLString) else {
            errorMessage = languageManager?.t("common.invalidURLFormat") ?? "Invalid URL format"
            isLoading = false
            return
        }
        
        self.baseURL = url
        
        do {
            let body = try JSONEncoder().encode(credentials)
            var request = URLRequest(url: url.appendingPathComponent("/api/auth/login"))
            request.httpMethod = "POST"
            request.timeoutInterval = 15.0
            
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            
            let (_, response) = try await session.data(for: request)
            
            guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
                errorMessage = languageManager?.t("common.authFailed") ?? "Authentication failed"
                isLoading = false
                return
            }
            
            // Success
            isAuthenticated = true
            currentUser = credentials["username"]
            let password = credentials["password"]
            
            // Update ServerManager
            var match: ServerConfig?
            if let sid = serverId {
                match = ServerManager.shared.servers.first(where: { $0.id == sid })
            }
            
            if match == nil {
                let targetURL = cleanURL
                match = ServerManager.shared.servers.first(where: { 
                    var serverURL = $0.url
                    if serverURL.hasSuffix("/") { serverURL.removeLast() }
                    return serverURL == targetURL
                })
            }

            if let existingServer = match {
                var updated = existingServer
                updated.url = cleanURL // Important: if URL was updated by user, ensure it matches what we logged in to
                updated.username = currentUser
                updated.rememberPassword = rememberPassword
                updated.autoLogin = autoLogin
                
                ServerManager.shared.setPassword(rememberPassword ? password : nil, for: updated.id)
                ServerManager.shared.setAuthenticated(true, for: updated.id)
                ServerManager.shared.updateServer(updated)
                ServerManager.shared.selectServer(updated) // Ensure it's selected
            } else {
                // Should not happen if we add server before login, but just in case
                let newServer = ServerConfig(
                    name: cleanURL, 
                    url: cleanURL, 
                    username: currentUser,
                    rememberPassword: rememberPassword,
                    autoLogin: autoLogin
                )
                ServerManager.shared.addServer(newServer)
                ServerManager.shared.setPassword(rememberPassword ? password : nil, for: newServer.id)
                ServerManager.shared.setAuthenticated(true, for: newServer.id)
            }
            
            isLoading = false
            await fetchSettings()
        } catch {
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }
    
    func logout(shouldClearCredentials: Bool = false) {
        isAuthenticated = false
        currentUser = nil
        
        // Update ServerManager
        if let server = ServerManager.shared.selectedServer {
            ServerManager.shared.setAuthenticated(false, for: server.id)
            
            if shouldClearCredentials {
                var updated = server
                updated.rememberPassword = false
                updated.autoLogin = false
                ServerManager.shared.updateServer(updated)
                ServerManager.shared.setPassword(nil, for: server.id)
            }
        }
    }
    
    func request<T: Decodable>(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> T {
        guard let baseURL = baseURL, let url = URL(string: path.hasPrefix("/") ? String(path.dropFirst()) : path, relativeTo: baseURL) else {
            throw NSError(domain: "APIClient", code: 400, userInfo: [NSLocalizedDescriptionKey: "No Base URL"])
        }
        
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = method
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("FluxRemote/1.0", forHTTPHeaderField: "User-Agent")
        
        if let body = body {
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        
        // Set dynamic Accept-Language
        if let lang = languageManager?.selectedLanguage, lang != .system {
            urlRequest.setValue(lang.rawValue, forHTTPHeaderField: "Accept-Language")
        }
        
        let (data, response) = try await session.data(for: urlRequest)
        
        if let httpResponse = response as? HTTPURLResponse, !(200...299).contains(httpResponse.statusCode) {
            if httpResponse.statusCode == 401 {
                // Try auto-login if enabled
                if let server = ServerManager.shared.selectedServer, 
                   server.autoLogin, 
                   let username = server.username, 
                   let password = ServerManager.shared.getPassword(for: server.id) {
                    
                    print("RemoteAPIClient: Session expired (401). Attempting silent re-login...")
                    let success = await performSharedLogin(urlString: server.url, credentials: [
                        "username": username,
                        "password": password
                    ], serverId: server.id, rememberPassword: server.rememberPassword, autoLogin: server.autoLogin)
                    
                    if success {
                        print("RemoteAPIClient: Silent re-login successful. Retrying request...")
                        return try await request(path, method: method, body: body)
                    }
                }
                
                // If we reach here, either auto-login failed or was not enabled
                // But only logout if there isn't another login task that might succeed later
                if currentLoginTask == nil {
                    logout()
                }
            }
            
            var errorMsg = "HTTP Error \(httpResponse.statusCode)"
            
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let msg = json["details"] as? String {
                    errorMsg = msg
                } else if let msg = json["error"] as? String {
                    errorMsg = msg
                }
            }
            
            throw NSError(domain: "APIClient", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: errorMsg])
        }
        
        return try JSONDecoder().decode(T.self, from: data)
    }
    
    // Support for Encodable models
    func request<T: Decodable, B: Encodable>(_ path: String, method: String = "GET", encodableBody: B? = nil) async throws -> T {
        guard let baseURL = baseURL, let url = URL(string: path.hasPrefix("/") ? String(path.dropFirst()) : path, relativeTo: baseURL) else {
            throw NSError(domain: "APIClient", code: 400, userInfo: [NSLocalizedDescriptionKey: "No Base URL"])
        }
        
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = method
        urlRequest.timeoutInterval = 15.0
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        
        urlRequest.setValue("*/*", forHTTPHeaderField: "Accept")
        
        // Set dynamic Accept-Language
        if let lang = languageManager?.selectedLanguage, lang != .system {
            urlRequest.setValue(lang.rawValue, forHTTPHeaderField: "Accept-Language")
        } else {
            urlRequest.setValue("zh-Hans,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        }
        
        urlRequest.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        urlRequest.setValue("no-cache", forHTTPHeaderField: "Pragma")
        urlRequest.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.3.1 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        
        if let body = encodableBody {
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            urlRequest.httpBody = try JSONEncoder().encode(body)
        }
        
        let (data, response) = try await session.data(for: urlRequest)
        
        if let httpResponse = response as? HTTPURLResponse, !(200...299).contains(httpResponse.statusCode) {
            if httpResponse.statusCode == 401 {
                // Try auto-login if enabled
                if let server = ServerManager.shared.selectedServer, 
                   server.autoLogin, 
                   let username = server.username, 
                   let password = ServerManager.shared.getPassword(for: server.id) {
                    
                    print("RemoteAPIClient: Session expired (401). Attempting silent re-login...")
                    let success = await performSharedLogin(urlString: server.url, credentials: [
                        "username": username,
                        "password": password
                    ], serverId: server.id, rememberPassword: server.rememberPassword, autoLogin: server.autoLogin)
                    
                    if success {
                        print("RemoteAPIClient: Silent re-login successful. Retrying request...")
                        return try await request(path, method: method, encodableBody: encodableBody)
                    }
                }
                
                if currentLoginTask == nil {
                    logout()
                }
            }
            
            var errorMsg = "HTTP Error \(httpResponse.statusCode)"
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let msg = json["details"] as? String {
                    errorMsg = msg
                } else if let msg = json["error"] as? String {
                    errorMsg = msg
                }
            }
            throw NSError(domain: "APIClient", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: errorMsg])
        }
        
        return try JSONDecoder().decode(T.self, from: data)
    }
    
    func fetchSettings() async {
        do {
            let response: ServerSettingsResponse = try await request("/api/settings")
            await MainActor.run {
                if let feats = response.data.features {
                    self.features = feats
                }
                
                // Do NOT overwrite local AI config with server config.
                // The AI toggle is stored locally in ServerManager and sharedAIConfig.
            }
        } catch {
            print("Fetch settings for features failed: \(error)")
        }
        await refreshFirewallAvailability()
    }

    func refreshFirewallAvailability() async {
        if features.firewall != nil {
            firewallAvailable = true
            return
        }
        guard let baseURL, let url = URL(string: "api/firewall", relativeTo: baseURL) else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (_, response) = try? await session.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode else { return }
        // 401 means we couldn't tell; anything else (incl. 503 setup_required) means the route exists.
        if status != 401 {
            firewallAvailable = status != 404
        }
    }

    // MARK: - Firewall

    private static let firewallErrorCodes: Set<String> = [
        "unauthorized", "forbidden", "setup_required", "permission_denied", "upgrade_required",
        "unavailable", "conflict", "management_access", "invalid_request", "unsupported_media_type",
        "request_size", "policy", "rule", "rule_limit", "port", "sources", "source_address"
    ]

    /// Calls /api/firewall. GET reads status, PUT applies a policy, POST installs the
    /// PF helper on the server Mac. Throws `FirewallRequestError` with a web-compatible code.
    func firewallRequest(method: String = "GET", body: FirewallApplyRequest? = nil, allowRelogin: Bool = true) async throws -> FirewallStatus {
        guard let baseURL, let url = URL(string: "api/firewall", relativeTo: baseURL) else {
            throw FirewallRequestError(code: "unavailable")
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = method
        // The helper may take up to 25s; installation waits for an admin prompt on the Mac.
        urlRequest.timeoutInterval = method == "POST" ? 200 : 40
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        urlRequest.setValue("FluxRemote/1.0", forHTTPHeaderField: "User-Agent")

        // PUT/POST are guarded by a same-origin check on the server.
        if method != "GET", let scheme = url.scheme, let host = url.host {
            let defaultPort = scheme == "https" ? 443 : 80
            let portPart = url.port.map { $0 == defaultPort ? "" : ":\($0)" } ?? ""
            let hostPart = host.contains(":") ? "[\(host)]" : host
            urlRequest.setValue("\(scheme)://\(hostPart)\(portPart)", forHTTPHeaderField: "Origin")
        }
        if let body {
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            urlRequest.httpBody = try JSONEncoder().encode(body)
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch {
            throw FirewallRequestError(code: "unavailable")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]

        if (200...299).contains(status) {
            if let parsed = try? JSONDecoder().decode(FirewallStatus.self, from: data) {
                return parsed
            }
            throw FirewallRequestError(code: json?["policy"] != nil ? "upgrade_required" : "unavailable")
        }

        if status == 401, allowRelogin,
           let server = ServerManager.shared.selectedServer,
           server.autoLogin,
           let username = server.username,
           let password = ServerManager.shared.getPassword(for: server.id) {
            let success = await performSharedLogin(urlString: server.url, credentials: [
                "username": username,
                "password": password
            ], serverId: server.id, rememberPassword: server.rememberPassword, autoLogin: server.autoLogin)
            if success {
                return try await firewallRequest(method: method, body: body, allowRelogin: false)
            }
        }

        let raw = json?["error"] as? String
        let code: String
        switch raw {
        case "request", "invalid": code = "invalid_request"
        case "Unauthorized", "Invalid token": code = "unauthorized"
        case let value? where Self.firewallErrorCodes.contains(value): code = value
        default:
            switch status {
            case 401: code = "unauthorized"
            case 403: code = "forbidden"
            case 404: code = "not_supported"
            case 413: code = "request_size"
            case 415: code = "unsupported_media_type"
            default: code = "unavailable"
            }
        }
        throw FirewallRequestError(code: code)
    }

    // Fetch lightweight dashboard data for a server without changing the
    // currently selected server or its cached dashboard state.
    func fetchStats(for server: ServerConfig) async -> RemoteSystemStats? {
        guard let baseURL = server.baseURL,
              let url = URL(string: "api/system/stats", relativeTo: baseURL)
        else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("FluxRemote/1.0", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode) else { return nil }
            return try JSONDecoder().decode(RemoteStatsResponse.self, from: data).data
        } catch {
            return nil
        }
    }

    // Authenticate a saved server for management-list refreshes without changing
    // the selected server or any dashboard state.
    func loginSilently(for server: ServerConfig) async -> Bool {
        guard let username = server.username,
              let password = ServerManager.shared.getPassword(for: server.id),
              let baseURL = server.baseURL
        else { return false }

        do {
            var request = URLRequest(url: baseURL.appendingPathComponent("api/auth/login"))
            request.httpMethod = "POST"
            request.timeoutInterval = 15
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode([
                "username": username,
                "password": password
            ])

            let (_, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode)
            else { return false }

            ServerManager.shared.setAuthenticated(true, for: server.id)
            return true
        } catch {
            return false
        }
    }
}
