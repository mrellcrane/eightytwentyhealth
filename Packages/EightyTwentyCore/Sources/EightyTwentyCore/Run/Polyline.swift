import Foundation

/// Google's encoded polyline format (precision 1e-5, about 1 m). A 10 km run
/// shrinks from tens of KB of JSON to a few KB of text, small enough to keep
/// in the synced store and in plain-JSON backups.
public enum Polyline {
    public static func encode(_ coordinates: [(latitude: Double, longitude: Double)]) -> String {
        var result = ""
        var previousLat = 0
        var previousLon = 0
        for coordinate in coordinates {
            let lat = Int((coordinate.latitude * 1e5).rounded())
            let lon = Int((coordinate.longitude * 1e5).rounded())
            encodeValue(lat - previousLat, into: &result)
            encodeValue(lon - previousLon, into: &result)
            previousLat = lat
            previousLon = lon
        }
        return result
    }

    public static func decode(_ string: String) -> [(latitude: Double, longitude: Double)]? {
        let bytes = Array(string.utf8)
        var index = 0
        var lat = 0
        var lon = 0
        var result: [(latitude: Double, longitude: Double)] = []
        while index < bytes.count {
            guard let dLat = decodeValue(bytes, &index), let dLon = decodeValue(bytes, &index) else { return nil }
            lat += dLat
            lon += dLon
            result.append((Double(lat) / 1e5, Double(lon) / 1e5))
        }
        return result
    }

    /// A saved route with times put back, for a run sent to Apple Health after its
    /// recording was gone: each point timed as if you'd held one pace from `start` to `end`.
    /// The line is kept; only the times are a guess.
    public static func timed(_ coordinates: [(latitude: Double, longitude: Double)], from start: Date, to end: Date) -> [RoutePoint] {
        let points = coordinates.map { RoutePoint(latitude: $0.latitude, longitude: $0.longitude, timestamp: start) }
        guard points.count > 1 else { return points }
        var along = [0.0]
        for (a, b) in zip(points, points.dropFirst()) { along.append(along[along.count - 1] + a.distance(to: b)) }
        let total = along[along.count - 1]
        let seconds = max(end.timeIntervalSince(start), 0)
        return points.indices.map { i in
            let share = total > 0 ? along[i] / total : Double(i) / Double(points.count - 1)
            return RoutePoint(latitude: points[i].latitude, longitude: points[i].longitude,
                              timestamp: start.addingTimeInterval(seconds * share))
        }
    }

    private static func encodeValue(_ value: Int, into result: inout String) {
        var v = value < 0 ? ~(value << 1) : (value << 1)
        while v >= 0x20 {
            result.unicodeScalars.append(Unicode.Scalar(UInt8((0x20 | (v & 0x1f)) + 63)))
            v >>= 5
        }
        result.unicodeScalars.append(Unicode.Scalar(UInt8(v + 63)))
    }

    private static func decodeValue(_ bytes: [UInt8], _ index: inout Int) -> Int? {
        var result = 0
        var shift = 0
        while true {
            guard index < bytes.count else { return nil }
            let byte = Int(bytes[index]) - 63
            index += 1
            guard byte >= 0 else { return nil }
            result |= (byte & 0x1f) << shift
            shift += 5
            if byte < 0x20 { break }
            guard shift < 64 else { return nil }
        }
        return (result & 1) != 0 ? ~(result >> 1) : (result >> 1)
    }
}
