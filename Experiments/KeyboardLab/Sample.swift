import Foundation

// Synthetic data only. Never store user text or read the host's document.
struct Sample: Codable, Equatable {
    let id: UUID
    let issued: Date
    let text: String

    init() {
        id = UUID()
        issued = Date()
        #if targetEnvironment(simulator)
        if let port = ProcessInfo.processInfo.environment["IUA_TEST_PORT"].flatMap(UInt16.init), port > 1024,
           let path = ProcessInfo.processInfo.environment["IUA_TEST_PATH"], UUID(uuidString: path) != nil {
            text = "http://127.0.0.1:\(port)/\(path)"
            return
        }
        #endif
        text = "中文，Cafe\u{301} 👩🏽‍💻 Apple Intelligence " + id.uuidString.prefix(6)
    }

    static var url: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.site.izumedonabe.inputlab")?.appendingPathComponent("sample.json")
    }
    static func current() -> Sample? {
        guard let url, let data = try? Data(contentsOf: url),
              let v = try? JSONDecoder().decode(Self.self, from: data),
              (0..<120).contains(-v.issued.timeIntervalSinceNow) else { return nil }
        return v
    }
}
