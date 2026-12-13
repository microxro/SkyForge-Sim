// SKYFORGE — Apache-2.0
// Matches a position on the ground to a known airport, so an airline leg can tell where the aircraft landed.
import Foundation

public enum AirportMatch {
    /// Great-circle distance in kilometres between two points given in degrees (haversine, mean Earth radius).
    public static func distanceKm(latA: Double, lonA: Double, latB: Double, lonB: Double) -> Double {
        let r = 6_371.0
        let p1 = latA * .pi / 180, p2 = latB * .pi / 180
        let dp = (latB - latA) * .pi / 180, dl = (lonB - lonA) * .pi / 180
        let h = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
        return 2 * r * asin(min(1, sqrt(h)))
    }

    /// The closest airport within `radiusKm` of the point, or nil when none is that close.
    public static func nearest(latitude: Double, longitude: Double, among airports: [AirportRef],
                               withinKm radiusKm: Double = 3) -> AirportRef? {
        guard latitude.isFinite, longitude.isFinite else { return nil }
        var best: (airport: AirportRef, km: Double)? = nil
        for a in airports {
            let km = distanceKm(latA: latitude, lonA: longitude, latB: a.latitudeDeg, lonB: a.longitudeDeg)
            if km <= radiusKm, best == nil || km < best!.km { best = (a, km) }
        }
        return best?.airport
    }
}
