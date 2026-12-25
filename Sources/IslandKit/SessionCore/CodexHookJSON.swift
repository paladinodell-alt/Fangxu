// CodexHookSettings.swift
// Swift 6 / macOS 15+
// 仅操作默认 ~/.codex/hooks.json；只在用户点击写入按钮时修改配置。

import SwiftUI
import Combine
import AppKit
import UniformTypeIdentifiers
import CryptoKit
import Darwin

// MARK: - Constants

enum CodexHookConstants {
    static let knownEvents: [String] = [
        "SessionStart",
        "SessionEnd",
        "Stop",
        "UserPromptSubmit",
        "PreToolUse",
        "PostToolUse",
        "PreCompact",
        "PostCompact",
        "SubagentStart",
        "SubagentStop",
        "Interrupt",
        "PermissionRequest"
    ]

    static let permissionRequestEvent = "PermissionRequest"
    static let binaryPath = ProductIdentity.installedExecutablePath
    static let expectedCommand = shellQuote(binaryPath) + " --event Codex || exit 0"

    private static let safeShellCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+=:,./-"
    )

    static func shellQuote(_ value: String) -> String {
        if !value.isEmpty && value.unicodeScalars.allSatisfy({ safeShellCharacters.contains($0) }) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    static func timeout(for event: String) -> String {
        // New hooks are short-lived observations; old 115s rows remain compatible.
        "5"
    }

    static func ourGroup(for event: String) -> JSONValue {
        .object([
            "hooks": .array([
                .object([
                    "type": .string("command"),
                    "command": .string(expectedCommand),
                    "timeout": .number(timeout(for: event))
                ])
            ])
        ])
    }
}

// MARK: - Strict JSON

enum JSONParseFailure: Error, Equatable {
    case invalidUTF8
    case invalidJSON
    case duplicateKey
}

indirect enum JSONValue {
    case object([String: JSONValue])
    case array([JSONValue])
    case string(String)
    case number(String)
    case bool(Bool)
    case null

    func serialized(pretty: Bool) -> String {
        pretty ? prettySerialized(indent: 0) : compactSerialized()
    }

    private func compactSerialized() -> String {
        switch self {
        case .object(let dictionary):
            let keys = dictionary.keys.sorted()
            let parts = keys.map { key in
                Self.escape(key) + ":" + dictionary[key]!.compactSerialized()
            }
            return "{" + parts.joined(separator: ",") + "}"
        case .array(let array):
            return "[" + array.map { $0.compactSerialized() }.joined(separator: ",") + "]"
        case .string(let string):
            return Self.escape(string)
        case .number(let raw):
            return raw
        case .bool(let value):
            return value ? "true" : "false"
        case .null:
            return "null"
        }
    }

    private func prettySerialized(indent: Int) -> String {
        switch self {
        case .object(let dictionary):
            if dictionary.isEmpty { return "{}" }
            let keys = dictionary.keys.sorted()
            let childPadding = String(repeating: "  ", count: indent + 1)
            let closingPadding = String(repeating: "  ", count: indent)
            let parts = keys.map { key in
                childPadding + Self.escape(key) + ": " + dictionary[key]!.prettySerialized(indent: indent + 1)
            }
            return "{\n" + parts.joined(separator: ",\n") + "\n" + closingPadding + "}"
        case .array(let array):
            if array.isEmpty { return "[]" }
            let childPadding = String(repeating: "  ", count: indent + 1)
            let closingPadding = String(repeating: "  ", count: indent)
            let parts = array.map { childPadding + $0.prettySerialized(indent: indent + 1) }
            return "[\n" + parts.joined(separator: ",\n") + "\n" + closingPadding + "]"
        case .string(let string):
            return Self.escape(string)
        case .number(let raw):
            return raw
        case .bool(let value):
            return value ? "true" : "false"
        case .null:
            return "null"
        }
    }

    private static func escape(_ string: String) -> String {
        var output = "\""
        for scalar in string.unicodeScalars {
            switch scalar.value {
            case 0x22:
                output += "\\\""
            case 0x5C:
                output += "\\\\"
            case 0x08:
                output += "\\b"
            case 0x0C:
                output += "\\f"
            case 0x0A:
                output += "\\n"
            case 0x0D:
                output += "\\r"
            case 0x09:
                output += "\\t"
            case 0x00...0x1F:
                let hex = String(scalar.value, radix: 16)
                output += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default:
                output.unicodeScalars.append(scalar)
            }
        }
        output += "\""
        return output
    }
}

