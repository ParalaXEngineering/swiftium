import Foundation

/// A distributor whose part API Swiftium can query. The raw value is the CLI spelling.
public enum SupplierProvider: String, Codable, Sendable, CaseIterable {
    case digikey, mouser
}

/// Lifecycle values of the integrated Lifecycle column (library plan D2).
public enum SupplierLifecycle: String, Codable, Sendable, CaseIterable {
    case active = "Active", nrnd = "NRND", lastTimeBuy = "Last Time Buy", obsolete = "Obsolete", unknown = "Unknown"

    /// Maps a supplier's status text; anything not listed is `unknown` (the raw text stays on the part).
    /// ponytail: exact-string table from the values the official docs and responses show; extend it as new strings appear.
    public init(supplierStatus: String?) {
        switch supplierStatus?.trimmingCharacters(in: .whitespaces).lowercased() ?? "" {
        case "active", "new product", "new at mouser": self = .active
        case "not for new designs", "not recommended for new designs", "nrnd": self = .nrnd
        case "last time buy", "end of life", "eol": self = .lastTimeBuy
        case "obsolete": self = .obsolete
        default: self = .unknown
        }
    }
}

/// The supplier's ids of one parameter value (DigiKey `ParameterId`, `ValueId`): what a parametric filter of a series page takes.
public struct SupplierParameterID: Codable, Sendable, Equatable {
    public var parameterID: Int
    public var valueID: String
    public init(parameterID: Int, valueID: String) { self.parameterID = parameterID; self.valueID = valueID }
}

/// One packaging variation of a DigiKey product (Cut Tape, Tape and Reel...) with its own DigiKey number.
public struct SupplierVariation: Codable, Sendable, Equatable {
    public var packageType: String?
    public var digiKeyNumber: String
    public init(packageType: String?, digiKeyNumber: String) { self.packageType = packageType; self.digiKeyNumber = digiKeyNumber }
}

/// One page of a series fetch (add-component plan, section 4 step 1). `total` is the supplier's count of the whole filtered set, nil when it gave
/// none or the manufacturer could not be filtered server-side; `seriesFiltered` says the supplier applied a series filter (else the page is a
/// keyword guess the caller sifts). No stock, no pricing (owner decision 2026-11-15).
public struct SupplierSeriesPage: Sendable, Equatable {
    public var parts: [SupplierPart]
    public var total: Int?
    public var seriesFiltered: Bool
    public init(parts: [SupplierPart], total: Int? = nil, seriesFiltered: Bool = false) { self.parts = parts; self.total = total; self.seriesFiltered = seriesFiltered }
}

/// One supplier search result: the fields the record editor fills (suggestions the user confirms, plan D4).
public struct SupplierPart: Codable, Sendable, Equatable {
    public var provider: SupplierProvider
    public var manufacturer: String
    public var manufacturerPartNumber: String
    public var description: String
    public var datasheetURL: String?
    public var lifecycle: SupplierLifecycle
    /// The supplier's own status text, nil when it sent none.
    public var rawLifecycle: String?
    public var supplierPartNumber: String?
    public var productURL: String?
    /// The supplier's parametric data, name to value; a repeated name has its values joined by ", " in response order. Empty when none.
    public var parameters: [String: String] = [:]
    /// RoHS and REACH status in one form whatever the supplier's spelling (`normalizedRoHS`, `normalizedREACH`); nil when it sent none or "unknown".
    public var rohs: String?
    public var reach: String?
    /// The supplier's manufacturer id (DigiKey `Manufacturer.Id`), the series filter's manufacturer; nil when it sent none (Mouser).
    public var manufacturerID: String?
    /// Series name and id (DigiKey `Series`; "-" means none and reads as nil), the DigiKey base product number (`BaseProductNumber.Name`, shared by
    /// packaging-suffix variants), the category path deepest last ("Capacitors > Ceramic Capacitors") and the product photo URL.
    public var series: String?
    public var seriesID: String?
    public var baseNumber: String?
    public var category: String?
    public var photoURL: String?
    /// DigiKey packaging variations; empty for Mouser.
    public var variations: [SupplierVariation] = []
    /// The ids behind `parameters`, by parameter text (the first id of a repeated name); only the entries the supplier gave both ids for.
    public var parameterIDs: [String: SupplierParameterID] = [:]

