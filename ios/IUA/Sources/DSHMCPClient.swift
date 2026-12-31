import AgentCore
import DSHBridge
import Foundation
import Observation

/// Configuration for one user-added Streamable HTTP / JSON-RPC MCP server mounted into local DSH.
struct MCPServerConfig: Codable, Identifiable, Equatable, Sendable {
  var id: String = UUID().uuidString.lowercased()
  var name: String
  var url: String
  var enabled: Bool = true
  var bearerTokenAccount: String?
  var discoveredToolCount: Int = 0
  var lastStatus: String = "未连接"
}

struct MCPDiscoveredTool: Sendable {
  let serverID: String
  let serverName: String
  let originalName: String
  let exposedName: String
  let description: String
  let parameters: [String: AnySendable]
}

struct MobileSkillRecord: Codable, Identifiable, Equatable, Sendable {
  var id: String { name }
  var name: String
  var description: String
  var content: String
}

/// Manages local iOS sandbox Workspace files (`Documents/IUAWorkspace`), mobile Skills,
/// and remote Streamable-HTTP MCP Servers bridged into DeepSeek Harness `ctx.tools`.
@MainActor
@Observable
final class DSHExtensionHub {
  static let shared = DSHExtensionHub()

  var mcpServers: [MCPServerConfig] = []
  var discoveredMCPTools: [MCPDiscoveredTool] = []
  var skills: [MobileSkillRecord] = []
  var iphoneDevicePluginEnabled: Bool =
    UserDefaults.standard.object(forKey: "dsh.plugin.iphoneDevice") as? Bool ?? true

  private static let mcpStorageKey = "dsh.mcpServers.v1"
  private static let skillsStorageKey = "dsh.mobileSkills.v1"

  static var workspaceDirectory: URL {
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
      ?? URL.applicationSupportDirectory
    let ws = docs.appendingPathComponent("IUAWorkspace", isDirectory: true)
    try? FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
    return ws
  }

  private init() {
    loadPersisted()
  }

  func setIPhoneDevicePluginEnabled(_ enabled: Bool) {
    iphoneDevicePluginEnabled = enabled
    UserDefaults.standard.set(enabled, forKey: "dsh.plugin.iphoneDevice")
  }

  private func loadPersisted() {
    if let data = UserDefaults.standard.data(forKey: Self.mcpStorageKey),
      let list = try? JSONDecoder().decode([MCPServerConfig].self, from: data)
    {
      mcpServers = list
    }
    if let data = UserDefaults.standard.data(forKey: Self.skillsStorageKey),
      let list = try? JSONDecoder().decode([MobileSkillRecord].self, from: data)
    {
      skills = list
    }
  }

  func persistMCPServers() {
    if let data = try? JSONEncoder().encode(mcpServers) {
      UserDefaults.standard.set(data, forKey: Self.mcpStorageKey)
    }
  }

  func persistSkills() {
    if let data = try? JSONEncoder().encode(skills) {
      UserDefaults.standard.set(data, forKey: Self.skillsStorageKey)
    }
  }

  func addMCPServer(name: String, url: String, bearerToken: String) async {
    let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanName.isEmpty, !cleanURL.isEmpty else { return }
    let id = UUID().uuidString.lowercased()
    var tokenAccount: String?
    let tok = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
    if !tok.isEmpty {
      let acct = "iua.mcp.\(id)"
      try? Credential.update(tok, account: acct)
      tokenAccount = acct
    }
    let cfg = MCPServerConfig(id: id, name: cleanName, url: cleanURL, enabled: true, bearerTokenAccount: tokenAccount)
    mcpServers.append(cfg)
    persistMCPServers()
    await refreshMCPTools(serverID: id)
  }

  func removeMCPServer(id: String) {
    if let srv = mcpServers.first(where: { $0.id == id }), let acct = srv.bearerTokenAccount {
      try? Credential.update("", account: acct)
    }
    mcpServers.removeAll { $0.id == id }
    discoveredMCPTools.removeAll { $0.serverID == id }
    persistMCPServers()
  }

  func toggleMCPServer(id: String, enabled: Bool) async {
    guard let idx = mcpServers.firstIndex(where: { $0.id == id }) else { return }
    mcpServers[idx].enabled = enabled
    persistMCPServers()
    if enabled {
      await refreshMCPTools(serverID: id)
    } else {
      discoveredMCPTools.removeAll { $0.serverID == id }
      mcpServers[idx].lastStatus = "已停用"
      persistMCPServers()
    }
  }

