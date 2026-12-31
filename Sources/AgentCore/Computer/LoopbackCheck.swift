import Darwin
import Foundation

/// A manual transport check. Never start a VPN or connect to device services.
public enum LoopbackCheck {
  public enum Result: Sendable, Equatable {
    case noTunnelRoute, reflected, simulatorOnly
    case failed(Stage, errno: Int32? = nil)

    public var summary: String {
      switch self {
      case .noTunnelRoute: return "没有找到通往本地回环地址的唯一 VPN 接口。未发起 TCP 连接。"
      case .reflected: return "本次 TCP 回环通过。尚未验证设备授权、截图和点击。"
      case .simulatorOnly: return "模拟器本地自检通过。未测试本机回环隧道。"
      case .failed(let stage, let code):
        return stage.rawValue + (code.map { "（errno \($0)）" } ?? "")
      }
    }
  }

  public enum Stage: String, Sendable {
    case routeSocket = "无法创建路由查询套接字"
    case routeConnect = "路由查询失败"
    case routeAddress = "无法读取路由源地址"
    case listenerSocket = "无法创建监听套接字"
    case clientSocket = "无法创建客户端套接字"
    case bindInterface = "绑定网络接口失败"
    case bindListener = "绑定监听地址失败"
    case listen = "启动监听失败"
    case listenerAddress = "无法读取监听端口"
    case bindClient = "绑定客户端地址失败"
    case nonblocking = "无法启用非阻塞模式"
    case connectStart = "TCP 连接请求立即失败"
    case connectWait = "等待 TCP 连接时发生系统错误"
    case connectTimeout = "TCP 客户端未在时限内连上"
    case connectStatus = "无法读取 TCP 连接状态"
    case connectFailed = "TCP 异步连接失败"
    case listenerWait = "等待本机入站连接时发生系统错误"
    case listenerTimeout = "TCP 客户端已连上，但本机监听端在时限内未收到连接"
    case clientClosed = "本机收到入站连接前，客户端连接已关闭"
    case clientError = "本机收到入站连接前，客户端发生错误"
    case unexpectedData = "本机尚未发送随机值，客户端已收到数据"
    case accept = "本机接收入站连接失败"
    case sourceAddress = "入站连接的源地址不匹配"
    case clientAddress = "无法读取客户端端口"
    case sourcePort = "入站连接的源端口不匹配"
    case configureSend = "配置发送套接字失败"
    case send = "发送随机值失败"
    case shortSend = "随机值未完整发送"
    case receiveWait = "等待随机值时发生系统错误"
    case receiveTimeout = "未在时限内收到完整随机值"
    case receiveClosed = "收到完整随机值前连接已关闭"
    case receive = "读取随机值失败"
    case mismatch = "收到的随机值不匹配"
  }

  public static func run(host: String = "10.7.0.1") async -> Result {
    let target = DirectLoopbackConfig.isAllowedLoopbackIP(host) ? host : "10.7.0.1"
    return await Task.detached(priority: .userInitiated) {
      #if targetEnvironment(simulator) || os(macOS)
        return selfTest()
      #else
        return checkTunnel(host: target)
      #endif
    }.value
  }

  private static func checkTunnel(host: String) -> Result {
    // Ask the kernel which IPv4 address it would use. No datagram is sent.
    var peer = endpoint(host, port: 9)
    let route = socket(AF_INET, SOCK_DGRAM, 0)
    guard route >= 0 else { return .failed(.routeSocket, errno: errno) }
    defer { close(route) }
    guard withAddress(&peer, { connect(route, $0, $1) }) == 0 else {
      return .failed(.routeConnect, errno: errno)
    }
    guard let local = localAddress(route) else { return .failed(.routeAddress, errno: errno) }
    guard let index = tunnelIndex(local.sin_addr) else { return .noTunnelRoute }
    return exchange(local: local.sin_addr, peer: peer.sin_addr, index: index)
  }

  private static func tunnelIndex(_ ip: in_addr) -> UInt32? {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0, let first else { return nil }
    defer { freeifaddrs(first) }
    var matches: [UInt32] = []
    for row in sequence(first: first, next: { $0.pointee.ifa_next }) {
      let item = row.pointee
      guard let addr = item.ifa_addr, addr.pointee.sa_family == AF_INET,
        item.ifa_flags & UInt32(IFF_UP) != 0, String(cString: item.ifa_name).hasPrefix("utun")
      else { continue }
      let value = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
      if value.s_addr == ip.s_addr { matches.append(if_nametoindex(item.ifa_name)) }
    }
    return matches.count == 1 && matches[0] != 0 ? matches[0] : nil
  }

