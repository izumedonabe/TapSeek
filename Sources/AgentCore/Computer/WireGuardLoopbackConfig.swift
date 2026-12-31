import CryptoKit
import Darwin
import Foundation

public enum LocalLoopbackTransportMode: String, Codable, Sendable, CaseIterable, Identifiable {
  case directLoopback
  case wireGuard

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .directLoopback: "本地环回直连"
    case .wireGuard: "内置 WireGuard 环回"
    }
  }

  public var summary: String {
    switch self {
    case .directLoopback:
      "直连系统 TUN 回环地址，无需配置 WireGuard 密钥。"
    case .wireGuard:
      "通过内置本地 WireGuard Peer 提供标准 WireGuard 节点接入。"
    }
  }
}

public struct DirectLoopbackConfig: Sendable, Equatable {
  public static let defaultHost = "10.7.0.1"
  public static let defaultRPPort: UInt16 = 49152

  public let host: String
  public let rpPort: UInt16

  public enum Issue: LocalizedError, Equatable {
    case invalidHost
    case invalidPort

    public var errorDescription: String? {
      switch self {
      case .invalidHost: "回环地址必须是本机或私网 IP（例如 10.7.0.1），禁止公网地址。"
      case .invalidPort: "配对端口须在 49152–65535 范围内。"
      }
    }
  }

  public init(host: String = Self.defaultHost, rpPort: Int = Int(Self.defaultRPPort)) throws {
    let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
    guard Self.isAllowedLoopbackIP(trimmed) else { throw Issue.invalidHost }
    guard let port = UInt16(exactly: rpPort), port >= 49152 else { throw Issue.invalidPort }
    self.host = trimmed
    self.rpPort = port
  }

  public static func isAllowedLoopbackIP(_ raw: String) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    var v4 = in_addr()
    if inet_pton(AF_INET, trimmed, &v4) == 1 {
      let hostOrder = UInt32(bigEndian: v4.s_addr)
      let a = (hostOrder >> 24) & 0xFF
      let b = (hostOrder >> 16) & 0xFF
      if hostOrder == 0 || hostOrder == 0xFFFF_FFFF || (a >= 224 && a <= 239) {
        return false
      }
      // 10.0.0.0/8, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16
      return a == 10
        || a == 127
        || (a == 169 && b == 254)
        || (a == 172 && (16...31).contains(b))
        || (a == 192 && b == 168)
    }
    var v6 = in6_addr()
    if inet_pton(AF_INET6, trimmed, &v6) == 1 {
      let bytes = withUnsafeBytes(of: &v6) { Array($0) }
      guard bytes.count == 16 else { return false }
      let isUnspecified = bytes.allSatisfy { $0 == 0 }
      let isMulticast = bytes[0] == 0xFF
      if isUnspecified || isMulticast { return false }
      let isLoopback = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
      let isULA = (bytes[0] & 0xFE) == 0xFC
      let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80
      return isLoopback || isULA || isLinkLocal
    }
    return false
  }
}

/// Matches the existing `wg-bridge-config.json` format and exports a standard WireGuard
/// client configuration (`[Interface]` / `[Peer]`) without any third-party proxy plugin syntax.
public struct WireGuardBridgeConfig: Sendable {
  public let serverPrivateKey: String
  public let clientPublicKey: String
  public let udpPort: UInt16
  public let rpPort: UInt16
  private let clientPrivateKey: String?
  fileprivate let serverPublicKey: String

  public enum Issue: LocalizedError {
    case file, port, key, mismatch, missingPrivateKey
    public var errorDescription: String? {
      switch self {
      case .file: "无法解析 wg-bridge-config.json。请检查文件格式和端口类型。"
      case .port: "UDP 端口须为 1025–65535，配对端口须为 49152–65535。"
      case .key: "WireGuard 密钥无效。请核对原配置。"
      case .mismatch: "WireGuard 客户端公钥与私钥不匹配。"
      case .missingPrivateKey: "缺少 WireGuard 客户端私钥。请保留已有节点配置。"
      }
    }
  }

  private struct Record: Decodable {
    let server_priv: String
    let client_pub: String
    let client_priv: String?
    let udp_port: Int?
    let rp_port: Int?
  }

