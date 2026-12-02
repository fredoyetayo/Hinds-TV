import Foundation

/// Failures the UI can explain in one plain-English sentence.
public enum HindsError: Error, Equatable, Sendable {
    /// Nothing at the URL behaves like a portal (HTML page, 404, wrong path).
    case notAPortal(String)
    /// Token missing/expired: "Authorization failed.", `{"js":false}` or HTTP 401.
    case authFailed(String)
    /// The portal answered but refused this device (unregistered MAC, expired account).
    case blocked(String?)
    /// HTTP 403/429/458/509: too many requests or connections. Back off; not a logout.
    case throttled(Int)
    /// The portal refused to give a stream; `detail` is its own explanation when it gave one.
    case streamUnavailable(reason: String, detail: String?)
    case serverError(Int)
    case badResponse(String)
    case playlist(String)
    case stream(String)

    var isAuthFailed: Bool { if case .authFailed = self { return true } else { return false } }

    /// The portal couldn't reach its own storage server: usually brief, worth one retry.
    public var isStorageTimeout: Bool {
        if case let .streamUnavailable(_, detail) = self { return detail?.lowercased().contains("timeout") == true }
        return false
    }
}

extension HindsError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notAPortal: return "Couldn't find an IPTV portal at that address. Check the portal URL."
        case .authFailed:
            return "The portal didn't accept this device. Check the MAC address matches the one registered with your provider."
        case let .blocked(message): return "The portal says: \(message ?? "this device is not allowed.")"
        case let .throttled(code):
            return "The provider is limiting connections (HTTP \(code)). If the TV or another device is using this "
                + "account, stop it and try again in a minute."
        case let .streamUnavailable(reason, _):
            if isStorageTimeout { return "Your provider's video server didn't answer. Try again in a minute, or pick something else." }
            return "Your provider can't play this right now (\(reason.replacingOccurrences(of: "_", with: " ")))."
        case let .serverError(code): return "The provider's server had a problem (HTTP \(code)). Try again shortly."
        case let .badResponse(detail): return "The portal sent a response Hinds TV couldn't read. (\(detail))"
        case let .playlist(message), let .stream(message): return message
        }
    }
}

public enum ErrorText {
    public static func describe(_ error: Error) -> String {
        if let h = error as? HindsError { return h.errorDescription ?? "Something went wrong." }
        if let u = error as? URLError {
            switch u.code {
            case .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet, .cannotConnectToHost:
                return "Can't reach the server. Check the address and your internet connection."
            case .timedOut: return "The server took too long to respond. Try again."
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate:
                return "A secure connection failed. Try http:// instead of https://."
            case .cancelled: return "Cancelled."
            default: return u.localizedDescription
            }
        }
        return (error as NSError).localizedDescription
    }
}
