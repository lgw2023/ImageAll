// Offline contract check. No URLSession, Keychain or user library access.
import Foundation

@main
struct VerifySemantics {
    static func main() throws {
        let key = "only-for-request-header"
        let provider = try SemanticProvider.official(environment: ["acs_deepseek": key])
        let question = "帮我剪辑一个今年在泰国海边的小短片"
        let request = try SemanticSearch.request(question, provider: provider)
        precondition(request.url?.absoluteString == "https://api.deepseek.com/chat/completions")
        precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + key)
        let data = request.httpBody!
        let body = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        precondition(body["model"] as? String == "deepseek-flash")
        let messages = body["messages"] as! [[String: String]]
        precondition(messages.count == 2 && messages.last?["content"] == question)
        precondition(!String(decoding: data, as: UTF8.self).contains(key))
        let local = SemanticProvider(baseURL: "http://127.0.0.1:11434/v1", model: "test")
        let localRequest = try SemanticSearch.request(question, provider: local)
        precondition(localRequest.value(forHTTPHeaderField: "Authorization") == nil)
        precondition(localRequest.url?.path == "/v1/chat/completions")
        for host in ["http://example.org", "https://example.org/?secret=123", "https://user@example.org"] {
            let provider = SemanticProvider(baseURL: host, model: "test", key: key)
            precondition((try? provider.endpoint) == nil)
        }
        let plan = try SemanticFilters.parse(Data(#"{"year":2026,"country":"泰国","tag":"海边"}"#.utf8))
        precondition(plan.tag == "海边" && plan.kind == nil && plan.country == "泰国")
        let point = try SemanticFilters.parse(Data(#"{"latitude":7.88,"longitude":98.39,"radiusKm":5}"#.utf8))
        try point.validateCoordinates(in: "查找 7.88, 98.39 附近 5 公里")
        precondition((try? point.validateCoordinates(in: "普吉岛附近")) == nil)
        for bad in ["{}", #"{"year":true}"#, #"{"month":13}"#, #"{"year":2026,"grant":true}"#,
                    #"{"unsupported":true}"#, #"{"radiusKm":5}"#, #"{"scene":"beach"}"#,
                    #"{"minSeconds":2,"maxSeconds":1}"#, #"{"tag":null}"#] {
            precondition((try? SemanticFilters.parse(Data(bad.utf8))) == nil)
        }
        print("PASS: semantic provider request isolation and strict filter decoding")
    }
}
