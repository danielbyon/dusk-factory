import DuskInterface
import DuskService
import Foundation

@main
struct Service {
    static func main() async {
        do {
            try await ServiceMain.run(Array(CommandLine.arguments.dropFirst()))
        } catch {
            let message = (error as? DuskError ?? .storage).rawValue
            try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
            exit(1)
        }
    }
}
