import Foundation
import Darwin

struct LinkError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

enum Parity: Int, CaseIterable, Identifiable {
    case none, even, odd
    var id: Int { rawValue }
    var label: String { ["None", "Even", "Odd"][rawValue] }
}

struct SerialSettings {
    var path: String
    var baud: Int
    var parity: Parity
    var stopBits: Int
    var hardwareFlow: Bool
    var maxFrame: Int = 0      // 0 = automatic (use what the Amiga advertises)
}

func crc16<S: Sequence>(_ data: S) -> UInt16 where S.Element == UInt8 {
    var crc: UInt16 = 0xFFFF
    for b in data {
        crc ^= UInt16(b) << 8
        for _ in 0..<8 { crc = (crc & 0x8000) != 0 ? (crc << 1) ^ 0x1021 : crc << 1 }
    }
    return crc
}

extension Array where Element == UInt8 {
    mutating func put16(_ v: UInt16) { append(contentsOf: [UInt8(v >> 8), UInt8(v & 0xFF)]) }
    mutating func put32(_ v: UInt32) {
        append(contentsOf: [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
    }
}

final class SerialPort {
    struct Frame { let seq: UInt8; let cmd: UInt8; let payload: [UInt8] }

    private var fd: Int32 = -1
    private var rx = [UInt8]()

    static func availablePorts() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        let cu = names.filter { $0.hasPrefix("cu.") }.sorted()
        let tty = names.filter { $0.hasPrefix("tty.") }.sorted()
        var result = (cu + tty).map { "/dev/" + $0 }
        // Symlinks in /tmp pointing at a device (e.g. socat ... pty,link=/tmp/amiga)
        let tmp = (try? FileManager.default.contentsOfDirectory(atPath: "/tmp")) ?? []
        for n in tmp.sorted() {
            let p = "/tmp/" + n
            if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: p), dest.hasPrefix("/dev/") {
                result.append(p)
            }
        }
        return result
    }

    init(settings s: SerialSettings) throws {
        fd = open(s.path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else {
            throw LinkError("Cannot open \(s.path): \(String(cString: strerror(errno)))")
        }
        var t = termios()
        guard tcgetattr(fd, &t) == 0 else { Darwin.close(fd); throw LinkError("tcgetattr failed") }
        cfmakeraw(&t)
        t.c_cflag &= ~tcflag_t(CSIZE | PARENB | PARODD | CSTOPB | CCTS_OFLOW | CRTS_IFLOW)
        t.c_cflag |= tcflag_t(CS8 | CLOCAL | CREAD)
        switch s.parity {
        case .none: break
        case .even: t.c_cflag |= tcflag_t(PARENB)
        case .odd:  t.c_cflag |= tcflag_t(PARENB | PARODD)
        }
        if s.stopBits == 2 { t.c_cflag |= tcflag_t(CSTOPB) }
        if s.hardwareFlow { t.c_cflag |= tcflag_t(CCTS_OFLOW | CRTS_IFLOW) }
        cfsetspeed(&t, speed_t(s.baud))
        guard tcsetattr(fd, TCSANOW, &t) == 0 else {
            Darwin.close(fd); throw LinkError("Cannot apply serial settings")
        }
        tcflush(fd, TCIOFLUSH)
    }

    func close() { if fd >= 0 { Darwin.close(fd); fd = -1 } }

    deinit { close() }

    func flushInput() { tcflush(fd, TCIFLUSH); rx.removeAll() }

    func send(_ bytes: [UInt8]) throws {
        var sent = 0
        while sent < bytes.count {
            let n = bytes[sent...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EAGAIN || errno == EINTR {
                    var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&p, 1, 100)
                    continue
                }
                throw LinkError("Serial write failed: \(String(cString: strerror(errno)))")
            }
            sent += n
        }
    }

    /// Waits for a valid frame with the given sequence number. Returns nil on timeout.
    func readFrame(seq: UInt8, timeout: TimeInterval, cancelled: () -> Bool) throws -> Frame? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            while let f = extractFrame() { if f.seq == seq { return f } }
            if cancelled() { throw LinkError("Cancelled") }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return nil }
            try fill(ms: Int32(min(remaining, 0.25) * 1000) + 1)
        }
    }

    private func fill(ms: Int32) throws {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let r = poll(&p, 1, ms)
        if r < 0 {
            if errno == EINTR { return }
            throw LinkError("Serial poll failed")
        }
        if r > 0 {
            var tmp = [UInt8](repeating: 0, count: 4096)
            let n = Darwin.read(fd, &tmp, tmp.count)
            if n > 0 { rx.append(contentsOf: tmp[0..<n]) }
            else if n == 0 || (errno != EAGAIN && errno != EINTR) {
                throw LinkError("Serial port disconnected")
            }
        }
    }

    private func extractFrame() -> Frame? {
        while true {
            var start = -1
            if rx.count >= 2 {
                for i in 0..<(rx.count - 1) where rx[i] == 0xAA && rx[i + 1] == 0x55 { start = i; break }
            }
            if start < 0 {
                if rx.count > 1 { rx.removeFirst(rx.count - 1) }
                return nil
            }
            if start > 0 { rx.removeFirst(start) }

            // Decode (unescape) after the two sync bytes: seq, cmd, len(4), payload, crc(2)
            var pos = 2
            var decoded = [UInt8]()
            var need = 6
            var bad = false
            while decoded.count < need {
                guard pos < rx.count else { return nil }          // need more bytes
                var b = rx[pos]; pos += 1
                if b == 0x7D {
                    guard pos < rx.count else { return nil }
                    b = rx[pos] ^ 0x20; pos += 1
                }
                decoded.append(b)
                if decoded.count == 6 {
                    let len = Int(decoded[2]) << 24 | Int(decoded[3]) << 16 | Int(decoded[4]) << 8 | Int(decoded[5])
                    if len > 8192 { bad = true; break }
                    need = 6 + len + 2
                }
            }
            if bad { rx.removeFirst(2); continue }
            let len = need - 8
            let calc = crc16(decoded[0..<(6 + len)])
            let got = UInt16(decoded[6 + len]) << 8 | UInt16(decoded[7 + len])
            if calc == got {
                let f = Frame(seq: decoded[0], cmd: decoded[1], payload: Array(decoded[6..<(6 + len)]))
                rx.removeFirst(pos)
                return f
            }
            rx.removeFirst(2)
        }
    }
}

/// Wire format: AA 55, then seq/cmd/len/payload/crc with control bytes escaped as 7D, byte^20.
/// Keeps CR/LF, XON/XOFF etc. out of the stream so no tty/pty/emulator layer can touch them.
@inline(__always) func needsEscape(_ b: UInt8) -> Bool { b < 0x20 || b == 0x7D || b == 0x7F }

func wireEncode(_ raw: [UInt8]) -> [UInt8] {
    var out: [UInt8] = [0xAA, 0x55]
    out.reserveCapacity(raw.count + raw.count / 4 + 8)
    for b in raw {
        if needsEscape(b) { out.append(0x7D); out.append(b ^ 0x20) } else { out.append(b) }
    }
    return out
}

func escapedSize(_ raw: [UInt8]) -> Int { raw.count + raw.reduce(0) { $0 + (needsEscape($1) ? 1 : 0) } }