    public init(provider: SupplierProvider, manufacturer: String, manufacturerPartNumber: String, description: String, datasheetURL: String? = nil,
                rawLifecycle: String? = nil, supplierPartNumber: String? = nil, productURL: String? = nil, parameters: [String: String] = [:],
                rohs: String? = nil, reach: String? = nil, manufacturerID: String? = nil, series: String? = nil, seriesID: String? = nil,
                baseNumber: String? = nil, category: String? = nil, photoURL: String? = nil, variations: [SupplierVariation] = [],
                parameterIDs: [String: SupplierParameterID] = [:]) {
        self.parameters = parameters; self.rohs = Self.normalizedRoHS(rohs); self.reach = Self.normalizedREACH(reach)
        self.provider = provider; self.manufacturer = manufacturer; self.manufacturerPartNumber = manufacturerPartNumber
        self.description = description; self.datasheetURL = datasheetURL.flatMap { $0.isEmpty ? nil : $0 }
        self.lifecycle = SupplierLifecycle(supplierStatus: rawLifecycle); self.rawLifecycle = rawLifecycle
        self.supplierPartNumber = supplierPartNumber; self.productURL = productURL.flatMap { $0.isEmpty ? nil : $0 }
        self.manufacturerID = manufacturerID; self.series = series; self.seriesID = seriesID; self.baseNumber = baseNumber; self.category = category
        self.photoURL = photoURL.flatMap { $0.isEmpty ? nil : $0 }; self.variations = variations; self.parameterIDs = parameterIDs
    }
    /// The keyword of a series search without a series filter (plan section 10 fallback): the series name, else the MPN's leading letters up to
    /// its first digit (`SMAJ5.0A` gives `SMAJ`), else the MPN itself.
    /// ponytail: a digit-leading MPN (`1N4148W-7-F`) searches itself and finds few siblings; cut at the first separator if such families matter.
    public var seriesKeyword: String {
        if let series, !series.isEmpty { return series }
        let letters = manufacturerPartNumber.prefix(while: \.isLetter)
        return letters.isEmpty ? manufacturerPartNumber : String(letters)
    }
    /// Case-insensitive equality of the name tokens (runs of letters and digits): `Littelfuse Inc.` is `LITTELFUSE INC`, not `Littelfuse`.
    /// ponytail: no corporate-suffix stripping; a series page is fetched from the seed's own provider, whose spelling is constant.
    public static func sameManufacturer(_ a: String, _ b: String) -> Bool {
        func tokens(_ s: String) -> [Substring] { s.lowercased().split { !$0.isLetter && !$0.isNumber } }
        let t = tokens(a)
        return !t.isEmpty && t == tokens(b)
    }
    /// Entries as the response lists them: skips a nameless or valueless one, joins the values of a repeated name.
    static func joinedParameters(_ entries: [(name: String?, value: String?)]) -> [String: String] {
        var result: [String: String] = [:]
        for case let (name?, value?) in entries {
            let name = name.trimmingCharacters(in: .whitespaces), value = value.trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, !value.isEmpty { result[name] = result[name].map { "\($0), \(value)" } ?? value }
        }
        return result
    }
    /// DigiKey `ROHS3 Compliant`, `RoHS Compliant`, Mouser `RoHS Compliant By Exemption`, `Non-RoHS`... as `RoHS Compliant`, `RoHS Compliant by Exemption`,
    /// `Not RoHS Compliant` or `Not Applicable`; another text stays as sent; nil for none, `Vendor undefined` or `Unknown`.
    /// ponytail: RoHS3 (2015/863) folds into RoHS Compliant, as today's compliance means RoHS3; keep it apart if an owner's column needs it.
    static func normalizedRoHS(_ text: String?) -> String? {
        guard let (text, key) = statusKey(text) else { return nil }
        if key.contains("not applicable") { return "Not Applicable" }
        if key.contains("non") || key.contains("not ") { return "Not RoHS Compliant" }
        if key.contains("exempt") { return "RoHS Compliant by Exemption" }
        if key.contains("compliant") || key == "rohs" || key == "rohs3" || key == "yes" { return "RoHS Compliant" }
        return text
    }
    /// DigiKey `REACH Unaffected` / `REACH Affected` (any casing, with or without the word REACH) as `REACH Unaffected`, `REACH Affected` or `Not Applicable`;
    /// another text stays as sent; nil for none, `Vendor undefined` or `Unknown`.
    static func normalizedREACH(_ text: String?) -> String? {
        guard let (text, key) = statusKey(text) else { return nil }
        if key.contains("not applicable") { return "Not Applicable" }
        if key.contains("unaffected") { return "REACH Unaffected" }
        if key.contains("affected") { return "REACH Affected" }
        return text
    }
    /// The trimmed text and its lowercased key with `-`/`_` as spaces; nil when empty or unknown.
    private static func statusKey(_ text: String?) -> (String, String)? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        let key = text.lowercased().replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        return key.contains("undefined") || key.contains("unknown") ? nil : (text, key)
    }

    private enum CodingKeys: String, CodingKey {
        case provider, manufacturer, manufacturerPartNumber, description, datasheetURL, lifecycle, rawLifecycle, supplierPartNumber, productURL, parameters, rohs, reach
        case manufacturerID, series, seriesID, baseNumber, category, photoURL, variations, parameterIDs
    }
    /// Hand-written only so data saved before `parameters` (then the series fields) existed still decodes.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decode(SupplierProvider.self, forKey: .provider); manufacturer = try c.decode(String.self, forKey: .manufacturer)
        manufacturerPartNumber = try c.decode(String.self, forKey: .manufacturerPartNumber); description = try c.decode(String.self, forKey: .description)
        datasheetURL = try c.decodeIfPresent(String.self, forKey: .datasheetURL); lifecycle = try c.decode(SupplierLifecycle.self, forKey: .lifecycle)
        rawLifecycle = try c.decodeIfPresent(String.self, forKey: .rawLifecycle); supplierPartNumber = try c.decodeIfPresent(String.self, forKey: .supplierPartNumber)
        productURL = try c.decodeIfPresent(String.self, forKey: .productURL); parameters = try c.decodeIfPresent([String: String].self, forKey: .parameters) ?? [:]
        rohs = try c.decodeIfPresent(String.self, forKey: .rohs); reach = try c.decodeIfPresent(String.self, forKey: .reach)
        manufacturerID = try c.decodeIfPresent(String.self, forKey: .manufacturerID); series = try c.decodeIfPresent(String.self, forKey: .series)
        seriesID = try c.decodeIfPresent(String.self, forKey: .seriesID); baseNumber = try c.decodeIfPresent(String.self, forKey: .baseNumber)
        category = try c.decodeIfPresent(String.self, forKey: .category); photoURL = try c.decodeIfPresent(String.self, forKey: .photoURL)
        variations = try c.decodeIfPresent([SupplierVariation].self, forKey: .variations) ?? []
        parameterIDs = try c.decodeIfPresent([String: SupplierParameterID].self, forKey: .parameterIDs) ?? [:]
    }
}

