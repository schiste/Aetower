import Foundation

enum OAuthForm {
    static func request(url: URL, parameters: [String: String]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Aetower", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(
            "application/x-www-form-urlencoded",
            forHTTPHeaderField: "Content-Type"
        )
        request.httpBody = Self.formBody(parameters)
        return request
    }

    private static func formBody(_ parameters: [String: String]) -> Data {
        var components = URLComponents()
        components.queryItems = parameters
            .filter { !$0.value.isEmpty }
            .map { URLQueryItem(name: $0.key, value: $0.value) }
            .sorted { $0.name < $1.name }
        return (components.percentEncodedQuery ?? "").data(using: .utf8) ?? Data()
    }

    static func scopes(_ tokens: [Substring]) -> [String] {
        var seen = Set<String>()
        return tokens.compactMap { token in
            let scope = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !scope.isEmpty, seen.insert(scope).inserted else { return nil }
            return scope
        }
    }
}
