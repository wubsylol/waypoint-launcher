import Foundation

public struct WowUpHubAddOnSource: AddOnSource {
    public let id = AddOnSourceID.wowUpHub
    private let http: AddOnHTTP
    private let base = URL(string: "https://hub.wowup.io/addons")!

    public init(http: AddOnHTTP = .live) { self.http = http }

    public func search(_ query: String, interface: Int?, excludingGitHub repositories: Set<String>) async throws -> [AddOnSearchResult] {
        var url = URLComponents(url: base.appendingPathComponent("search/retail"), resolvingAgainstBaseURL: false)!
        url.queryItems = [URLQueryItem(name: "query", value: query), URLQueryItem(name: "limit", value: "20")]
        let response = try await http.get(url.url!)
        guard response.status == 200 else { throw AddOnSourceError.unavailable }
        let results = try JSONDecoder().decode(Search.self, from: response.data)
        return results.addons.compactMap { addon in
            guard let repository = Self.repository(addon), !repositories.contains(repository.absoluteString.lowercased()),
                  let (_, retail) = Self.latestStable(addon, interface: interface) else { return nil }
            return AddOnSearchResult(ref: AddOnRef(id, String(addon.id)), name: retail.title ?? addon.repositoryName,
                                     author: addon.ownerName)
        }
    }

    public func details(_ ref: AddOnRef) async -> AddOnDetails? {
        guard let addon = try? await fetch(ref) else { return nil }
        return AddOnDetails(website: Self.repository(addon))
    }

    public func latest(_ refs: [AddOnRef], flavor: WoWFlavor, interface: Int?) async -> [AddOnRef: Result<AddOnRelease, AddOnSourceError>] {
        let releases = await concurrentMap(refs, width: 4) { ref -> (AddOnRef, Result<AddOnRelease, AddOnSourceError>) in
            guard flavor == .mainline else { return (ref, .failure(.notForThisVersion)) }
            do {
                guard let addon = try await fetch(ref) else { return (ref, .failure(.noRelease)) }
                guard let (release, retail) = Self.latestStable(addon, interface: interface) else {
                    return (ref, .failure(.notForThisVersion))
                }
                return (ref, .success(AddOnRelease(ref: ref, id: String(release.id), version: retail.version ?? release.tagName,
                                                  date: release.publishedAt, download: release.download)))
            } catch {
                return (ref, .failure(.unavailable))
            }
        }
        return Dictionary(releases, uniquingKeysWith: { first, _ in first })
    }

    private func fetch(_ ref: AddOnRef) async throws -> Addon? {
        guard let id = Int(ref.id), id > 0 else { return nil }
        let response = try await http.get(base.appendingPathComponent(String(id)))
        if response.status == 404 { return nil }
        guard response.status == 200 else { throw AddOnSourceError.unavailable }
        let addon = try JSONDecoder().decode(Detail.self, from: response.data).addon
        return addon.id == id ? addon : nil
    }

    private static func repository(_ addon: Addon) -> URL? {
        let url = addon.repository
        guard url.scheme == "https", ["github.com", "gitlab.com"].contains(url.host?.lowercased()),
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              url.pathComponents.count >= 3 else { return nil }
        return url
    }

    private static func latestStable(_ addon: Addon, interface: Int?) -> (Release, GameVersion)? {
        guard let repository = repository(addon) else { return nil }
        let route = repository.host?.lowercased() == "github.com" ? "/releases/download/" : "/-/releases/"
        var best: (Release, GameVersion)?
        for release in addon.releases where !release.prerelease {
            let url = release.download
            guard url.scheme == "https", url.host == repository.host, url.user == nil, url.password == nil,
                  url.port == nil, url.path.hasPrefix(repository.path + route), url.pathExtension.lowercased() == "zip",
                  let retail = release.gameVersions.first(where: { version in
                      guard version.gameType == "retail" else { return false }
                      return ((version.interfaces ?? []) + [version.interface]).compactMap(Int.init)
                          .contains { WoWFlavor.mainline.isCurrent($0, game: interface) }
                  }) else { continue }
            if let current = best, release.publishedAt <= current.0.publishedAt { continue }
            best = (release, retail)
        }
        return best
    }

    private struct Search: Decodable { let addons: [Addon] }
    private struct Detail: Decodable { let addon: Addon }

    private struct Addon: Decodable {
        let id: Int
        let repository: URL
        let repositoryName: String
        let ownerName: String?
        let releases: [Release]

        enum CodingKeys: String, CodingKey {
            case id, repository, releases
            case repositoryName = "repository_name"
            case ownerName = "owner_name"
        }
    }

    private struct Release: Decodable {
        let id: Int
        let tagName: String
        let prerelease: Bool
        let download: URL
        let gameVersions: [GameVersion]
        let publishedAt: Date

        enum CodingKeys: String, CodingKey {
            case id, prerelease
            case tagName = "tag_name"
            case download = "download_url"
            case gameVersions = "game_versions"
            case publishedAt = "published_at"
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try fields.decode(Int.self, forKey: .id)
            tagName = try fields.decode(String.self, forKey: .tagName)
            prerelease = try fields.decode(Bool.self, forKey: .prerelease)
            download = try fields.decode(URL.self, forKey: .download)
            gameVersions = try fields.decode([GameVersion].self, forKey: .gameVersions)
            let date = try fields.decode(String.self, forKey: .publishedAt)
            publishedAt = try Date(date, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: date.contains(".")))
        }
    }

    private struct GameVersion: Decodable {
        let gameType: String
        let title: String?
        let version: String?
        let interface: String
        let interfaces: [String]?

        enum CodingKeys: String, CodingKey {
            case title, version, interface, interfaces
            case gameType = "game_type"
        }
    }
}
