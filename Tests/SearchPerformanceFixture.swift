import AppKit

@main
struct SearchPerformanceFixture {
    static func main() {
        let icon = NSImage(size: .init(width: 16, height: 16))
        let apps = (0..<500).map { i in
            AppItem(id: String(i), name: ["系统设置", "微信", "支付宝", "Visual Studio", "Calendar"][i % 5] + String(i),
                    url: URL(fileURLWithPath: "/Applications/Fixture-\(i).app"), icon: icon, bundleID: nil)
        }
        let scores = Dictionary(uniqueKeysWithValues: apps.enumerated().map { ($1.id, $0 % 50) })
        SearchEngine.prewarm(apps)
        let pair = [apps[1], apps[6]]
        precondition(SearchEngine.rank("wx", in: pair, usageScores: ["1": 8]).first?.id == "1")
        precondition(SearchEngine.rank("wx", in: pair, usageScores: ["6": 8]).first?.id == "6")
        precondition(SearchEngine.rank("wx", in: pair, favoriteRanks: ["1": 0]).first?.id == "1")
        precondition(SearchEngine.rank("wx", in: pair, favoriteRanks: ["6": 0]).first?.id == "6")
        let refreshed = AppItem(id: "6", name: apps[6].name, url: apps[6].url,
                                icon: NSImage(size: .init(width: 32, height: 32)), bundleID: nil)
        precondition(SearchEngine.rank("wx", in: [apps[1], refreshed], favoriteRanks: ["6": 0]).first?.icon === refreshed.icon)
        var checksum = 0
        for kind in ["typing", "repeat"] {
            let start = ProcessInfo.processInfo.systemUptime
            for i in 0..<240 {
                let query = kind == "typing" ? ["z","zh","zhi","zhif","zhifu","zfb"][i % 6] : "wx"
                let matches = SearchEngine.rank(query, in: apps, favoriteRanks: ["2":0], usageScores: scores)
                checksum += matches.count
                precondition(query == "wx" ? matches.first?.name.hasPrefix("微信") == true : matches.first?.id == "2")
            }
            print(kind, (ProcessInfo.processInfo.systemUptime - start) * 1000, "ms", checksum)
        }
    }
}
