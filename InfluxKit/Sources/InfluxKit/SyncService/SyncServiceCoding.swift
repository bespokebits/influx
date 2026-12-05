import Foundation

/// The one place that fixes how Influx Sync bodies are coded, for the app
/// and the server alike: JSON with sorted keys and unescaped slashes, and
/// every date as ISO 8601 in UTC with milliseconds
/// (`2026-12-05T10:00:00.250Z`).
public enum SyncServiceCoding {
    /// A new encoder for a request or response body.
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(format(date))
        }
        return encoder
    }

    /// A new decoder for a request or response body. A date without
    /// fractional seconds is read too; one with a time zone offset is read
    /// as the instant it names.
    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            guard let date = parse(text) else {
                throw DecodingError.dataCorruptedError(
                    in: container, debugDescription: "not an ISO 8601 date with a time zone")
            }
            return date
        }
        return decoder
    }

    /// `date` as the contract writes it: UTC, milliseconds, rounded to the
    /// nearest millisecond so a date read from a body writes back the same.
    public static func format(_ date: Date) -> String {
        let milliseconds = (date.timeIntervalSince1970 * 1000).rounded()
        let whole = (milliseconds / 1000).rounded(.down)
        let fraction = Int(milliseconds - whole * 1000)
        let seconds = Date(timeIntervalSince1970: whole).formatted(Date.ISO8601FormatStyle())
        // "2026-12-05T10:00:00Z" -> "2026-12-05T10:00:00.250Z"
        return "\(seconds.dropLast()).\(String(format: "%03d", fraction))Z"
    }

    /// A contract date, with or without fractional seconds.
    public static func parse(_ text: String) -> Date? {
        (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: Date.ISO8601FormatStyle()))
    }
}
