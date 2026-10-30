//
//  AppWebSession.swift
//  ChatFort
//
//  ChatFort's own web requests (the server list and the call servers) go through the SOCKS proxy from
//  Settings › Network when one is set, like the chat itself, so someone using Tor doesn't reveal their
//  IP address to the web service.
//

import Foundation
import Network
import InqalaabChat

enum AppWebSession {
    /// A session for one web request: through the proxy when one is set. Nil when a proxy is set but can't be
    /// used (before iOS 17, or an unreadable setting); the caller then skips the request.
    static func make(_ config: URLSessionConfiguration) -> URLSession? {
        guard let proxyString = getNetCfg().socksProxy else { return URLSession(configuration: config) }
        guard let proxy = AppSocksProxy.parse(proxyString) else {
            logger.error("AppWebSession: can't read the SOCKS proxy setting, skipping the request")
            return nil
        }
        guard #available(iOS 17.0, *) else {
            logger.warning("AppWebSession: SOCKS proxy needs iOS 17 for web requests, skipping the request")
            return nil
        }
        guard let port = NWEndpoint.Port(rawValue: proxy.port) else { return nil }
        var socks = ProxyConfiguration(socksv5Proxy: .hostPort(host: NWEndpoint.Host(proxy.host), port: port))
        if let login = proxy.credentials {
            socks.applyCredential(username: login.0, password: login.1)
        }
        config.proxyConfigurations = [socks]
        return URLSession(configuration: config)
    }
}

/// The proxy setting in the chat core's format: `[user:password@ | @]host:port`, where `@` alone means no
/// login, no `@` means a random login per connection (separate Tor circuits), and the host and port default
/// to 127.0.0.1 and 9050. IPv6 hosts are in brackets.
struct AppSocksProxy: Equatable {
    var host: String
    var port: UInt16
    /// Nil: no login.
    var credentials: (String, String)?

    static func == (a: AppSocksProxy, b: AppSocksProxy) -> Bool {
        a.host == b.host && a.port == b.port && a.credentials?.0 == b.credentials?.0 && a.credentials?.1 == b.credentials?.1
    }

    static func parse(_ s: String) -> AppSocksProxy? {
        var rest = Substring(s)
        var credentials: (String, String)?
        if let at = rest.firstIndex(of: "@") {
            let login = rest[..<at]
            rest = rest[rest.index(after: at)...]
            if let colon = login.firstIndex(of: ":") {
                credentials = (String(login[..<colon]), String(login[login.index(after: colon)...]))
            } else if !login.isEmpty {
                return nil
            }
        } else {
            credentials = (randomLogin(), randomLogin())
        }
        var host = "127.0.0.1"
        if rest.hasPrefix("[") {
            guard let close = rest.firstIndex(of: "]") else { return nil }
            host = String(rest[rest.index(after: rest.startIndex)..<close])
            rest = rest[rest.index(after: close)...]
        } else if let colon = rest.firstIndex(of: ":") {
            if colon != rest.startIndex { host = String(rest[..<colon]) }
            rest = rest[colon...]
        } else if !rest.isEmpty {
            host = String(rest)
            rest = ""
        }
        var port: UInt16 = 9050
        if rest.hasPrefix(":") {
            guard let p = UInt16(rest.dropFirst()), p > 0 else { return nil }
            port = p
        } else if !rest.isEmpty {
            return nil
        }
        guard !host.isEmpty, !host.contains("@"), !host.contains("/") else { return nil }
        return AppSocksProxy(host: host, port: port, credentials: credentials)
    }

    private static func randomLogin() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
