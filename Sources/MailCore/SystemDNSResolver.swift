import dnssd
import Foundation

/// The kinds of DNS records the online checks need.
public enum DNSRecordType: Sendable {
    case txt, a, aaaa, mx, ptr

    var code: UInt16 {
        switch self {
        case .txt: UInt16(kDNSServiceType_TXT)
        case .a: UInt16(kDNSServiceType_A)
        case .aaaa: UInt16(kDNSServiceType_AAAA)
        case .mx: UInt16(kDNSServiceType_MX)
        case .ptr: UInt16(kDNSServiceType_PTR)
        }
    }
}

public enum DNSAnswer: Sendable, Equatable {
    /// TXT strings joined, addresses as text, "10 mx.example.com" for MX, host names for PTR.
    case records([String])
    case notFound
    case failed
}

public protocol DNSResolver: Sendable {
    func lookup(_ name: String, _ type: DNSRecordType) async -> DNSAnswer
}

/// Asks the Mac's own resolver (mDNSResponder), so lookups go wherever the user's DNS settings send them.
public struct SystemDNSResolver: DNSResolver {
    public var timeout: TimeInterval

    public init(timeout: TimeInterval = 6) {
        self.timeout = timeout
    }

    public func lookup(_ name: String, _ type: DNSRecordType) async -> DNSAnswer {
        await withCheckedContinuation { continuation in
            Query(name: name, type: type, timeout: timeout) { continuation.resume(returning: $0) }.start()
        }
    }
}

/// One DNSServiceQueryRecord call. Keeps itself alive until it has answered exactly once.
private final class Query: @unchecked Sendable {
    private let name: String
    private let type: DNSRecordType
    private let timeout: TimeInterval
    private let completion: (DNSAnswer) -> Void
    private let queue = DispatchQueue(label: "PeekMail.DNS")
    private var ref: DNSServiceRef?
    private var records: [String] = []
    private var finished = false
    private var keepAlive: Query?

    init(name: String, type: DNSRecordType, timeout: TimeInterval, completion: @escaping (DNSAnswer) -> Void) {
        self.name = name
        self.type = type
        self.timeout = timeout
        self.completion = completion
    }

    func start() {
        queue.async { [self] in
            keepAlive = self
            let context = Unmanaged.passUnretained(self).toOpaque()
            // Intermediates include negative answers, so a missing record returns at once instead of timing out.
            let flags = DNSServiceFlags(kDNSServiceFlagsReturnIntermediates)
            let error = DNSServiceQueryRecord(&ref, flags, 0, name, type.code, UInt16(kDNSServiceClass_IN), { _, flags, _, error, _, rrtype, _, length, data, _, context in
                let query = Unmanaged<Query>.fromOpaque(context!).takeUnretainedValue()
                query.receive(flags: flags, error: error, rrtype: rrtype, data: data.map { Array(UnsafeRawBufferPointer(start: $0, count: Int(length))) })
            }, context)
            guard Int(error) == kDNSServiceErr_NoError, let ref else { return finish(.failed) }
            DNSServiceSetDispatchQueue(ref, queue)
            queue.asyncAfter(deadline: .now() + timeout) { [self] in finish(records.isEmpty ? .failed : .records(records)) }
        }
    }

    private func receive(flags: DNSServiceFlags, error: DNSServiceErrorType, rrtype: UInt16, data: [UInt8]?) {
        switch Int(error) {
        case kDNSServiceErr_NoError:
            // CNAMEs on the way come as intermediates too; only answers of the asked type count.
            if rrtype == type.code, flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0, let data, let value = Self.decode(data, type) {
                records.append(value)
            }
        case kDNSServiceErr_NoSuchRecord, kDNSServiceErr_NoSuchName:
            if records.isEmpty { return finish(.notFound) }
        default:
            return finish(.failed)
        }
        if flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0, !records.isEmpty {
            finish(.records(records))
        }
    }

    private func finish(_ answer: DNSAnswer) {
        guard !finished else { return }
        finished = true
        if let ref { DNSServiceRefDeallocate(ref) }
        ref = nil
        completion(answer)
        keepAlive = nil
    }

    static func decode(_ data: [UInt8], _ type: DNSRecordType) -> String? {
        switch type {
        case .txt:
            var bytes: [UInt8] = []
            var i = 0
            while i < data.count {
                let length = Int(data[i])
                guard i + 1 + length <= data.count else { break }
                bytes += data[(i + 1)..<(i + 1 + length)]
                i += 1 + length
            }
            return String(decoding: bytes, as: UTF8.self)
        case .a:
            return data.count == 4 ? data.map(String.init).joined(separator: ".") : nil
        case .aaaa:
            guard data.count == 16 else { return nil }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            return data.withUnsafeBytes { inet_ntop(AF_INET6, $0.baseAddress, &buffer, socklen_t(buffer.count)) }.map { _ in String(cString: buffer) }
        case .mx:
            guard data.count > 2, let host = name(data, from: 2) else { return nil }
            return "\(Int(data[0]) << 8 | Int(data[1])) \(host)"
        case .ptr:
            return name(data, from: 0)
        }
    }

    /// A domain name in DNS wire format; mDNSResponder hands names in records over uncompressed.
    private static func name(_ data: [UInt8], from start: Int) -> String? {
        var labels: [String] = []
        var i = start
        while i < data.count {
            let length = Int(data[i])
            if length == 0 { return labels.isEmpty ? "." : labels.joined(separator: ".") }
            guard length < 64, i + 1 + length <= data.count else { return nil }
            labels.append(String(decoding: data[(i + 1)..<(i + 1 + length)], as: UTF8.self))
            i += 1 + length
        }
        return nil
    }
}
