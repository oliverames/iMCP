import CoreLocation
import Foundation
import OSLog
import Ontology
import WeatherKit

private let log = Logger.service("weather")

final class WeatherService: Service {
    static let shared = WeatherService()

    private let weatherService = WeatherKit.WeatherService.shared

    /// The attribution that WeatherKit requires, given once for a list of forecasts.
    ///
    /// Ontology includes it only in a forecast that is the root value,
    /// so a list of forecasts carries it on the enclosing document.
    private static let attribution: [String: Value] = [
        "provider": "Apple Weather",
        "attribution": "Weather data provided by Apple Weather",
        "attributionLink": "https://weatherkit.apple.com/legal-attribution.html",
    ]

    var tools: [Tool] {
        Tool(
            name: "weather_current",
            description:
                "Get current weather for a location",
            inputSchema: .object(
                properties: [
                    "latitude": .number(),
                    "longitude": .number(),
                ],
                required: ["latitude", "longitude"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Get Current Weather",
                readOnlyHint: true,
                openWorldHint: true
            ),
            meta: AppWidget.view.toolMeta(kind: "weather-current")
        ) { arguments in
            let (latitude, longitude) = try Self.coordinates(from: arguments)

            let location = CLLocation(latitude: latitude, longitude: longitude)
            let currentWeather = try await self.weatherService.weather(
                for: location,
                including: .current
            )

            return WeatherConditions(currentWeather)
        }

        Tool(
            name: "weather_daily",
            description: "Get daily weather forecast for a location",
            inputSchema: .object(
                properties: [
                    "latitude": .number(),
                    "longitude": .number(),
                    "days": .integer(
                        description: "Number of forecast days (max 10)",
                        default: 7,
                        minimum: 1,
                        maximum: 10
                    ),
                ],
                required: ["latitude", "longitude"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Get Daily Forecast",
                readOnlyHint: true,
                openWorldHint: true
            ),
            meta: AppWidget.view.toolMeta(kind: "weather-daily")
        ) { arguments in
            let (latitude, longitude) = try Self.coordinates(from: arguments)

            let days = Self.clampedCount(arguments["days"], default: 7, range: 1 ... 10)

            let location = CLLocation(latitude: latitude, longitude: longitude)
            let dailyForecast = try await self.weatherService.weather(
                for: location,
                including: .daily
            )

            return JSONLDGraph(
                dailyForecast.prefix(days).map { WeatherForecast($0) },
                properties: Self.attribution
            )
        }

        Tool(
            name: "weather_hourly",
            description: "Get hourly weather forecast for a location",
            inputSchema: .object(
                properties: [
                    "latitude": .number(),
                    "longitude": .number(),
                    "hours": .integer(
                        description: "Number of hours to forecast",
                        default: 24,
                        minimum: 1,
                        maximum: 240
                    ),
                ],
                required: ["latitude", "longitude"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Get Hourly Forecast",
                readOnlyHint: true,
                openWorldHint: true
            ),
            meta: AppWidget.view.toolMeta(kind: "weather-hourly")
        ) { arguments in
            let (latitude, longitude) = try Self.coordinates(from: arguments)

            let hours = Self.clampedCount(arguments["hours"], default: 24, range: 1 ... 240)

            let location = CLLocation(latitude: latitude, longitude: longitude)
            let hourlyForecasts = try await self.weatherService.weather(
                for: location,
                including: .hourly
            )

            return JSONLDGraph(
                hourlyForecasts.prefix(hours).map { WeatherForecast($0) },
                properties: Self.attribution
            )
        }

        Tool(
            name: "weather_minute",
            description: "Get minute-by-minute weather forecast for a location",
            inputSchema: .object(
                properties: [
                    "latitude": .number(),
                    "longitude": .number(),
                    "minutes": .integer(
                        description: "Number of minutes to forecast",
                        default: 60,
                        minimum: 1,
                        maximum: 120
                    ),
                ],
                required: ["latitude", "longitude"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Get Minute-by-Minute Forecast",
                readOnlyHint: true,
                openWorldHint: true
            )
        ) { arguments in
            let (latitude, longitude) = try Self.coordinates(from: arguments)

            let minutes = Self.clampedCount(arguments["minutes"], default: 60, range: 1 ... 120)

            let location = CLLocation(latitude: latitude, longitude: longitude)
            guard
                let minuteByMinuteForecast = try await self.weatherService.weather(
                    for: location,
                    including: .minute
                )
            else {
                throw NSError(
                    domain: "WeatherServiceError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "No minute-by-minute forecast available"]
                )
            }

            return JSONLDGraph(
                minuteByMinuteForecast.prefix(minutes).map { WeatherForecast($0) },
                properties: Self.attribution
            )
        }
    }

    private static func coordinates(from arguments: [String: Value]) throws -> (Double, Double) {
        let lat: Double? =
            switch arguments["latitude"] {
            case .double(let value): value
            case .int(let value): Double(value)
            default: nil
            }
        let lon: Double? =
            switch arguments["longitude"] {
            case .double(let value): value
            case .int(let value): Double(value)
            default: nil
            }
        guard let lat, let lon, lat.isFinite, lon.isFinite, (-90 ... 90).contains(lat), (-180 ... 180).contains(lon)
        else {
            log.error("Invalid coordinates")
            throw NSError(
                domain: "WeatherServiceError",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid coordinates"]
            )
        }
        return (lat, lon)
    }

    private static func clampedCount(_ value: Value?, default defaultValue: Int, range: ClosedRange<Int>) -> Int {
        switch value {
        case .int(let count):
            return count.clamped(to: range)
        case .double(let count) where count.isFinite:
            let clamped = Swift.max(Double(range.lowerBound), Swift.min(count, Double(range.upperBound)))
            return Int(clamped)
        default:
            return defaultValue
        }
    }
}

extension Int {
    fileprivate func clamped(to range: ClosedRange<Int>) -> Int {
        return Swift.max(range.lowerBound, Swift.min(self, range.upperBound))
    }
}