  func refreshAllMCPServers() async {
    for srv in mcpServers where srv.enabled {
      await refreshMCPTools(serverID: srv.id)
    }
  }

  func refreshMCPTools(serverID: String) async {
    guard let idx = mcpServers.firstIndex(where: { $0.id == serverID }) else { return }
    let srv = mcpServers[idx]
    guard srv.enabled, let endpoint = URL(string: srv.url) else { return }
    let token = srv.bearerTokenAccount.flatMap { Credential.load(account: $0) } ?? ""
    mcpServers[idx].lastStatus = "连接中…"
    do {
      let tools = try await Self.fetchMCPToolList(server: srv, endpoint: endpoint, token: token)
      discoveredMCPTools.removeAll { $0.serverID == serverID }
      discoveredMCPTools.append(contentsOf: tools)
      if let curIdx = mcpServers.firstIndex(where: { $0.id == serverID }) {
        mcpServers[curIdx].discoveredToolCount = tools.count
        mcpServers[curIdx].lastStatus = "已连接（\(tools.count) 工具）"
        persistMCPServers()
      }
    } catch {
      if let curIdx = mcpServers.firstIndex(where: { $0.id == serverID }) {
        mcpServers[curIdx].lastStatus = "连接失败：\(error.localizedDescription)"
        persistMCPServers()
      }
    }
  }

  func mcpHarnessToolSpecs() -> [HarnessToolSpec] {
    discoveredMCPTools.map { t in
      HarnessToolSpec(
        name: t.exposedName,
        description: "[MCP:\(t.serverName)] \(t.description)",
        parameters: t.parameters
      )
    }
  }

  func callMCPToolIfMatched(name: String, argumentsJSON: String) async -> HarnessToolOutcome? {
    guard let tool = discoveredMCPTools.first(where: { $0.exposedName == name }),
      let srv = mcpServers.first(where: { $0.id == tool.serverID && $0.enabled }),
      let endpoint = URL(string: srv.url)
    else { return nil }
    let token = srv.bearerTokenAccount.flatMap { Credential.load(account: $0) } ?? ""
    do {
      let argsObj = (argumentsJSON.data(using: .utf8).flatMap {
        try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
      }) ?? [:]
      let output = try await Self.invokeMCPTool(
        endpoint: endpoint, token: token, toolName: tool.originalName, arguments: argsObj)
      return HarnessToolOutcome(output: output, isError: false)
    } catch {
      return HarnessToolOutcome(output: "MCP 调用失败：\(error.localizedDescription)", isError: true)
    }
  }

  // MARK: - Skills

  func saveSkill(name: String, description: String, content: String) {
    let clean = name.lowercased()
      .replacingOccurrences(of: " ", with: "-")
      .filter { $0.isLetter || $0.isNumber || $0 == "-" }
    guard !clean.isEmpty, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    let rec = MobileSkillRecord(
      name: clean,
      description: description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? clean : description,
      content: content
    )
    if let idx = skills.firstIndex(where: { $0.name == clean }) {
      skills[idx] = rec
    } else {
      skills.append(rec)
    }
    persistSkills()
  }

  func deleteSkill(name: String) {
    skills.removeAll { $0.name == name }
    persistSkills()
  }

  func skillsPayload() -> [[String: String]] {
    skills.map { ["name": $0.name, "description": $0.description, "content": $0.content] }
  }

  // MARK: - Workspace Files

  struct WorkspaceFileItem: Identifiable, Equatable {
    let id: String
    let name: String
    let url: URL
    let size: Int
    let isDirectory: Bool
    let modifiedAt: Date
  }

