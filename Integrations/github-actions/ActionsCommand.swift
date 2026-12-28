import ArriveIPC
import Darwin
import Foundation

@main
enum ActionsCommand {
    static let usage = """
    Usage: ArriveActions [--public] OWNER/REPO RUN_ID

    Follow one GitHub Actions run. Pair github.actions in Arrive first.
    By default, read the repository's password from macOS Keychain.
    Use --public to check a public run every 75 seconds for up to two hours.
    Ctrl-C stops watching locally. The workflow continues on GitHub.
    """

    static func main() async {
        var args = CommandLine.arguments.dropFirst()
        if args.count == 1, ["--help", "-h"].contains(args.first ?? "") {
            print(usage)
            return
        }
        let isPublic = args.first == "--public"
        if isPublic { args = args.dropFirst() }
        guard args.count == 2, let repo = args.first, let id = args.last,
              let target = RunTarget(repo, id) else {
            fputs(usage + "\n", stderr)
            exit(64)
        }
        do {
            let client = HubClient(paths: try HubPaths(), source: Follower.source)
            defer { client.close() }
            let credential = isPublic ? nil : try target.keychainPassword()
            let session = GitHub.session()
            defer { session.invalidateAndCancel() }
            let watcher = Follower(target: target, get: { etag in
                try await GitHub.fetch(target.request(etag: etag, credential: credential), using: session)
            }, publish: { frame in
                // An ignored retry also confirms the hub received the original.
                try client.send(frame)
            }, isPublic: isPublic, onBackoff: { seconds in
                fputs("ArriveActions: Waiting \(Int(seconds))s before checking GitHub again.\n", stderr)
            })
            let state = try await watcher.follow()
            print("GitHub Actions tracking outcome: \(state.rawValue)")
            if state != .succeeded { exit(state == .cancelled ? 2 : 1) }
        } catch {
            // Never print an underlying networking, Keychain or decoding error.
            let message: String
            switch error {
            case FollowError.keychain: message = "No readable Keychain item for this repository."
            case FollowError.denied: message = "Check the run ID and Actions read access."
            case FollowError.rateLimit: message = "GitHub rate limit reached. Try again later."
            case FollowError.unavailable: message = "GitHub is unavailable. Try again later."
            case FollowError.invalidResponse: message = "Could not verify this run’s status."
            case FollowError.publicTimeout: message = "The two-hour public watch ended. Start a new watch to check the run."
            case FollowError.attemptChanged: message = "A new attempt started. Run the watcher again."
            default: message = "Check that Arrive is running and github.actions is paired."
            }
            fputs("ArriveActions: \(message)\n", stderr)
            exit(69)
        }
    }
}