  static func selfTest() -> Result {
    let ip = endpoint("127.0.0.1").sin_addr
    let result = exchange(local: ip, peer: ip, index: if_nametoindex("lo0"))
    return result == .reflected ? .simulatorOnly : result
  }

  private static func endpoint(_ host: String, port: UInt16 = 0) -> sockaddr_in {
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr(host)
    address.sin_port = port.bigEndian
    return address
  }

  private static func withAddress(
    _ address: inout sockaddr_in, _ body: (UnsafeMutablePointer<sockaddr>, socklen_t) -> Int32
  ) -> Int32 {
    withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
  }

  private static func localAddress(_ fd: Int32) -> sockaddr_in? {
    var address = sockaddr_in()
    let status = withAddress(&address) { ptr, size in
      var length = size
      return getsockname(fd, ptr, &length)
    }
    return status == 0 ? address : nil
  }

  // All connection stages share the original 2.5 second budget.
  private static func remaining(_ deadline: ContinuousClock.Instant) -> Int32 {
    let d = ContinuousClock.now.duration(to: deadline).components
    return Int32(max(0, d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000))
  }

  private static func wait(
    _ fd: Int32, events: Int32, until deadline: ContinuousClock.Instant,
    timeout: Stage, failure: Stage
  ) -> Result? {
    var p = pollfd(fd: fd, events: Int16(events), revents: 0)
    while true {
      let rc = poll(&p, 1, remaining(deadline))
      if rc < 0 && errno == EINTR { continue }
      if rc < 0 { return .failed(failure, errno: errno) }
      if rc == 0 { return .failed(timeout) }
      if p.revents & Int16(POLLNVAL) != 0 { return .failed(failure, errno: EBADF) }
      return nil
    }
  }

  // POLLOUT may also indicate a failed nonblocking connect. Read SO_ERROR.
  static func finishConnect(_ client: Int32, until deadline: ContinuousClock.Instant) -> Result? {
    if let error = wait(
      client, events: POLLOUT, until: deadline, timeout: .connectTimeout, failure: .connectWait)
    {
      return error
    }
    var status: Int32 = 0
    var size = socklen_t(MemoryLayout.size(ofValue: status))
    guard getsockopt(client, SOL_SOCKET, SO_ERROR, &status, &size) == 0 else {
      return .failed(.connectStatus, errno: errno)
    }
    return status == 0 ? nil : .failed(.connectFailed, errno: status)
  }

