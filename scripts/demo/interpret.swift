import Foundation

@main
struct Interpret {
    static func main() async {
        do {
            let provider = try SemanticProvider.official(environment: ProcessInfo.processInfo.environment)
            let text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            let plan = try await SemanticSearch.interpret(text, provider: provider)
            FileHandle.standardOutput.write(try JSONEncoder().encode(plan))
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}
