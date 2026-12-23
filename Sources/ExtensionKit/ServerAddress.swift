import Foundation

/// Checks for the hosts and ports a config or a flag names, made before anything is sent.
///
/// Each check returns what is wrong as the end of a sentence that starts with the key's name.
public enum ServerAddress {
    public static let ports = 1...65535

    public static func portProblem(_ port: Int) -> String? {
        ports.contains(port) ? nil : "\(port) is outside \(ports.lowerBound)-\(ports.upperBound)"
    }

    /// Takes a hostname, an IPv4 address, or an IPv6 address in brackets with an optional zone.
    public static func hostProblem(_ host: String) -> String? {
        isHost(host)
            ? nil
            : "\"\(host)\" is not a host: use a hostname, an IPv4 address or an IPv6 address in brackets such as [::1], without scheme, port or path"
    }

    /// Takes a host as `hostProblem` does, with an optional `:port`.
    public static func hostAndPortProblem(_ text: String) -> String? {
        let hostEnd = text.hasPrefix("[") ? text.firstIndex(of: "]").map(text.index(after:)) : text.firstIndex(of: ":")
        let host = text[..<(hostEnd ?? text.endIndex)]
        let rest = text[host.endIndex...]
        guard isHost(String(host)), rest.isEmpty || rest.hasPrefix(":") else {
            return "\"\(text)\" is not host:port: use a hostname, an IPv4 address or an IPv6 address in brackets such as [::1]:9099, without scheme or path"
        }
        guard !rest.isEmpty else {
            return nil
        }
        let digits = rest.dropFirst()
        guard digits.allSatisfy({ $0.isASCII && $0.isNumber }), let port = Int(digits), ports.contains(port) else {
            return "\"\(text)\" has a port outside \(ports.lowerBound)-\(ports.upperBound)"
        }
        return nil
    }

    /// `http://host:port`, or nil when either doesn't pass its check.
    public static func url(host: String, port: Int) -> URL? {
        guard ports.contains(port), isHost(host) else {
            return nil
        }
        return components(host: host, port: port).url
    }

    private static func components(host: String, port: Int) -> URLComponents {
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = port
        return components
    }

    private static func isHost(_ host: String) -> Bool {
        guard !host.isEmpty, components(host: host, port: ports.lowerBound).url != nil else {
            return false
        }
        if host.hasPrefix("[") {
            guard host.hasSuffix("]") else {
                return false
            }
            let parts = host.dropFirst().dropLast().split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
            var address = in6_addr()
            return inet_pton(AF_INET6, String(parts[0]), &address) == 1 && parts.dropFirst().allSatisfy { !$0.isEmpty }
        }
        // A fully qualified name may end with a dot.
        let name = host.hasSuffix(".") ? host.dropLast() : host[...]
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard !host.contains("%"), labels.allSatisfy({ !$0.isEmpty }), let last = labels.last else {
            return false
        }
        // A name whose last label is a number can only be an IPv4 address.
        if last.allSatisfy({ $0.isASCII && $0.isNumber }) {
            var address = in_addr()
            return inet_aton(String(name), &address) == 1
        }
        return true
    }
}
