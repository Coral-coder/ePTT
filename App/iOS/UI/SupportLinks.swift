import Foundation

/// Where the app points people for help: Settings › Help, and Report on a contact page.
enum SupportLinks {
    static let email = "Coral-coder@proton.me"
    static let support = URL(string: "https://coral-coder.github.io/ePTT/SUPPORT")!
    static let privacy = URL(string: "https://coral-coder.github.io/ePTT/PRIVACY")!

    private static var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        return "\(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))"
    }

    /// A mail link to the developer. Nothing is sent until the person sends it.
    static func mail(subject: String, body: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = "mailto"
        parts.path = email
        parts.queryItems = [URLQueryItem(name: "subject", value: subject), URLQueryItem(name: "body", value: body)]
        return parts.url
    }

    /// Settings › Help › Report a problem.
    static var problemURL: URL? {
        mail(subject: "NXTPTT \(version): a problem", body: "What happened, and what you expected:\n\n")
    }

    /// Reporting a person: the app knows their name and safety number, and nothing of what was
    /// said (it keeps no record), so the rest is for the person to write.
    static func reportURL(name: String, safetyNumber: String?) -> URL? {
        let body = """
        I'm reporting someone on NXTPTT. I have blocked them.

        Their name in the app: \(name)
        Their safety number: \(safetyNumber ?? "unknown")

        What happened (in your own words):


        NXTPTT \(version)
        """
        return mail(subject: "NXTPTT report", body: body)
    }
}
