//
//  MIT License
//
//  Copyright (c) 2026 Thomas Durand
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//

/// How stores write an entry: a line with the format, the compute time in
/// milliseconds and the versions, then the value.
package struct StoredValue: Equatable {
    private static let format = "1"

    package var computeTime: Int
    package var versions: [String]
    package var value: [UInt8]

    package init(computeTime: Int, versions: [String], value: [UInt8]) {
        self.computeTime = computeTime
        self.versions = versions
        self.value = value
    }

    package init?(_ bytes: [UInt8]) {
        guard let end = bytes.firstIndex(of: UInt8(ascii: "\n")) else { return nil }
        let header = String(decoding: bytes[..<end], as: UTF8.self).split(separator: " ")
        guard header.count >= 2, header[0] == Self.format, let computeTime = Int(header[1]) else { return nil }
        self.computeTime = computeTime
        versions = header.dropFirst(2).map(String.init)
        value = Array(bytes[(end + 1)...])
    }

    package var bytes: [UInt8] {
        Array(([Self.format, "\(computeTime)"] + versions).joined(separator: " ").utf8) + [UInt8(ascii: "\n")] + value
    }
}

extension Duration {
    /// Rounded up, so that a short duration never becomes zero.
    package var milliseconds: Int {
        let (seconds, attoseconds) = components
        return Int(seconds) * 1000 + Int((attoseconds + 999_999_999_999_999) / 1_000_000_000_000_000)
    }
}
