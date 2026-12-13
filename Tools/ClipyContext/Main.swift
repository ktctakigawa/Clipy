import AppKit
import Foundation

@main
struct Main {
    @MainActor
    static func main() async {
        if CommandLine.arguments.dropFirst().first == "--evaluate" {
            await evaluate()
            return
        }

        if CommandLine.arguments.dropFirst().first == "--rewrite" {
            evaluateRewrites()
            return
        }

        if CommandLine.arguments.dropFirst().first == "--test-snippets" {
            SnippetRewriteTest.run()
            return
        }

        let app = NSApplication.shared
        let service = ClipyContextService()
        app.delegate = service
        app.run()
        withExtendedLifetime(service) {}
    }

    private static func evaluateRewrites() {
        struct Failure: Encodable { let error: String }
        let encoder = JSONEncoder()
        while let line = readLine() {
            do {
                guard line.utf8.count <= 128 * 1024,
                      let original = try? JSONDecoder().decode(String.self, from: Data(line.utf8)) else {
                    throw RewriteError.invalidInput
                }
                let request = try RewriteRequest.load(original)
                let deadline = ProcessInfo.processInfo.systemUptime + 55
                let result = try CodexRewrite.generate(request, deadline: deadline)
                FileHandle.standardOutput.write(try encoder.encode(result) + Data([0x0A]))
            } catch {
                let result = Failure(error: (error as? RewriteError ?? .processFailure).rawValue)
                if let data = try? encoder.encode(result) {
                    FileHandle.standardOutput.write(data + Data([0x0A]))
                }
            }
        }
    }

    private static func evaluate() async {
        while let line = readLine() {
            do {
                let input = try JSONDecoder().decode(String.self, from: Data(line.utf8))
                let result = try await ContextModel.suggest(for: input)
                let json = try JSONEncoder().encode(result.map(\.term.name))
                FileHandle.standardOutput.write(json + Data([0x0A]))
            } catch {
                FileHandle.standardOutput.write(Data("{\"error\":\"evaluation_failed\"}\n".utf8))
                if CommandLine.arguments.contains("--diagnostics") {
                    // Error class only. Some model errors embed excerpts.
                    FileHandle.standardError.write(Data("\(type(of: error))\n".utf8))
                }
            }
        }
    }
}
