import Foundation

/// Converts and formats body measurements and distances for display in the
/// user's preferred units. Storage is always metric (cm, kg, meters).
public enum UnitsFormatting {
    static let centimetersPerInch = 2.54
    static let kilogramsPerPound = 0.45359237
    static let metersPerMile = 1609.344
    static let metersPerKilometer = 1000.0

    // MARK: Height

    /// "180 cm" or "5′ 11″"
    public static func height(cm: Double, metric: Bool) -> String {
        if metric {
            return "\(Int(cm.rounded())) cm"
        }
        let (feet, inches) = feetAndInches(cm: cm)
        return "\(feet)′ \(inches)″"
    }

    public static func feetAndInches(cm: Double) -> (feet: Int, inches: Int) {
        let totalInches = Int((cm / centimetersPerInch).rounded())
        return (totalInches / 12, totalInches % 12)
    }

    public static func centimeters(feet: Int, inches: Int) -> Double {
        Double(feet * 12 + inches) * centimetersPerInch
    }

    // MARK: Weight

    /// Weight as a number in the display unit
    public static func weightValue(kg: Double, metric: Bool) -> Double {
        metric ? kg : kg / kilogramsPerPound
    }

    public static func kilograms(fromDisplayValue value: Double, metric: Bool) -> Double {
        metric ? value : value * kilogramsPerPound
    }

    /// "80 kg" or "176 lb"
    public static func weight(kg: Double, metric: Bool) -> String {
        "\(Int(weightValue(kg: kg, metric: metric).rounded())) \(metric ? "kg" : "lb")"
    }

    // MARK: Distance

    public static func distanceUnit(metric: Bool) -> String {
        metric ? "km" : "mi"
    }

    /// Distance as a number in the display unit (km or mi)
    public static func distanceValue(meters: Double, metric: Bool) -> Double {
        meters / (metric ? metersPerKilometer : metersPerMile)
    }

    public static func meters(fromDisplayValue value: Double, metric: Bool) -> Double {
        value * (metric ? metersPerKilometer : metersPerMile)
    }

    /// "1.20 km" or "0.75 mi"
    public static func distance(meters: Double, metric: Bool) -> String {
        String(format: "%.2f %@", distanceValue(meters: meters, metric: metric), distanceUnit(metric: metric))
    }

    /// Pace per km or mile, e.g. "5:12/km"
    public static func pace(meters: Double, duration: TimeInterval, metric: Bool) -> String? {
        let units = distanceValue(meters: meters, metric: metric)
        guard units > 0, duration > 0 else { return nil }
        return "\(TimeFormatter.formatClock(duration / units))/\(distanceUnit(metric: metric))"
    }
}
