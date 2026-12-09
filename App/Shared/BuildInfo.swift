import Foundation

/// Which build this is and when it was made, so you can tell at a glance whether the
/// latest TestFlight build is the one on the phone. "0.1.0 (158) · Dec 9, 4:31 PM PT"
enum BuildInfo {
    static let summary: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        var text = "\(version) (\(build))"
        if let seconds = (info["BuildTime"] as? String).flatMap(TimeInterval.init) {
            var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
            style.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? .current
            text += " · \(Date(timeIntervalSince1970: seconds).formatted(style)) PT"
        }
        return text
    }()
}