/// Decodes to nil instead of failing, so one malformed element of a response list does not fail the part.
struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: any Decoder) throws { value = try? T(from: decoder) }
}

/// A distributor part API. Sends only the typed keyword or MPN.
public protocol SupplierClient: Sendable {
    var provider: SupplierProvider { get }
    func search(keyword: String, limit: Int) async throws -> [SupplierPart]
    /// The part whose manufacturer part number equals `manufacturerPartNumber` (case-insensitive), nil when none does.
    func part(manufacturerPartNumber: String) async throws -> SupplierPart?
    /// The part whose supplier part number equals `supplierPartNumber` (case-insensitive) and carries it, nil when none does.
    func part(supplierPartNumber: String) async throws -> SupplierPart?
    /// One page (`limit` at most 50) of the seed's series from `offset`, the seed's manufacturer only; `packageFilter` narrows it to one parameter
    /// value where the supplier filters parametrically (DigiKey), else it is ignored. The default is a keyword search of `seed.seriesKeyword`
    /// sifted by manufacturer name, first page only.
    func seriesPage(of seed: SupplierPart, offset: Int, limit: Int, packageFilter: SupplierParameterID?) async throws -> SupplierSeriesPage
}

extension SupplierClient {
    public func seriesPage(of seed: SupplierPart, offset: Int, limit: Int, packageFilter: SupplierParameterID?) async throws -> SupplierSeriesPage {
        guard offset <= 0 else { return SupplierSeriesPage(parts: []) }
        return SupplierSeriesPage(parts: try await search(keyword: seed.seriesKeyword, limit: limit).filter { SupplierPart.sameManufacturer($0.manufacturer, seed.manufacturer) })
    }
    /// By supplier part number first, then by MPN when the number is empty or finds nothing (component detail plan, multi-supplier model).
    /// A number hit counts only when its supplier part number is the one asked (trimmed, case-insensitive). Nil when neither finds the part.
    public func part(supplierPartNumber: String, manufacturerPartNumber: String) async throws -> SupplierPart? {
        let number = supplierPartNumber.trimmingCharacters(in: .whitespaces), mpn = manufacturerPartNumber.trimmingCharacters(in: .whitespaces)
        if !number.isEmpty, let hit = try await part(supplierPartNumber: number), sameNumber(hit.supplierPartNumber, number) { return hit }
        return mpn.isEmpty ? nil : try await part(manufacturerPartNumber: mpn)
    }
}

