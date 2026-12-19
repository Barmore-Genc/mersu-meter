import Foundation

enum HTTP {
    static func getJSON(_ urlString: String, bearer: String? = nil, timeout: TimeInterval = 20) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else {
            throw MeterError.noData("Bad URL: \(urlString)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearer {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }

        let started = Date()
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        Log.info("GET \(url.absoluteString) → \(status), \(data.count) bytes in \(seconds(since: started))")

        switch status {
        case 200..<300:
            guard let root = jsonObject(data) else {
                throw MeterError.noData("The response from \(url.host() ?? urlString) was not JSON.")
            }
            return root
        case 401, 403:
            throw MeterError.noData("The API key was rejected (HTTP \(status)). Check it in Settings.")
        case 404:
            throw MeterError.noData("\(url.path) was not found (HTTP 404).")
        default:
            let body = String(data: data, encoding: .utf8)?.prefix(120) ?? ""
            throw MeterError.noData("HTTP \(status) from \(url.host() ?? urlString). \(body)")
        }
    }
}

func clamp01(_ value: Double) -> Double {
    min(max(value, 0), 1)
}

func dollars(_ value: Double) -> String {
    String(format: "$%.2f", value)
}

func money(_ value: Double, currency: String?) -> String {
    let code = ((currency ?? "").isEmpty ? "USD" : currency!).uppercased()
    return code == "USD" ? dollars(value) : String(format: "%.2f %@", value, code)
}
