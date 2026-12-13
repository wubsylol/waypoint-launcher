import Foundation
import Testing
@testable import WaypointCore

@Test func hubSearchFindsRetailPackagesAndInstallsAndUpdatesThroughTheirPublisher() async throws {
    let wow = try FakeWoW()
    defer { wow.remove() }
    let http = FakeHTTP()
    let library = wow.library(http: http)
    let ref = AddOnRef(.wowUpHub, "123")
    let repo = "https://github.com/author/project"
    let search = "https://hub.wowup.io/addons/search/retail?query=Test%20AddOn&limit=20"
    let detail = "https://hub.wowup.io/addons/123"

    func addon(version: Int) -> String {
        """
        {"id":123,"repository":"\(repo)","repository_name":"project","owner_name":"Author","releases":[
          {"id":99,"tag_name":"latest","prerelease":false,"download_url":"\(repo)/releases/download/latest/Forever.zip",
           "published_at":"2026-12-12T07:24:25.000Z","game_versions":[{"game_type":"forever","interface":"16000"}]},
          {"id":98,"tag_name":"beta","prerelease":true,"download_url":"\(repo)/releases/download/beta/Beta.zip",
           "published_at":"2026-12-11T07:24:25.000Z","game_versions":[{"game_type":"retail","interface":"120105"}]},
          {"id":97,"tag_name":"unrelated","prerelease":false,"download_url":"https://github.com/other/project/releases/download/latest/Unrelated.zip",
           "published_at":"2026-12-10T07:24:25.000Z","game_versions":[{"game_type":"retail","interface":"120105"}]},
          {"id":\(version),"tag_name":"v\(version)","prerelease":false,"download_url":"\(repo)/releases/download/v\(version)/TestAddOn.zip",
           "published_at":"2026-12-0\(version)T07:24:25.000Z","game_versions":[
             {"game_type":"retail","interface":"120105","interfaces":["120107","120105"],"title":"Test AddOn","version":"\(version)"}
           ]}
        ]}
        """
    }

    http.route(search, Data("{\"addons\":[\(addon(version: 1))]}".utf8))
    let hub = WowUpHubAddOnSource(http: http.http)
    let results = try await library.searchWowUpHub("Test AddOn")
    #expect(results.map(\.ref) == [ref])
    #expect(results.first?.name == "Test AddOn")
    #expect(try await hub.search("Test AddOn", interface: 120105, excludingGitHub: [repo]).isEmpty)

    for version in [1, 2] {
        http.route(detail, Data("{\"addon\":\(addon(version: version))}".utf8))
        let toc = "## Interface: 120105\n## Version: \(version)\n"
        let zip = TestZip.make(TestZip.addOn("TestAddOn", toc: toc))
        http.file("\(repo)/releases/download/v\(version)/TestAddOn.zip", zip)
        if version == 1 {
            try await library.install(ref, name: "Test AddOn")
        } else {
            let installed = try await library.scan()
            let previous = try #require(installed.first)
            let updates = await library.check(installed)
            guard case .available(let update) = updates[previous.id] else {
                Issue.record("Expected a stable Retail update from the original publisher")
                return
            }
            try await library.install(update, name: previous.name, replacing: previous)
        }
        #expect(try await library.scan().first?.record?.release.version == String(version))
    }
    #expect(!http.requests.contains { $0.hasSuffix("Forever.zip") || $0.hasSuffix("Unrelated.zip") || $0.hasSuffix("Beta.zip") })
}
