import SwiftUI

// MARK: - Rule parsing (mirrors flux-monitor src/lib/firewall.ts)

enum FirewallParser {
    static let maxRules = 256
    static let maxSourcesPerRule = 128
    static let maxPortsLength = 2048
    static let maxDescriptionLength = 120

    enum ParseError: Error {
        case rule, port, sources, sourceAddress

        var code: String {
            switch self {
            case .rule: return "rule"
            case .port: return "port"
            case .sources: return "sources"
            case .sourceAddress: return "source_address"
            }
        }
    }

    static func parsePorts(_ input: String) -> Result<String, ParseError> {
        let text = input.replacingOccurrences(of: "，", with: ",").trimmingCharacters(in: .whitespacesAndNewlines)
        if text == "*" { return .success("*") }
        guard !text.isEmpty, text.count <= maxPortsLength else { return .failure(.port) }

        var spans: [(Int, Int)] = []
        for part in text.split(separator: ",", omittingEmptySubsequences: false) {
            let bounds = part.trimmingCharacters(in: .whitespaces).split(separator: "-", omittingEmptySubsequences: false)
            guard (1...2).contains(bounds.count),
                  bounds.allSatisfy({ (1...5).contains($0.count) && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }),
                  let low = Int(bounds[0]), let high = Int(bounds.last!),
                  low >= 1, high <= 65535, low <= high
            else { return .failure(.port) }
            spans.append((low, high))
        }

        spans.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
        var merged: [(Int, Int)] = []
        for (low, high) in spans {
            if let last = merged.last, low <= last.1 + 1 {
                merged[merged.count - 1].1 = max(last.1, high)
            } else {
                merged.append((low, high))
            }
        }
        if merged.count == 1, merged[0] == (1, 65535) { return .success("*") }
        return .success(merged.map { $0.0 == $0.1 ? "\($0.0)" : "\($0.0)-\($0.1)" }.joined(separator: ","))
    }