  public init(json: Data, defaultUDP: Int = 51829, defaultRP: Int = 49152) throws {
    guard let record = try? JSONDecoder().decode(Record.self, from: json) else { throw Issue.file }
    try self.init(
      serverPrivate: record.server_priv, clientPrivate: record.client_priv,
      clientPublic: record.client_pub, udp: record.udp_port ?? defaultUDP,
      rp: record.rp_port ?? defaultRP)
  }

  public init(
    serverPrivate: String, clientPrivate: String?, clientPublic: String? = nil,
    udp: Int = 51829, rp: Int = 49152
  ) throws {
    guard let udp = UInt16(exactly: udp), udp > 1024, let rp = UInt16(exactly: rp), rp >= 49152
    else { throw Issue.port }
    func bytes(_ value: String) throws -> Data {
      guard let raw = Data(base64Encoded: value), raw.count == 32, raw.contains(where: { $0 != 0 }),
        raw.base64EncodedString() == value
      else { throw Issue.key }
      return raw
    }
    func publicKey(_ value: String) throws -> String {
      try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes(value))
        .publicKey.rawRepresentation.base64EncodedString()
    }
    let server = try publicKey(serverPrivate)
    let derived = try clientPrivate.map(publicKey)
    guard let client = clientPublic ?? derived, client != server else { throw Issue.key }
    _ = try bytes(client)
    if let derived, derived != client { throw Issue.mismatch }
    serverPrivateKey = serverPrivate
    clientPrivateKey = clientPrivate
    clientPublicKey = client
    serverPublicKey = server
    udpPort = udp
    rpPort = rp
  }

  private static let name = "TapSeek-LocalPeer"

  /// Exports a standard WireGuard `.conf` block for this local loopback peer.
  public func standardConfig(slot: Int = 0) throws -> String {
    guard (0...2).contains(slot) else { throw Issue.file }
    let node = slot == 0 ? Self.name : "TapSeek-Standby-\(slot)"
    guard let clientPrivateKey else { throw Issue.missingPrivateKey }
    return """
      # \(node)
      [Interface]
      PrivateKey = \(clientPrivateKey)
      Address = 10.7.\(slot).10/32
      MTU = 1280

      [Peer]
      PublicKey = \(serverPublicKey)
      AllowedIPs = 10.7.\(slot).1/32
      Endpoint = 127.0.0.1:\(udpPort)
      PersistentKeepalive = 5
      """
  }
}

/// Opt-in only. Each standby WireGuard peer uses an independent identity and local /32 route.
/// The app stores the private keys in a single device-only keychain item.
public enum WireGuardStandby {
  private struct Pair: Codable {
    let server: String
    let client: String
  }

  public static func generate() throws -> String {
    func key() -> String {
      Curve25519.KeyAgreement.PrivateKey().rawRepresentation.base64EncodedString()
    }
    let pairs = (1...2).map { _ in Pair(server: key(), client: key()) }
    return String(decoding: try JSONEncoder().encode(pairs), as: UTF8.self)
  }

  public static func routes(primary: WireGuardBridgeConfig, saved: String) throws -> [WireGuardBridgeConfig] {
    guard let pairs = try? JSONDecoder().decode([Pair].self, from: Data(saved.utf8)),
      pairs.count == 2 else { throw WireGuardBridgeConfig.Issue.file }
    var configs = [primary]
    for (i, pair) in pairs.enumerated() {
      let config = try WireGuardBridgeConfig(
        serverPrivate: pair.server, clientPrivate: pair.client, udp: 51830 + i, rp: Int(primary.rpPort))
      guard !configs.contains(where: { $0.udpPort == config.udpPort }) else {
        throw WireGuardBridgeConfig.Issue.port
      }
      configs.append(config)
    }
    guard Set(configs.flatMap { [$0.serverPublicKey, $0.clientPublicKey] }).count == 6 else {
      throw WireGuardBridgeConfig.Issue.key
    }
    return configs
  }

  /// Try each unused node once. The last entry always gets the full recovery budget.
  public static func order(last: Int?, live: Int?, enabled: Bool) -> [Int] {
    guard enabled else { return [0] }
    let first = live ?? (last.map { (0...2).contains($0) ? ($0 + 1) % 3 : 0 } ?? 0)
    switch first {
    case 1: return [1, 2, 0]
    case 2: return [2, 1, 0]
    default: return [0, 1, 2, 0]
    }
  }
}
