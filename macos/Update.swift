import CryptoKit
import Foundation

struct Problem: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Release: Decodable {
    struct Asset: Decodable { let name: String; let digest: String? }
    let tag: String
    let assets: [Asset]
    enum CodingKeys: String, CodingKey { case tag = "tag_name", assets }

    func verify(_ archive: Data, arch: String) throws {
        let sha = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        guard assets.contains(where: { $0.name == "beatgrid-\(arch).tar.gz" && $0.digest == "sha256:" + sha })
        else { throw Problem("O download não passou na verificação. Confira a conexão e tente de novo.") }
    }
}

enum Update {
    static func number(_ tag: String) throws -> Int {
        guard let n = Int(tag.dropFirst(4)), n > 0, tag == "mac-\(n)"
        else { throw Problem("Versão desconhecida. Consulte a página do Beatgrid no GitHub.") }
        return n
    }

    static func candidate(current: String?, manual: Bool, latest: () throws -> Release) throws -> Release? {
        guard current == nil || manual else { return nil }
        let release = try latest()
        let installed = try current.map(number) ?? 0
        return try number(release.tag) > installed ? release : nil
    }
}