    static func parseSources(_ text: String) -> Result<[String], ParseError> {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",，"))
        let tokens = text.components(separatedBy: separators).filter { !$0.isEmpty }
        if tokens.isEmpty { return .failure(.sources) }
        if tokens.count == 1, tokens[0].lowercased() == "any" { return .success(["any"]) }
        if tokens.count > maxSourcesPerRule { return .failure(.sources) }

        var byCanonical: [String: Cidr] = [:]
        for token in tokens {
            guard let cidr = Cidr(token) else { return .failure(.sourceAddress) }
            byCanonical[cidr.canonical] = cidr
        }
        return .success(byCanonical.values.sorted(by: <).map(\.canonical))
    }

    static func parseRule(enabled: Bool, action: String, proto: String, sourcesText: String, portsText: String, description: String) -> Result<FirewallRule, ParseError> {
        guard ["allow", "deny"].contains(action),
              ["tcp", "udp", "tcp/udp"].contains(proto),
              description.count <= maxDescriptionLength
        else { return .failure(.rule) }
        let sources: [String]
        switch parseSources(sourcesText) {
        case .success(let value): sources = value
        case .failure(let error): return .failure(error)
        }
        let ports: String
        switch parsePorts(portsText) {
        case .success(let value): ports = value
        case .failure(let error): return .failure(error)
        }
        return .success(FirewallRule(enabled: enabled, action: action, proto: proto, sources: sources, ports: ports, description: description))
    }

    /// Strict CIDR: host bits must be zero; IPv4 octets without leading zeros.
    struct Cidr: Comparable {
        let isV6: Bool
        let words: [Int]  // 1 word (IPv4) or 8 hextets (IPv6)
        let prefix: Int

        var canonical: String {
            isV6 ? "\(Cidr.formatV6(words))/\(prefix)" : "\(Cidr.formatV4(words[0]))/\(prefix)"
        }

        init?(_ text: String) {
            let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF:./")
            guard !text.isEmpty, text.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
            let parts = text.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.count <= 2 else { return nil }
            let prefixText = parts.count == 2 ? parts[1] : nil

            if parts[0].contains(":") {
                guard let groups = Cidr.parseV6(parts[0]) else { return nil }
                var prefix = 128
                if let prefixText {
                    guard Cidr.isPlainNumber(prefixText, maxDigits: 3), let value = Int(prefixText), value <= 128 else { return nil }
                    prefix = value
                    let full = prefix / 16, rem = prefix % 16
                    if rem > 0, groups[full] & ((1 << (16 - rem)) - 1) != 0 { return nil }
                    for i in (full + (rem > 0 ? 1 : 0))..<8 where groups[i] != 0 { return nil }
                }
                self.isV6 = true
                self.words = groups
                self.prefix = prefix
            } else {
                guard let value = Cidr.parseV4(parts[0]) else { return nil }
                var prefix = 32
                if let prefixText {
                    guard Cidr.isPlainNumber(prefixText, maxDigits: 2), let p = Int(prefixText), p <= 32 else { return nil }
                    prefix = p
                    let mask: UInt32 = prefix == 0 ? 0 : UInt32.max << UInt32(32 - prefix)
                    if UInt32(value) & ~mask != 0 { return nil }
                }
                self.isV6 = false
                self.words = [value]
                self.prefix = prefix
            }
        }

        static func < (a: Cidr, b: Cidr) -> Bool {
            if a.isV6 != b.isV6 { return !a.isV6 }
            for (x, y) in zip(a.words, b.words) where x != y { return x < y }
            return a.prefix < b.prefix
        }

        private static func isPlainNumber(_ text: String, maxDigits: Int) -> Bool {
            guard (1...maxDigits).contains(text.count), text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
            return text == "0" || !text.hasPrefix("0")
        }

        static func parseV4(_ text: String) -> Int? {
            let parts = text.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 4 else { return nil }
            var acc = 0
            for part in parts {
                guard isPlainNumber(part, maxDigits: 3), let octet = Int(part), octet <= 255 else { return nil }
                acc = (acc << 8) | octet
            }
            return acc
        }

        private static func parseHextets(_ tokens: [String], allowEmbeddedV4: Bool) -> [Int]? {
            var groups: [Int] = []
            for (i, token) in tokens.enumerated() {
                if token.contains(".") {
                    guard allowEmbeddedV4, i == tokens.count - 1, let v4 = parseV4(token) else { return nil }
                    groups.append((v4 >> 16) & 0xffff)
                    groups.append(v4 & 0xffff)
                    continue
                }
                guard (1...4).contains(token.count), token.allSatisfy(\.isHexDigit), let value = Int(token, radix: 16) else { return nil }
                groups.append(value)
            }
            return groups
        }

        static func parseV6(_ text: String) -> [Int]? {
            guard text.contains(":"), !text.contains(":::") else { return nil }
            if (text.hasPrefix(":") && !text.hasPrefix("::")) || (text.hasSuffix(":") && !text.hasSuffix("::")) { return nil }
            let halves = text.components(separatedBy: "::")
            guard halves.count <= 2 else { return nil }
            let compressed = halves.count == 2
            let leftTokens = halves[0].isEmpty ? [] : halves[0].components(separatedBy: ":")
            let rightTokens = compressed && !halves[1].isEmpty ? halves[1].components(separatedBy: ":") : []
            guard let left = parseHextets(leftTokens, allowEmbeddedV4: !compressed),
                  let right = parseHextets(rightTokens, allowEmbeddedV4: compressed) else { return nil }
            if compressed {
                let missing = 8 - (left.count + right.count)
                guard missing >= 1 else { return nil }
                return left + Array(repeating: 0, count: missing) + right
            }
            return left.count == 8 ? left : nil
        }

        static func formatV4(_ value: Int) -> String {
            "\((value >> 24) & 0xff).\((value >> 16) & 0xff).\((value >> 8) & 0xff).\(value & 0xff)"
        }

        static func formatV6(_ groups: [Int]) -> String {
            var bestStart = -1, bestLen = 0, curStart = -1, curLen = 0
            for i in 0..<8 {
                if groups[i] == 0 {
                    if curStart == -1 { curStart = i; curLen = 1 } else { curLen += 1 }
                    if curLen > bestLen { bestStart = curStart; bestLen = curLen }
                } else {
                    curStart = -1; curLen = 0
                }
            }
            let hex = { (slice: ArraySlice<Int>) in slice.map { String($0, radix: 16) }.joined(separator: ":") }
            if bestLen < 2 { return hex(groups[...]) }
            return "\(hex(groups[..<bestStart]))::\(hex(groups[(bestStart + bestLen)...]))"
        }
    }
}

