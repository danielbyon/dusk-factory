import DuskInterface
import DuskService
import Foundation

@main
struct Service {
    static func main() async {
        do {
            let status = try await ServiceMain.foreground(Array(CommandLine.arguments.dropFirst()))
            if status != 0 { exit(status) }
        } catch {
            let message = (error as? DuskError ?? .storage).rawValue
            try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
            exit(1)
        }
    }
}