/// Whether a part number a supplier sent is `asked` (both trimmed, case-insensitive).
func sameNumber(_ sent: String?, _ asked: String) -> Bool {
    sent?.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(asked.trimmingCharacters(in: .whitespaces)) == .orderedSame
}

extension SupplierPart {
    /// Replaces every occurrence of a secret in any text field (a response could echo a credential into a part).
    func redacting(_ secrets: [String]) -> SupplierPart {
        let secrets = secrets.filter { !$0.isEmpty }
        // A mark that itself contains a secret would leak it, so that case redacts to nothing.
        let mark = secrets.contains { "<redacted>".contains($0) } ? "" : "<redacted>"
        func r(_ s: String) -> String { secrets.reduce(s) { $0.replacingOccurrences(of: $1, with: mark) } }
        var p = self
        p.manufacturer = r(manufacturer); p.manufacturerPartNumber = r(manufacturerPartNumber); p.description = r(description)
        p.datasheetURL = datasheetURL.map(r); p.rawLifecycle = rawLifecycle.map(r)
        p.supplierPartNumber = supplierPartNumber.map(r); p.productURL = productURL.map(r); p.rohs = rohs.map(r); p.reach = reach.map(r)
        p.parameters = Dictionary(parameters.map { (r($0.key), r($0.value)) }, uniquingKeysWith: { first, _ in first })
        p.manufacturerID = manufacturerID.map(r); p.series = series.map(r); p.seriesID = seriesID.map(r); p.baseNumber = baseNumber.map(r)
        p.category = category.map(r); p.photoURL = photoURL.map(r)
        p.variations = variations.map { SupplierVariation(packageType: $0.packageType.map(r), digiKeyNumber: r($0.digiKeyNumber)) }
        p.parameterIDs = Dictionary(parameterIDs.map { (r($0.key), SupplierParameterID(parameterID: $0.value.parameterID, valueID: r($0.value.valueID))) },
                                    uniquingKeysWith: { first, _ in first })
        // A scrubbed status text gets the lifecycle it now reads as; an untouched one keeps its value (DigiKey's Discontinued / EndOfLife override).
        if p.rawLifecycle != rawLifecycle { p.lifecycle = SupplierLifecycle(supplierStatus: p.rawLifecycle) }
        return p
    }
}

/// The client for a stored credential; the app and the CLI both build clients here.
public func makeSupplierClient(_ credential: SupplierCredential, transport: any SupplierTransport = URLSessionSupplierTransport()) -> any SupplierClient {
    switch credential {
    case .digikey(let id, let secret): DigiKeyClient(clientID: id, clientSecret: secret, transport: transport)
    case .mouser(let key): MouserClient(apiKey: key, transport: transport)
    }
}

