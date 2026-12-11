import CoreLocation
import Foundation
import MapKit
import OSLog
import Ontology

private let log = Logger.service("location")

final class LocationService: NSObject, Service, CLLocationManagerDelegate {
    private let locationManager = {
        let manager = CLLocationManager()
        manager.activityType = .other
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = true
        return manager
    }()
    @MainActor private var latestLocation: CLLocation?
    @MainActor private var locationWaiters: [UUID: CheckedContinuation<CLLocation, Error>] = [:]
    @MainActor private var authorizationTask: Task<Void, Error>?
    @MainActor private var authorizationContinuation: CheckedContinuation<Void, Error>?
    private static let locationFreshnessWindow: TimeInterval = 60
    private static let authorizationTimeout: Duration = .seconds(30)

    static let shared = LocationService()

    override init() {
        log.debug("Initializing location service")

        super.init()
        locationManager.delegate = self
    }

    deinit {
        log.info("Deinitializing location service, stopping updates...")
        locationManager.stopUpdatingLocation()
    }

    var isActivated: Bool {
        get async {
            return isAuthorized
        }
    }

    private var isAuthorized: Bool {
        switch locationManager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            return true
        default:
            return false
        }
    }

    @MainActor
    func activate() async throws {
        if let authorizationTask {
            return try await authorizationTask.value
        }

        let task = Task { try await self.requestAuthorization() }
        authorizationTask = task
        defer { authorizationTask = nil }
        try await task.value
    }

    @MainActor
    private func requestAuthorization() async throws {
        let status = locationManager.authorizationStatus
        switch status {
        case .authorizedWhenInUse, .authorizedAlways:
            log.debug("Location access authorized")
            return
        case .denied, .restricted:
            log.error("Location access denied")
            throw NSError(
                domain: "LocationServiceError",
                code: 7,
                userInfo: [NSLocalizedDescriptionKey: "Location access denied"]
            )
        case .notDetermined:
            guard CLLocationManager.locationServicesEnabled() else {
                throw NSError(
                    domain: "LocationServiceError",
                    code: 7,
                    userInfo: [NSLocalizedDescriptionKey: "Location services are disabled"]
                )
            }
        @unknown default:
            log.error("Unknown location authorization status")
            throw NSError(
                domain: "LocationServiceError",
                code: 8,
                userInfo: [NSLocalizedDescriptionKey: "Unknown authorization status"]
            )
        }

        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            self.authorizationContinuation = continuation
            locationManager.delegate = self
            log.debug("Requesting location access")
            locationManager.requestWhenInUseAuthorization()

            Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.authorizationTimeout)
                guard let self, let pending = self.authorizationContinuation else { return }
                self.authorizationContinuation = nil
                pending.resume(
                    throwing: NSError(
                        domain: "LocationServiceError",
                        code: 9,
                        userInfo: [NSLocalizedDescriptionKey: "Location authorization timed out"]
                    )
                )
            }
        }
    }

    @MainActor
    private func fetchCurrentLocation() async throws -> CLLocation {
        if let location = latestLocation,
            abs(location.timestamp.timeIntervalSinceNow) < Self.locationFreshnessWindow
        {
            return location
        }

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let shouldStart = locationWaiters.isEmpty
                locationWaiters[waiterID] = continuation
                if shouldStart {
                    locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
                    locationManager.startUpdatingLocation()
                }
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(10))
                    self?.failLocationWaiter(
                        id: waiterID,
                        error: NSError(
                            domain: "LocationServiceError",
                            code: 2,
                            userInfo: [NSLocalizedDescriptionKey: "Failed to get location"]
                        )
                    )
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.failLocationWaiter(id: waiterID, error: CancellationError())
            }
        }
    }

    @MainActor
    private func failLocationWaiter(id: UUID, error: Error) {
        guard let continuation = locationWaiters.removeValue(forKey: id) else { return }
        if locationWaiters.isEmpty {
            locationManager.stopUpdatingLocation()
        }
        continuation.resume(throwing: error)
    }

    var tools: [Tool] {
        Tool(
            name: "location_current",
            description: "Get the user's current location",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Get Current Location",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ in
            try await self.activate()
            let location = try await self.fetchCurrentLocation()
            return GeoCoordinates(location)
        }

        Tool(
            name: "location_geocode",
            description: """
                Convert a postal address to geographic coordinates.
                Place names can resolve to unrelated street addresses.
                Use maps_search for place names, businesses, and landmarks.
                """,
            inputSchema: .object(
                properties: [
                    "address": .string(
                        description: "Postal address to geocode"
                    )
                ],
                required: ["address"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Geocode Address",
                readOnlyHint: true,
                openWorldHint: true
            )
        ) { arguments in
            guard let address = arguments["address"]?.stringValue else {
                throw NSError(
                    domain: "LocationServiceError",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Invalid address"]
                )
            }

            #if os(iOS)
                return try await Self.geocodeModern(address: address)
            #else
                if #available(macOS 26.0, *) {
                    return try await Self.geocodeModern(address: address)
                }
                return try await Self.geocodeLegacy(address: address)
            #endif
        }

        Tool(
            name: "location_reverse-geocode",
            description: "Convert geographic coordinates to an address",
            inputSchema: .object(
                properties: [
                    "latitude": .number(),
                    "longitude": .number(),
                ],
                required: ["latitude", "longitude"]
            ),
            annotations: .init(
                title: "Reverse Geocode Location",
                readOnlyHint: true,
                openWorldHint: true
            )
        ) { arguments in
            guard let latitude = arguments["latitude"]?.doubleValue ?? arguments["latitude"]?.intValue.map(Double.init),
                let longitude = arguments["longitude"]?.doubleValue
                    ?? arguments["longitude"]?.intValue.map(Double.init),
                latitude.isFinite, longitude.isFinite,
                (-90.0 ... 90.0).contains(latitude),
                (-180.0 ... 180.0).contains(longitude)
            else {
                log.error("Invalid coordinates")
                throw NSError(
                    domain: "LocationServiceError",
                    code: 5,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Invalid coordinates (latitude must be -90...90, longitude -180...180)"
                    ]
                )
            }

            #if os(iOS)
                return try await Self.reverseModern(latitude: latitude, longitude: longitude)
            #else
                if #available(macOS 26.0, *) {
                    return try await Self.reverseModern(latitude: latitude, longitude: longitude)
                }
                return try await Self.reverseLegacy(latitude: latitude, longitude: longitude)
            #endif
        }
    }

    @available(iOS 26.0, macOS 26.0, *)
    private static func geocodeModern(address: String) async throws -> Value {
        guard let request = MKGeocodingRequest(addressString: address) else {
            throw NSError(
                domain: "LocationServiceError",
                code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey: "No location found for address"
                ]
            )
        }
        let items = try await request.mapItems
        guard let item = items.first else {
            throw NSError(
                domain: "LocationServiceError",
                code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey: "No location found for address"
                ]
            )
        }
        return placeResult(
            latitude: item.location.coordinate.latitude,
            longitude: item.location.coordinate.longitude,
            name: item.name,
            representations: item.addressRepresentations
        )
    }

    @available(iOS 26.0, macOS 26.0, *)
    private static func reverseModern(latitude: Double, longitude: Double) async throws -> Value {
        guard
            let request = MKReverseGeocodingRequest(
                location: CLLocation(latitude: latitude, longitude: longitude)
            )
        else {
            throw NSError(
                domain: "LocationServiceError",
                code: 6,
                userInfo: [
                    NSLocalizedDescriptionKey: "No address found for location"
                ]
            )
        }
        let items = try await request.mapItems
        guard let item = items.first else {
            throw NSError(
                domain: "LocationServiceError",
                code: 6,
                userInfo: [
                    NSLocalizedDescriptionKey: "No address found for location"
                ]
            )
        }
        return placeResult(
            latitude: latitude,
            longitude: longitude,
            name: item.name,
            representations: item.addressRepresentations
        )
    }

    #if !os(iOS)
        /// CLGeocoder geocoding, for macOS before the MapKit requests (deprecated there, still needed).
        private static func geocodeLegacy(address: String) async throws -> Value {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Value, Error>) in
                CLGeocoder().geocodeAddressString(address) { placemarks, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let placemark = placemarks?.first, let location = placemark.location else {
                        continuation.resume(
                            throwing: NSError(
                                domain: "LocationServiceError",
                                code: 4,
                                userInfo: [
                                    NSLocalizedDescriptionKey: "No location found for address"
                                ]
                            )
                        )
                        return
                    }
                    continuation.resume(
                        returning: placeResult(
                            latitude: location.coordinate.latitude,
                            longitude: location.coordinate.longitude,
                            placemark: placemark
                        )
                    )
                }
            }
        }

        private static func reverseLegacy(latitude: Double, longitude: Double) async throws -> Value {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Value, Error>) in
                CLGeocoder()
                    .reverseGeocodeLocation(
                        CLLocation(latitude: latitude, longitude: longitude)
                    ) { placemarks, error in
                        if let error {
                            continuation.resume(throwing: error)
                            return
                        }
                        guard let placemark = placemarks?.first else {
                            continuation.resume(
                                throwing: NSError(
                                    domain: "LocationServiceError",
                                    code: 6,
                                    userInfo: [
                                        NSLocalizedDescriptionKey: "No address found for location"
                                    ]
                                )
                            )
                            return
                        }
                        continuation.resume(
                            returning: placeResult(
                                latitude: latitude,
                                longitude: longitude,
                                placemark: placemark
                            )
                        )
                    }
            }
        }
    #endif

    #if !os(iOS)
        /// A schema.org Place from a CLPlacemark, for systems before the MapKit geocoding requests.
        private static func placeResult(
            latitude: Double,
            longitude: Double,
            placemark: CLPlacemark
        ) -> Value {
            var result: [String: Value] = [
                "@context": .string("https://schema.org"),
                "@type": .string("Place"),
                "geo": .object([
                    "latitude": .double(latitude),
                    "longitude": .double(longitude),
                ]),
            ]
            if let name = placemark.name { result["name"] = .string(name) }
            var addressComponents: [String: Value] = [:]
            if let thoroughfare = placemark.thoroughfare {
                addressComponents["streetAddress"] = .string(thoroughfare)
            }
            if let locality = placemark.locality {
                addressComponents["addressLocality"] = .string(locality)
            }
            if let administrativeArea = placemark.administrativeArea {
                addressComponents["addressRegion"] = .string(administrativeArea)
            }
            if let postalCode = placemark.postalCode {
                addressComponents["postalCode"] = .string(postalCode)
            }
            if let country = placemark.country {
                addressComponents["addressCountry"] = .string(country)
            }
            if !addressComponents.isEmpty {
                result["address"] = .object(addressComponents)
            }
            return .object(result)
        }
    #endif

    /// A schema.org Place from a geocoded map item. The new MapKit requests expose fewer
    /// address components than CLPlacemark did, so the street and postal code come from
    /// the first lines of the full address representation when it has them.
    @available(iOS 26.0, macOS 26.0, *)
    private static func placeResult(
        latitude: Double,
        longitude: Double,
        name: String?,
        representations: MKAddressRepresentations?
    ) -> Value {
        var result: [String: Value] = [
            "@context": .string("https://schema.org"),
            "@type": .string("Place"),
            "geo": .object([
                "latitude": .double(latitude),
                "longitude": .double(longitude),
            ]),
        ]
        if let name { result["name"] = .string(name) }
        var addressComponents: [String: Value] = [:]
        if let representations {
            if let city = representations.cityName {
                addressComponents["addressLocality"] = .string(city)
                if let withContext = representations.cityWithContext, withContext.hasPrefix(city + ",") {
                    let region = String(withContext.dropFirst(city.count + 1))
                        .trimmingCharacters(in: .whitespaces)
                    if !region.isEmpty { addressComponents["addressRegion"] = .string(region) }
                }
            }
            if let regionName = representations.regionName {
                addressComponents["addressCountry"] = .string(regionName)
            }
            if let full = representations.fullAddress(includingRegion: true, singleLine: false) {
                let lines = full.components(separatedBy: "\n")
                if let first = lines.first, !first.isEmpty {
                    addressComponents["streetAddress"] = .string(first)
                }
                if lines.count >= 2, let zip = lines[1].split(separator: " ").last, !zip.isEmpty {
                    addressComponents["postalCode"] = .string(String(zip))
                }
            }
        }
        if !addressComponents.isEmpty {
            result["address"] = .object(addressComponents)
        }
        return .object(result)
    }

    // MARK: - CLLocationManagerDelegate

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        log.debug("Location manager did update locations")
        guard let location = locations.last else { return }
        Task { @MainActor in
            self.latestLocation = location
            let waiters = self.locationWaiters.values
            self.locationWaiters.removeAll()
            self.locationManager.stopUpdatingLocation()
            for waiter in waiters {
                waiter.resume(returning: location)
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        log.error("Location manager failed with error: \(error.localizedDescription)")
        Task { @MainActor in
            guard !self.locationWaiters.isEmpty else {
                self.locationManager.stopUpdatingLocation()
                return
            }
            let clError = error as? CLError
            // `locationUnknown` is transient while CoreLocation searches for a fix.
            guard clError?.code != .locationUnknown else { return }
            let waiters = self.locationWaiters.values
            self.locationWaiters.removeAll()
            self.locationManager.stopUpdatingLocation()
            for waiter in waiters {
                waiter.resume(throwing: error)
            }
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            self.completeAuthorization(status)
        }
    }

    @MainActor
    private func completeAuthorization(_ status: CLAuthorizationStatus) {
        switch status {
        case .authorizedWhenInUse, .authorizedAlways:
            log.debug("Location access authorized")
            authorizationContinuation?.resume()
            authorizationContinuation = nil
        case .denied, .restricted:
            log.error("Location access denied")
            authorizationContinuation?.resume(
                throwing: NSError(
                    domain: "LocationServiceError",
                    code: 7,
                    userInfo: [NSLocalizedDescriptionKey: "Location access denied"]
                )
            )
            authorizationContinuation = nil
        case .notDetermined:
            log.debug("Location access not determined")
            // Wait for the user to make a choice
            break
        @unknown default:
            log.error("Unknown location authorization status")
            authorizationContinuation?.resume(
                throwing: NSError(
                    domain: "LocationServiceError",
                    code: 8,
                    userInfo: [NSLocalizedDescriptionKey: "Unknown authorization status"]
                )
            )
            authorizationContinuation = nil
        }
    }
}
