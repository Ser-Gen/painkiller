import Combine
import Foundation

/// Fetches https://cloudflare.com/cdn-cgi/trace and parses its `key=value` lines.
final class TraceService: ObservableObject {

    enum State {
        case idle
        case loading
        case loaded(fields: [(String, String)], raw: String)
        case failed(String)
    }

    @Published private(set) var state = State.idle

    /// The subset worth the pill's limited width; the rest is available via Copy.
    private static let interesting = ["ip", "loc", "colo", "warp", "tls"]
    private static let url = URL(string: "https://cloudflare.com/cdn-cgi/trace")!

    func fetch() {
        if case .loading = state { return }
        state = .loading

        var request = URLRequest(url: Self.url)
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.state = .failed(Self.message(for: error))
                    return
                }
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                    self.state = .failed("HTTP \(code)")
                    return
                }
                guard let data, let raw = String(data: data, encoding: .utf8) else {
                    self.state = .failed("unreadable response")
                    return
                }
                self.state = .loaded(fields: Self.parse(raw), raw: raw)
            }
        }.resume()
    }

    /// Keeps `interesting` order, skips anything the endpoint didn't return.
    static func parse(_ raw: String) -> [(String, String)] {
        var map: [String: String] = [:]
        for line in raw.split(separator: "\n") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            map[String(line[line.startIndex..<eq])] = String(line[line.index(after: eq)...])
        }
        return interesting.compactMap { key in map[key].map { (key, $0) } }
    }

    private static func message(for error: Error) -> String {
        let ns = error as NSError
        switch ns.code {
        case NSURLErrorNotConnectedToInternet: return "offline"
        case NSURLErrorTimedOut: return "timed out"
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return "DNS failed"
        default: return ns.localizedDescription
        }
    }
}