  static func waitForIncoming(
    listener: Int32, client: Int32, until deadline: ContinuousClock.Instant
  ) -> Result? {
    var fds = [listener, client].map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
    while true {
      let rc = poll(&fds, 2, remaining(deadline))
      if rc < 0 && errno == EINTR { continue }
      if rc < 0 { return .failed(.listenerWait, errno: errno) }
      if rc == 0 { return .failed(.listenerTimeout) }
      if fds[0].revents & Int16(POLLIN) != 0 { return nil }
      if fds[0].revents != 0 { return .failed(.listenerWait) }
      var byte: UInt8 = 0
      let n = recv(client, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
      if n == 0 { return .failed(.clientClosed) }
      if n > 0 { return .failed(.unexpectedData) }
      if errno == EINTR { continue }
      return .failed(.clientError, errno: errno)
    }
  }

  #if DEBUG
    public static func localControl() async -> Result {
      await Task.detached { selfTest() }.value
    }
  #endif

  // Only our ephemeral listener can produce the random value. Neither a successful
  // TCP connect to a proxy nor a normal connection to localhost is a tunnel pass.
  private static func exchange(local: in_addr, peer: in_addr, index: UInt32) -> Result {
    let listener = socket(AF_INET, SOCK_STREAM, 0)
    guard listener >= 0 else { return .failed(.listenerSocket, errno: errno) }
    defer { close(listener) }
    let client = socket(AF_INET, SOCK_STREAM, 0)
    guard client >= 0 else { return .failed(.clientSocket, errno: errno) }
    defer { close(client) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr = local
    var interface = index
    guard index > 0 else { return .failed(.bindInterface) }
    guard setsockopt(client, IPPROTO_IP, IP_BOUND_IF, &interface, 4) == 0 else {
      return .failed(.bindInterface, errno: errno)
    }
    guard withAddress(&address, { bind(listener, $0, $1) }) == 0 else {
      return .failed(.bindListener, errno: errno)
    }
    guard listen(listener, 1) == 0 else { return .failed(.listen, errno: errno) }
    guard var target = localAddress(listener), target.sin_port != 0 else {
      return .failed(.listenerAddress)
    }
    guard withAddress(&address, { bind(client, $0, $1) }) == 0 else {
      return .failed(.bindClient, errno: errno)
    }
    guard fcntl(client, F_SETFL, O_NONBLOCK) == 0, fcntl(listener, F_SETFL, O_NONBLOCK) == 0
    else { return .failed(.nonblocking, errno: errno) }
    target.sin_addr = peer
    #if DEBUG && os(iOS) && !targetEnvironment(simulator)
      // Correlate only this test socket with the local tunnel request log. No payload logging.
      let trace =
        peer.s_addr != local.s_addr
        && ProcessInfo.processInfo.arguments.contains("--check-vpn-loopback")
      if trace, let source = localAddress(client) {
        let ms = Int64(Date().timeIntervalSince1970 * 1000)
        let record =
          "IUA_TCP startMs=\(ms) srcPort=\(source.sin_port.bigEndian) dstPort=\(target.sin_port.bigEndian)\n"
        FileHandle.standardOutput.write(Data(record.utf8))
      }
    #endif
    let connectionDeadline = ContinuousClock.now + .milliseconds(2500)
    if withAddress(&target, { connect(client, $0, $1) }) != 0 {
      let code = errno
      guard code == EINPROGRESS else { return .failed(.connectStart, errno: code) }
      if let failure = finishConnect(client, until: connectionDeadline) { return failure }
    }
    #if DEBUG && os(iOS) && !targetEnvironment(simulator)
      if trace {
        let ms = Int64(Date().timeIntervalSince1970 * 1000)
        FileHandle.standardOutput.write(Data("IUA_TCP connectedMs=\(ms)\n".utf8))
      }
    #endif
    if let failure = waitForIncoming(listener: listener, client: client, until: connectionDeadline)
    {
      return failure
    }
    var source = sockaddr_in()
    let incoming = withAddress(&source) { ptr, size in
      var length = size
      return accept(listener, ptr, &length)
    }
    guard incoming >= 0 else { return .failed(.accept, errno: errno) }
    defer { close(incoming) }
    var enabled: Int32 = 1
    guard source.sin_addr.s_addr == peer.s_addr else { return .failed(.sourceAddress) }
    guard let clientEndpoint = localAddress(client) else {
      return .failed(.clientAddress, errno: errno)
    }
    guard source.sin_port == clientEndpoint.sin_port else { return .failed(.sourcePort) }
    guard setsockopt(incoming, SOL_SOCKET, SO_NOSIGPIPE, &enabled, 4) == 0 else {
      return .failed(.configureSend, errno: errno)
    }
    let token = Array(UUID().uuidString.utf8)
    let sent = token.withUnsafeBytes { send(incoming, $0.baseAddress, $0.count, MSG_DONTWAIT) }
    guard sent >= 0 else { return .failed(.send, errno: errno) }
    guard sent == token.count else { return .failed(.shortSend) }
    var bytes = [UInt8](repeating: 0, count: token.count)
    var offset = 0
    let deadline = ContinuousClock.now + .milliseconds(750)
    while offset < token.count {
      if let failure = wait(
        client, events: POLLIN, until: deadline, timeout: .receiveTimeout, failure: .receiveWait)
      {
        return failure
      }
      let n = bytes.withUnsafeMutableBytes {
        recv(client, $0.baseAddress?.advanced(by: offset), $0.count - offset, 0)
      }
      guard n >= 0 else { return .failed(.receive, errno: errno) }
      guard n > 0 else { return .failed(.receiveClosed) }
      offset += n
    }
    return bytes == token ? .reflected : .failed(.mismatch)
  }
}