struct StrictJSONParser {
    private let scalars: [UnicodeScalar]
    private var index = 0

    init(data: Data) throws {
        var bytes = [UInt8](data)
        if bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
            bytes.removeFirst(3)
        }
        guard let text = String(bytes: bytes, encoding: .utf8) else {
            throw JSONParseFailure.invalidUTF8
        }
        self.scalars = Array(text.unicodeScalars)
    }

    mutating func parse() throws -> JSONValue {
        skipWhitespace()
        let value = try parseValue()
        skipWhitespace()
        guard index == scalars.count else {
            throw JSONParseFailure.invalidJSON
        }
        return value
    }

    private mutating func skipWhitespace() {
        while index < scalars.count {
            switch scalars[index].value {
            case 0x20, 0x09, 0x0A, 0x0D:
                index += 1
            default:
                return
            }
        }
    }

    private var nesting = 0
    private mutating func parseValue() throws -> JSONValue {
        guard nesting < 64 else { throw JSONParseFailure.invalidJSON }
        nesting += 1
        defer { nesting -= 1 }
        skipWhitespace()
        guard index < scalars.count else {
            throw JSONParseFailure.invalidJSON
        }
        switch scalars[index].value {
        case 0x7B:
            return try parseObject()
        case 0x5B:
            return try parseArray()
        case 0x22:
            return .string(try parseString())
        case 0x74:
            try expectLiteral("true")
            return .bool(true)
        case 0x66:
            try expectLiteral("false")
            return .bool(false)
        case 0x6E:
            try expectLiteral("null")
            return .null
        case 0x2D, 0x30...0x39:
            return try parseNumber()
        default:
            throw JSONParseFailure.invalidJSON
        }
    }

    private mutating func expectLiteral(_ literal: String) throws {
        for scalar in literal.unicodeScalars {
            guard index < scalars.count, scalars[index] == scalar else {
                throw JSONParseFailure.invalidJSON
            }
            index += 1
        }
    }

    private mutating func parseObject() throws -> JSONValue {
        index += 1
        skipWhitespace()
        var dictionary: [String: JSONValue] = [:]
        if index < scalars.count, scalars[index].value == 0x7D {
            index += 1
            return .object(dictionary)
        }
        while true {
            skipWhitespace()
            guard index < scalars.count, scalars[index].value == 0x22 else {
                throw JSONParseFailure.invalidJSON
            }
            let key = try parseString()
            skipWhitespace()
            try expectScalar(0x3A)
            skipWhitespace()
            let value = try parseValue()
            if dictionary[key] != nil {
                throw JSONParseFailure.duplicateKey
            }
            dictionary[key] = value
            skipWhitespace()
            guard index < scalars.count else {
                throw JSONParseFailure.invalidJSON
            }
            switch scalars[index].value {
            case 0x2C:
                index += 1
            case 0x7D:
                index += 1
                return .object(dictionary)
            default:
                throw JSONParseFailure.invalidJSON
            }
        }
    }

    private mutating func parseArray() throws -> JSONValue {
        index += 1
        skipWhitespace()
        var array: [JSONValue] = []
        if index < scalars.count, scalars[index].value == 0x5D {
            index += 1
            return .array(array)
        }
        while true {
            let value = try parseValue()
            array.append(value)
            skipWhitespace()
            guard index < scalars.count else {
                throw JSONParseFailure.invalidJSON
            }
            switch scalars[index].value {
            case 0x2C:
                index += 1
            case 0x5D:
                index += 1
                return .array(array)
            default:
                throw JSONParseFailure.invalidJSON
            }
        }
    }

    private mutating func expectScalar(_ value: UInt32) throws {
        guard index < scalars.count, scalars[index].value == value else {
            throw JSONParseFailure.invalidJSON
        }
        index += 1
    }

    private mutating func parseString() throws -> String {
        guard index < scalars.count, scalars[index].value == 0x22 else {
            throw JSONParseFailure.invalidJSON
        }
        index += 1
        var output = String()

        while index < scalars.count {
            let value = scalars[index].value
            if value == 0x22 {
                index += 1
                return output
            }
            if value == 0x5C {
                index += 1
                guard index < scalars.count else {
                    throw JSONParseFailure.invalidJSON
                }
                let escaped = scalars[index].value
                index += 1
                switch escaped {
                case 0x22:
                    output.unicodeScalars.append(UnicodeScalar(0x22)!)
                case 0x5C:
                    output.unicodeScalars.append(UnicodeScalar(0x5C)!)
                case 0x2F:
                    output.unicodeScalars.append(UnicodeScalar(0x2F)!)
                case 0x62:
                    output.unicodeScalars.append(UnicodeScalar(0x08)!)
                case 0x66:
                    output.unicodeScalars.append(UnicodeScalar(0x0C)!)
                case 0x6E:
                    output.unicodeScalars.append(UnicodeScalar(0x0A)!)
                case 0x72:
                    output.unicodeScalars.append(UnicodeScalar(0x0D)!)
                case 0x74:
                    output.unicodeScalars.append(UnicodeScalar(0x09)!)
                case 0x75:
                    let unit = try parseHex4()
                    if unit >= 0xD800 && unit <= 0xDBFF {
                        guard index + 1 < scalars.count,
                              scalars[index].value == 0x5C,
                              scalars[index + 1].value == 0x75 else {
                            throw JSONParseFailure.invalidJSON
                        }
                        index += 2
                        let low = try parseHex4()
                        guard low >= 0xDC00 && low <= 0xDFFF else {
                            throw JSONParseFailure.invalidJSON
                        }
                        let scalarValue = 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00)
                        guard let scalar = UnicodeScalar(scalarValue) else {
                            throw JSONParseFailure.invalidJSON
                        }
                        output.unicodeScalars.append(scalar)
                    } else if unit >= 0xDC00 && unit <= 0xDFFF {
                        throw JSONParseFailure.invalidJSON
                    } else {
                        guard let scalar = UnicodeScalar(unit) else {
                            throw JSONParseFailure.invalidJSON
                        }
                        output.unicodeScalars.append(scalar)
                    }
                default:
                    throw JSONParseFailure.invalidJSON
                }
            } else if value < 0x20 {
                throw JSONParseFailure.invalidJSON
            } else {
                output.unicodeScalars.append(scalars[index])
                index += 1
            }
        }
        throw JSONParseFailure.invalidJSON
    }

    private mutating func parseHex4() throws -> UInt32 {
        var value: UInt32 = 0
        for _ in 0..<4 {
            guard index < scalars.count else {
                throw JSONParseFailure.invalidJSON
            }
            let scalarValue = scalars[index].value
            index += 1
            let digit: UInt32
            switch scalarValue {
            case 0x30...0x39:
                digit = scalarValue - 0x30
            case 0x41...0x46:
                digit = scalarValue - 0x41 + 10
            case 0x61...0x66:
                digit = scalarValue - 0x61 + 10
            default:
                throw JSONParseFailure.invalidJSON
            }
            value = (value << 4) | digit
        }
        return value
    }

    private mutating func parseNumber() throws -> JSONValue {
        let start = index
        if index < scalars.count, scalars[index].value == 0x2D {
            index += 1
        }
        guard index < scalars.count else {
            throw JSONParseFailure.invalidJSON
        }

        if scalars[index].value == 0x30 {
            index += 1
        } else if scalars[index].value >= 0x31 && scalars[index].value <= 0x39 {
            index += 1
            while index < scalars.count,
                  scalars[index].value >= 0x30,
                  scalars[index].value <= 0x39 {
                index += 1
            }
        } else {
            throw JSONParseFailure.invalidJSON
        }

        if index < scalars.count, scalars[index].value == 0x2E {
            index += 1
            guard index < scalars.count,
                  scalars[index].value >= 0x30,
                  scalars[index].value <= 0x39 else {
                throw JSONParseFailure.invalidJSON
            }
            while index < scalars.count,
                  scalars[index].value >= 0x30,
                  scalars[index].value <= 0x39 {
                index += 1
            }
        }

        if index < scalars.count,
           scalars[index].value == 0x65 || scalars[index].value == 0x45 {
            index += 1
            if index < scalars.count,
               scalars[index].value == 0x2B || scalars[index].value == 0x2D {
                index += 1
            }
            guard index < scalars.count,
                  scalars[index].value >= 0x30,
                  scalars[index].value <= 0x39 else {
                throw JSONParseFailure.invalidJSON
            }
            while index < scalars.count,
                  scalars[index].value >= 0x30,
                  scalars[index].value <= 0x39 {
                index += 1
            }
        }

        return .number(makeString(from: start..<index))
    }

    private func makeString(from range: Range<Int>) -> String {
        var result = String()
        for scalarIndex in range {
            result.unicodeScalars.append(scalars[scalarIndex])
        }
        return result
    }
}