  func listWorkspaceFiles() -> [WorkspaceFileItem] {
    let root = Self.workspaceDirectory
    guard let urls = try? FileManager.default.contentsOfDirectory(
      at: root,
      includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey, .contentModificationDateKey],
      options: [.skipsHiddenFiles]
    ) else { return [] }
    return urls.compactMap { url in
      let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey, .contentModificationDateKey])
      return WorkspaceFileItem(
        id: url.path,
        name: url.lastPathComponent,
        url: url,
        size: vals?.fileSize ?? 0,
        isDirectory: vals?.isDirectory ?? false,
        modifiedAt: vals?.contentModificationDate ?? .distantPast
      )
    }
    .sorted { $0.modifiedAt > $1.modifiedAt }
  }

  // MARK: - Streamable HTTP MCP JSON-RPC

  private static func postJSONRPC(
    endpoint: URL,
    token: String,
    sessionID: String?,
    method: String,
    params: [String: Any],
    id: Int
  ) async throws -> ([String: Any], String?) {
    var req = URLRequest(url: endpoint, timeoutInterval: 15)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    if !token.isEmpty {
      req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
    if let sessionID, !sessionID.isEmpty {
      req.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
    }
    let body: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
    req.httpBody = try JSONSerialization.data(withJSONObject: body)
    let (data, resp) = try await URLSession.shared.data(for: req)
    guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
      let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
      throw DeviceIssue("HTTP \(code)")
    }
    let newSid = http.value(forHTTPHeaderField: "Mcp-Session-Id") ?? sessionID
    if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      return (obj, newSid)
    }
    // Parse SSE `data: {...}` fallback for Streamable HTTP servers
    let text = String(data: data, encoding: .utf8) ?? ""
    for line in text.split(separator: "\n") {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.hasPrefix("data:") {
        let jsonStr = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        if let d = jsonStr.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        {
          return (obj, newSid)
        }
      }
    }
    throw DeviceIssue("无法解析 MCP 响应")
  }

  private static func fetchMCPToolList(
    server: MCPServerConfig,
    endpoint: URL,
    token: String
  ) async throws -> [MCPDiscoveredTool] {
    let (_, sid) = try await postJSONRPC(
      endpoint: endpoint, token: token, sessionID: nil,
      method: "initialize",
      params: [
        "protocolVersion": "2025-06-18",
        "capabilities": [:],
        "clientInfo": ["name": "IUA-DSH-iOS", "version": "1.0"],
      ],
      id: 1
    )
    let (listResp, _) = try await postJSONRPC(
      endpoint: endpoint, token: token, sessionID: sid,
      method: "tools/list", params: [:], id: 2
    )
    let toolsRaw = ((listResp["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
    let prefix = server.name.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "_" }
    let safePrefix = prefix.isEmpty ? "mcp" : prefix
    return toolsRaw.compactMap { item in
      guard let origName = item["name"] as? String else { return nil }
      let desc = (item["description"] as? String) ?? origName
      let schema = (item["inputSchema"] as? [String: Any]) ?? [:]
      let props = (schema["properties"] as? [String: Any]) ?? [:]
      let reqSet = Set((schema["required"] as? [String]) ?? [])
      var params: [String: AnySendable] = [:]
      for (k, v) in props {
        if var dict = v as? [String: Any] {
          if reqSet.contains(k) { dict["required"] = true }
          params[k] = AnySendable(dict)
        }
      }
      return MCPDiscoveredTool(
        serverID: server.id,
        serverName: server.name,
        originalName: origName,
        exposedName: "mcp_\(safePrefix)_\(origName)",
        description: desc,
        parameters: params
      )
    }
  }

  private static func invokeMCPTool(
    endpoint: URL,
    token: String,
    toolName: String,
    arguments: [String: Any]
  ) async throws -> String {
    let (_, sid) = try await postJSONRPC(
      endpoint: endpoint, token: token, sessionID: nil,
      method: "initialize",
      params: [
        "protocolVersion": "2025-06-18",
        "capabilities": [:],
        "clientInfo": ["name": "IUA-DSH-iOS", "version": "1.0"],
      ],
      id: 1
    )
    let (res, _) = try await postJSONRPC(
      endpoint: endpoint, token: token, sessionID: sid,
      method: "tools/call",
      params: ["name": toolName, "arguments": arguments],
      id: 2
    )
    if let err = res["error"] as? [String: Any], let msg = err["message"] as? String {
      throw DeviceIssue(msg)
    }
    let result = (res["result"] as? [String: Any]) ?? [:]
    let content = (result["content"] as? [[String: Any]]) ?? []
    let texts = content.compactMap { $0["text"] as? String }
    return texts.isEmpty ? "已执行 \(toolName)" : texts.joined(separator: "\n")
  }
}