// MARK: - View

struct FirewallModuleView: View {
    @Environment(RemoteAPIClient.self) private var apiClient
    @Environment(AppLanguageManager.self) private var languageManager
    @Binding var selection: NavigationItem?

    private struct DraftRule: Identifiable, Equatable {
        let id = UUID()
        var rule: FirewallRule
    }

    struct RuleEditorState: Identifiable {
        let id = UUID()
        var targetId: UUID?
        var enabled: Bool
        var action: String
        var proto: String
        var sourcesText: String
        var portsText: String
        var description: String
        var error: String?
    }

    @State private var saved: FirewallStatus?
    @State private var draftRules: [DraftRule] = []
    @State private var isBusy = true
    @State private var isConflict = false
    @State private var errorCode: String?
    @State private var showApplied = false
    @State private var editor: RuleEditorState?
    @State private var showingDisableConfirm = false

    private var draftPolicy: FirewallPolicy? {
        guard let saved else { return nil }
        return FirewallPolicy(enabled: saved.policy.enabled, rules: draftRules.map(\.rule))
    }

    private var isDirty: Bool {
        guard let saved, let draftPolicy else { return false }
        return draftPolicy != saved.policy
    }

    private var editingLocked: Bool { isBusy || isConflict }

    var body: some View {
        ZStack {
            List {
                if let errorCode {
                    errorSection(errorCode)
                }

                if let saved {
                    statusSection(saved)
                    rulesSection(saved)
                    if isDirty || isConflict || !saved.policy.enabled || !saved.inSync || showApplied {
                        applySection(saved)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .tint(Color("AccentColor"))
            .animation(.default, value: draftRules)

            if saved == nil && isBusy {
                LoadingView()
            }
        }
        .navigationTitle(languageManager.t("sidebar.firewall"))
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    Task { await reload() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(isBusy || (isDirty && !isConflict))

                if saved != nil {
                    Button {
                        openEditor(for: nil)
                    } label: {
                        Image(systemName: "plus")
                    }
                    .disabled(editingLocked || draftRules.count >= FirewallParser.maxRules)
                }
            }
        }
        .refreshable {
            guard !isDirty || isConflict else { return }
            await reload()
        }
        .onAppear {
            guard !isDirty, !isBusy || saved == nil else { return }
            Task { await reload() }
        }
        .sheet(item: $editor) { state in
            FirewallRuleEditorView(state: state, errorMessage: errorMessage(for:)) { rule in
                commit(rule, targetId: state.targetId)
            }
        }
        .alert(languageManager.t("firewall.disableNow"), isPresented: $showingDisableConfirm) {
            Button(languageManager.t("firewall.disableNow"), role: .destructive) {
                Task { await setPolicyEnabled(false) }
            }
            Button(languageManager.t("common.cancel"), role: .cancel) { }
        } message: {
            Text(languageManager.t("firewall.disableConfirm"))
        }
    }

    // MARK: Sections

    private func errorSection(_ code: String) -> some View {
        Section {
            Label {
                Text(errorMessage(for: code))
                    .font(.subheadline)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            .padding(.vertical, 4)

            if ["setup_required", "permission_denied", "upgrade_required"].contains(code) {
                Button {
                    Task { await reload(install: true) }
                } label: {
                    HStack {
                        Label(languageManager.t("firewall.install"), systemImage: "square.and.arrow.down")
                        Spacer()
                        if isBusy { ProgressView() }
                    }
                }
                .disabled(isBusy)
            } else if saved == nil {
                Button(languageManager.t("common.retry")) {
                    Task { await reload() }
                }
                .disabled(isBusy)
            }
        }
    }

    private func statusSection(_ saved: FirewallStatus) -> some View {
        Section {
            HStack(spacing: 12) {
                statusTile(
                    label: languageManager.t("firewall.system"),
                    value: languageManager.t(saved.pfEnabled ? "firewall.enabled" : "firewall.disabled"),
                    color: saved.pfEnabled ? .green : .secondary
                )
                statusTile(
                    label: languageManager.t("firewall.rules"),
                    value: "\(languageManager.t(saved.policy.enabled ? "firewall.enabled" : "firewall.disabled")) · \(languageManager.t(saved.inSync ? "firewall.synced" : "firewall.drift"))",
                    color: !saved.policy.enabled ? .secondary : (saved.inSync ? .green : .orange)
                )
            }
            .padding(.vertical, 4)

            if !saved.attached {
                Label(languageManager.t("firewall.missing"), systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }

            Button(role: saved.policy.enabled ? .destructive : nil) {
                if saved.policy.enabled {
                    showingDisableConfirm = true
                } else {
                    Task { await setPolicyEnabled(true) }
                }
            } label: {
                HStack {
                    Label(
                        languageManager.t(saved.policy.enabled ? "firewall.disableNow" : "firewall.enableNow"),
                        systemImage: saved.policy.enabled ? "shield.slash" : "checkmark.shield"
                    )
                    Spacer()
                    if isBusy { ProgressView() }
                }
            }
            .disabled(isBusy || isConflict || (!saved.policy.enabled && !saved.attached))
        }
    }

    private func statusTile(label: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(value)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func rulesSection(_ saved: FirewallStatus) -> some View {
        Section {
            if draftRules.isEmpty {
                Text(languageManager.t("firewall.empty"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(draftRules.enumerated()), id: \.element.id) { index, entry in
                    ruleRow(entry, index: index)
                }
            }
        } header: {
            Text(languageManager.t("firewall.rules"))
        } footer: {
            Text(languageManager.t("firewall.orderHint"))
        }
    }

    private func ruleRow(_ entry: DraftRule, index: Int) -> some View {
        let rule = entry.rule
        let isAllow = rule.action == "allow"
        return HStack(alignment: .top, spacing: 12) {
            Text("\(index + 1)")
                .font(.system(.caption, design: .monospaced).weight(.bold))
                .foregroundStyle(.secondary)
                .frame(minWidth: 18)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(languageManager.t(isAllow ? "firewall.allow" : "firewall.deny"))
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background((isAllow ? Color.green : Color.red).opacity(0.14))
                        .foregroundStyle(isAllow ? Color.green : Color.red)
                        .clipShape(Capsule())
                    Text(rule.proto.uppercased())
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(rule.ports == "*" ? languageManager.t("firewall.any") : rule.ports)
                        .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                        .foregroundStyle(Color("AccentColor"))
                        .lineLimit(1)
                }

                Text("\(languageManager.t("firewall.sources")): \(rule.sources.first == "any" ? languageManager.t("firewall.any") : rule.sources.joined(separator: ", "))")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)

                if !rule.description.isEmpty {
                    Text(rule.description)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Toggle("", isOn: Binding(
                get: { rule.enabled },
                set: { newValue in updateRule(entry.id) { $0.enabled = newValue } }
            ))
            .labelsHidden()
            .disabled(editingLocked)
        }
        .opacity(rule.enabled ? 1 : 0.5)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            if !editingLocked { openEditor(for: entry) }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                draftRules.removeAll { $0.id == entry.id }
                showApplied = false
            } label: {
                Label(languageManager.t("common.delete"), systemImage: "trash")
            }
            .disabled(editingLocked)

            Button {
                openEditor(for: entry)
            } label: {
                Label(languageManager.t("common.edit"), systemImage: "pencil")
            }
            .tint(.orange)
            .disabled(editingLocked)
        }
        .contextMenu {
            Button {
                move(entry.id, by: -1)
            } label: {
                Label(languageManager.t("firewall.up"), systemImage: "arrow.up")
            }
            .disabled(editingLocked || index == 0)

            Button {
                move(entry.id, by: 1)
            } label: {
                Label(languageManager.t("firewall.down"), systemImage: "arrow.down")
            }
            .disabled(editingLocked || index == draftRules.count - 1)

            Button {
                openEditor(for: entry)
            } label: {
                Label(languageManager.t("common.edit"), systemImage: "pencil")
            }
            .disabled(editingLocked)

            Button(role: .destructive) {
                draftRules.removeAll { $0.id == entry.id }
                showApplied = false
            } label: {
                Label(languageManager.t("common.delete"), systemImage: "trash")
            }
            .disabled(editingLocked)
        }
    }

    private func applySection(_ saved: FirewallStatus) -> some View {
        Section {
            if showApplied {
                Label(languageManager.t("common.saveSuccess"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }

            Button {
                Task { await apply(draftPolicy) }
            } label: {
                HStack {
                    Label(languageManager.t("firewall.apply"), systemImage: "checkmark.shield")
                    Spacer()
                    if isBusy { ProgressView() }
                }
            }
            .disabled(isBusy || isConflict || (!isDirty && saved.inSync) || (saved.policy.enabled && !saved.attached))

            if isDirty || isConflict {
                Button(role: .destructive) {
                    if isConflict {
                        Task { await reload() }
                    } else {
                        draftRules = saved.policy.rules.map { DraftRule(rule: $0) }
                        errorCode = nil
                        showApplied = false
                    }
                } label: {
                    Label(
                        languageManager.t(isConflict ? "firewall.reload" : "firewall.discard"),
                        systemImage: "arrow.uturn.backward"
                    )
                }
                .disabled(isBusy)
            }
        } footer: {
            if isDirty {
                Text(languageManager.t("firewall.pending"))
            }
        }
    }

    // MARK: Actions

    private func openEditor(for entry: DraftRule?) {
        let rule = entry?.rule ?? FirewallRule.blank()
        editor = RuleEditorState(
            targetId: entry?.id,
            enabled: rule.enabled,
            action: rule.action,
            proto: rule.proto,
            sourcesText: rule.sources.joined(separator: "\n"),
            portsText: rule.ports,
            description: rule.description
        )
    }

    private func commit(_ rule: FirewallRule, targetId: UUID?) {
        if let targetId {
            updateRule(targetId) { $0 = rule }
        } else {
            draftRules.append(DraftRule(rule: rule))
            showApplied = false
            if !isConflict { errorCode = nil }
        }
    }

    private func updateRule(_ id: UUID, _ change: (inout FirewallRule) -> Void) {
        guard let index = draftRules.firstIndex(where: { $0.id == id }) else { return }
        change(&draftRules[index].rule)
        showApplied = false
        if !isConflict { errorCode = nil }
    }

    private func move(_ id: UUID, by offset: Int) {
        guard let index = draftRules.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard draftRules.indices.contains(target) else { return }
        draftRules.swapAt(index, target)
        showApplied = false
        if !isConflict { errorCode = nil }
    }

    private func setPolicyEnabled(_ enabled: Bool) async {
        guard var policy = draftPolicy else { return }
        policy.enabled = enabled
        await apply(policy)
    }

    private func load(_ status: FirewallStatus, applied: Bool) {
        saved = status
        draftRules = status.policy.rules.map { DraftRule(rule: $0) }
        isConflict = false
        errorCode = nil
        showApplied = applied
    }

    private func fail(_ error: Error) {
        let code = (error as? FirewallRequestError)?.code ?? "unavailable"
        errorCode = code
        if code == "conflict" { isConflict = true }
        showApplied = false
    }

    private func reload(install: Bool = false) async {
        isBusy = true
        errorCode = nil
        showApplied = false
        do {
            let status = try await apiClient.firewallRequest(method: install ? "POST" : "GET")
            load(status, applied: false)
        } catch {
            fail(error)
        }
        isBusy = false
    }

    private func apply(_ policy: FirewallPolicy?) async {
        guard let saved, let policy else { return }
        isBusy = true
        errorCode = nil
        showApplied = false
        do {
            let status = try await apiClient.firewallRequest(
                method: "PUT",
                body: FirewallApplyRequest(revision: saved.revision, policy: policy)
            )
            load(status, applied: true)
        } catch {
            fail(error)
        }
        isBusy = false
    }

    private func errorMessage(for code: String) -> String {
        switch code {
        case "unauthorized", "forbidden": return languageManager.t("firewall.accessDenied")
        case "setup_required": return languageManager.t("firewall.setup")
        case "permission_denied": return languageManager.t("firewall.permissionDenied")
        case "upgrade_required": return languageManager.t("firewall.upgrade")
        case "conflict": return languageManager.t("firewall.conflict")
        case "management_access": return languageManager.t("firewall.blocked")
        case "request_size", "rule_limit": return languageManager.t("firewall.limit")
        case "not_supported": return languageManager.t("firewall.notSupported")
        case "invalid_request", "unsupported_media_type", "policy", "rule", "port", "sources", "source_address":
            return languageManager.t("firewall.invalid")
        default: return languageManager.t("firewall.unavailable")
        }
    }
}

// MARK: - Rule editor

struct FirewallRuleEditorView: View {
    @Environment(AppLanguageManager.self) private var languageManager
    @Environment(\.dismiss) private var dismiss

    @State var state: FirewallModuleView.RuleEditorState
    let errorMessage: (String) -> String
    let onCommit: (FirewallRule) -> Void

    var body: some View {
        NavigationStack {
            Form {
                if let error = state.error {
                    Section {
                        Label(errorMessage(error), systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.subheadline)
                    }
                }

                Section {
                    Toggle(languageManager.t("firewall.enabled"), isOn: binding(\.enabled))
                        .tint(Color("AccentColor"))
                    Picker(languageManager.t("firewall.action"), selection: binding(\.action)) {
                        Text(languageManager.t("firewall.allow")).tag("allow")
                        Text(languageManager.t("firewall.deny")).tag("deny")
                    }
                    Picker(languageManager.t("firewall.protocol"), selection: binding(\.proto)) {
                        Text("TCP").tag("tcp")
                        Text("UDP").tag("udp")
                        Text("TCP/UDP").tag("tcp/udp")
                    }
                }

                Section {
                    TextField("192.0.2.7, 2001:db8::/64", text: binding(\.sourcesText), axis: .vertical)
                        .lineLimit(3...8)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)
                } header: {
                    Text(languageManager.t("firewall.sources"))
                } footer: {
                    Text(languageManager.t("firewall.sourceHint"))
                }

                Section {
                    LabeledContent(languageManager.t("firewall.destination"), value: languageManager.t("firewall.host"))
                    TextField("80, 443, 8000-8010", text: binding(\.portsText))
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.numbersAndPunctuation)
                } header: {
                    Text(languageManager.t("firewall.ports"))
                } footer: {
                    Text(languageManager.t("firewall.portHint"))
                }

                Section(languageManager.t("firewall.description")) {
                    TextField(languageManager.t("firewall.description"), text: binding(\.description))
                        .onChange(of: state.description) { _, newValue in
                            if newValue.count > FirewallParser.maxDescriptionLength {
                                state.description = String(newValue.prefix(FirewallParser.maxDescriptionLength))
                            }
                        }
                }
            }
            .navigationTitle(languageManager.t(state.targetId == nil ? "firewall.add" : "common.edit"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: submit) {
                        Image(systemName: "checkmark").fontWeight(.bold)
                    }
                }
            }
        }
    }

    private func binding<T>(_ keyPath: WritableKeyPath<FirewallModuleView.RuleEditorState, T>) -> Binding<T> {
        Binding(
            get: { state[keyPath: keyPath] },
            set: {
                state[keyPath: keyPath] = $0
                state.error = nil
            }
        )
    }

    private func submit() {
        switch FirewallParser.parseRule(
            enabled: state.enabled,
            action: state.action,
            proto: state.proto,
            sourcesText: state.sourcesText,
            portsText: state.portsText,
            description: state.description
        ) {
        case .success(let rule):
            onCommit(rule)
            dismiss()
        case .failure(let error):
            state.error = error.code
        }
    }
}

#Preview {
    NavigationStack {
        FirewallModuleView(selection: .constant(.firewall))
            .environment(RemoteAPIClient())
            .environment(AppLanguageManager())
    }
}