/// Supplier failures. Descriptions never contain credentials, tokens or request URLs; no supplier-controlled text (HTTP bodies, service messages) is ever included.
public enum SupplierError: Error, Sendable, Equatable, CustomStringConvertible {
    case missingCredential(SupplierProvider)
    case http(status: Int)
    case responseTooLarge(limit: Int)
    case invalidResponse(String)
    case service
    case transport
    case network(code: Int)
    case invalidRequest(String)
    case keychain(status: Int32)

    public var description: String {
        switch self {
        case .missingCredential(let p): "no \(p.rawValue) credential"
        case .http(let status): "supplier HTTP \(status)"
        case .responseTooLarge(let limit): "supplier response larger than \(limit) bytes"
        case .invalidResponse(let what): "unexpected supplier response (\(what))"
        case .service: "supplier reported an error"
        case .transport: "supplier request failed"
        case .network(let code): "supplier network error \(code)"
        case .invalidRequest(let what): "invalid supplier request: \(what)"
        case .keychain(let status): "Keychain error \(status)"
        }
    }
}

/// HTTP transport for supplier requests; tests inject a stub.
public protocol SupplierTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// Ephemeral URLSession transport: no cookies, cache or credential storage; 15 s request and 30 s resource timeouts;
/// stops reading past `limit` bytes. URL errors are reduced to their code (their text can carry the request URL).
public struct URLSessionSupplierTransport: SupplierTransport {
    public static let defaultLimit = 4 << 20
    let session: URLSession
    let limit: Int

    public init(limit: Int = Self.defaultLimit) {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil; c.httpShouldSetCookies = false; c.urlCache = nil; c.urlCredentialStorage = nil
        c.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        c.timeoutIntervalForRequest = 15; c.timeoutIntervalForResource = 30
        session = URLSession(configuration: c); self.limit = limit
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw SupplierError.invalidResponse("not HTTP") }
            // The status is judged from the headers, before any body is read: a 429 with a huge or broken body is still a 429.
            guard (200..<300).contains(http.statusCode) else { bytes.task.cancel(); throw SupplierError.http(status: http.statusCode) }
            if http.expectedContentLength > limit { bytes.task.cancel(); throw SupplierError.responseTooLarge(limit: limit) }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > limit { bytes.task.cancel(); throw SupplierError.responseTooLarge(limit: limit) }
            }
            return (data, http)
        } catch let error as URLError {
            throw SupplierError.network(code: error.code.rawValue)
        }
    }
}

/// Sends through `transport`, then refuses bodies over `limit` and non-2xx statuses; every other error becomes a text-free `SupplierError`.
func supplierSend(_ request: URLRequest, _ transport: any SupplierTransport, limit: Int = URLSessionSupplierTransport.defaultLimit) async throws -> Data {
    let data: Data, response: HTTPURLResponse
    do {
        (data, response) = try await transport.send(request)
    } catch let error as SupplierError {
        switch error {  // only text-free errors pass; others can carry the request URL
        case .responseTooLarge, .network, .http, .transport: throw error
        default: throw SupplierError.transport
        }
    } catch let error as URLError {
        throw SupplierError.network(code: error.code.rawValue)
    } catch {
        throw SupplierError.transport
    }
    guard (200..<300).contains(response.statusCode) else { throw SupplierError.http(status: response.statusCode) }
    guard data.count <= limit else { throw SupplierError.responseTooLarge(limit: limit) }
    return data
}

/// Decodes a supplier body, reporting only the failing key path (decoder messages never echo values, but stay terse).
func supplierDecode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
    do { return try JSONDecoder().decode(type, from: data) } catch let DecodingError.keyNotFound(key, context) {
        throw SupplierError.invalidResponse("missing " + (context.codingPath + [key]).map(\.stringValue).joined(separator: "."))
    } catch let DecodingError.typeMismatch(_, context) {
        throw SupplierError.invalidResponse("type at " + context.codingPath.map(\.stringValue).joined(separator: "."))
    } catch {
        throw SupplierError.invalidResponse("not JSON")
    }
}

func jsonRequest(_ url: URL, body: some Encodable) throws -> URLRequest {
    var r = URLRequest(url: url)
    r.httpMethod = "POST"
    r.setValue("application/json", forHTTPHeaderField: "Content-Type")
    r.setValue("application/json", forHTTPHeaderField: "Accept")
    r.httpBody = try JSONEncoder().encode(body)
    return r
}
