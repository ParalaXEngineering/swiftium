import Foundation

/// DigiKey Product Information v4 through 2-legged OAuth (client credentials). The token is kept in memory until shortly
/// before it expires and fetched again once when the API answers 401.
/// Official references: developer.digikey.com OAuth 2.0 2-legged flow and the Product Information v4 OpenAPI file.
public actor DigiKeyClient: SupplierClient, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public nonisolated let provider = SupplierProvider.digikey
    static let tokenURL = URL(string: "https://api.digikey.com/v1/oauth2/token")!
    static let baseURL = URL(string: "https://api.digikey.com/products/v4/")!

    let clientID: String
    let clientSecret: String
    let transport: any SupplierTransport
    let now: @Sendable () -> Date
    private var token: (value: String, expiry: Date)?
    /// Every access token this client has received: a replaced token can still be echoed by a late or overlapping response.
    private var heldTokens: [String] = []

    public init(clientID: String, clientSecret: String, transport: any SupplierTransport = URLSessionSupplierTransport(),
                now: @escaping @Sendable () -> Date = Date.init) {
        self.clientID = clientID; self.clientSecret = clientSecret; self.transport = transport; self.now = now
    }

    public nonisolated var description: String { "DigiKeyClient(<redacted>)" }
    public nonisolated var debugDescription: String { description }
    public nonisolated var customMirror: Mirror { Mirror(self, children: ["provider": provider]) }

    /// `limit` is clamped to 1...50 (the API's documented range).
    public func search(keyword: String, limit: Int) async throws -> [SupplierPart] {
        let response = try await keywordSearch(keyword, limit: limit)
        var seen = Set<String>()
        let unique = ((response.ExactMatches ?? []) + (response.Products ?? [])).map { redacted($0.part) }.filter {
            seen.insert($0.supplierPartNumber ?? "\($0.manufacturerPartNumber)|\($0.manufacturer)").inserted
        }
        return Array(unique.prefix(min(max(limit, 1), 50)))
    }

    public func part(manufacturerPartNumber mpn: String) async throws -> SupplierPart? {
        let response = try await keywordSearch(mpn, limit: 10)
        return ((response.ExactMatches ?? []) + (response.Products ?? []))
            .first { $0.ManufacturerProductNumber?.caseInsensitiveCompare(mpn) == .orderedSame }.map { redacted($0.part) }
    }

    private func redacted(_ part: SupplierPart) -> SupplierPart {
        part.redacting([clientID, clientSecret] + heldTokens)
    }

    /// ProductDetails for a DigiKey or manufacturer product number; nil on 404.
    public func productDetails(productNumber: String) async throws -> SupplierPart? {
        try await details(productNumber).map { redacted($0.part) }
    }

    /// ProductDetails by the DigiKey number: the hit is the product with a packaging variation of that number, which becomes its supplier part
    /// number (a Tape and Reel number stays itself instead of the Cut Tape default).
    public func part(supplierPartNumber number: String) async throws -> SupplierPart? {
        guard let product = try await details(number),
              let match = product.ProductVariations?.compactMap(\.DigiKeyProductNumber).first(where: { sameNumber($0, number) }) else { return nil }
        var part = product.part
        part.supplierPartNumber = match
        return redacted(part)
    }

    private func details(_ productNumber: String) async throws -> Product? {
        guard !productNumber.isEmpty else { throw SupplierError.invalidRequest("empty product number") }
        var request = URLRequest(url: URL(string: Self.baseURL.absoluteString + "search/\(Self.formEscaped(productNumber))/productdetails")!)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do { return try supplierDecode(DetailsResponse.self, try await authorized(request)).Product }
        catch SupplierError.http(status: 404) { return nil }
    }

    /// One page of the seed's series (add-component plan, section 4 step 1): `SeriesFilter` = the seed's series id, `ManufacturerFilter` = its
    /// manufacturer id, `packageFilter` as one `ParameterFilters` entry; `ProductsCount` is the total. Without a series id the keyword is
    /// `seed.seriesKeyword` and the manufacturer filter stays (`seriesFiltered` false). Without the seed's manufacturer id, the first answer's
    /// `FilterOptions.Manufacturers` facet gives it and the page is asked again; when no facet matches either, the page is sifted by name and
    /// `total` is nil (the count would include other manufacturers). Keywords is the series name beside the id filter: the OpenAPI file marks
    /// Keywords optional, but an empty keyword is unconfirmed on the live API. Response size: a page has the shape of a 50-result `search`,
    /// which runs under the 4 MiB transport bound, so the bound stays.
    public func seriesPage(of seed: SupplierPart, offset: Int, limit: Int, packageFilter: SupplierParameterID?) async throws -> SupplierSeriesPage {
        let keyword = seed.seriesKeyword
        var manufacturerID = seed.manufacturerID
        var response = try await keywordSearch(keyword, limit: limit, offset: offset, filters: FilterRequest(series: seed.seriesID, manufacturer: manufacturerID, package: packageFilter))
        if manufacturerID == nil,
           let facet = response.FilterOptions?.value?.Manufacturers?.first(where: { SupplierPart.sameManufacturer($0.Value ?? "", seed.manufacturer) })?.Id?.text {
            manufacturerID = facet
            response = try await keywordSearch(keyword, limit: limit, offset: offset, filters: FilterRequest(series: seed.seriesID, manufacturer: facet, package: packageFilter))
        }
        var parts = (response.Products ?? []).map { redacted($0.part) }
        if manufacturerID == nil { parts = parts.filter { SupplierPart.sameManufacturer($0.manufacturer, seed.manufacturer) } }
        return SupplierSeriesPage(parts: parts, total: manufacturerID == nil ? nil : response.ProductsCount, seriesFiltered: seed.seriesID != nil)
    }

    private func keywordSearch(_ keywords: String, limit: Int, offset: Int = 0, filters: FilterRequest? = nil) async throws -> KeywordResponse {
        guard !keywords.isEmpty, keywords.count <= 250 else { throw SupplierError.invalidRequest("keyword must be 1 to 250 characters") }
        let body = KeywordRequest(Keywords: keywords, Limit: min(max(limit, 1), 50), Offset: max(offset, 0), FilterOptionsRequest: filters)
        let request = try jsonRequest(Self.baseURL.appending(path: "search/keyword"), body: body)
        return try supplierDecode(KeywordResponse.self, try await authorized(request))
    }

    private func authorized(_ request: URLRequest) async throws -> Data {
        do { return try await supplierSend(signed(request, try await accessToken()), transport) }
        catch SupplierError.http(status: 401) {
            token = nil
            return try await supplierSend(signed(request, try await accessToken()), transport)
        }
    }

    private func signed(_ request: URLRequest, _ token: String) -> URLRequest {
        var r = request
        r.setValue(clientID, forHTTPHeaderField: "X-DIGIKEY-Client-Id")
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return r
    }

    /// ponytail: concurrent first calls may each fetch a token (actor reentrancy); share one in-flight Task if that matters.
    func accessToken() async throws -> String {
        if let token, token.expiry > now() { return token.value }
        var request = URLRequest(url: Self.tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let form = [("client_id", clientID), ("client_secret", clientSecret), ("grant_type", "client_credentials")]
        request.httpBody = Data(form.map { "\($0.0)=\(Self.formEscaped($0.1))" }.joined(separator: "&").utf8)
        let response = try supplierDecode(TokenResponse.self, try await supplierSend(request, transport))
        // A minute's margin so a token never expires in flight.
        token = (response.access_token, now().addingTimeInterval(max(0, Double(response.expires_in ?? 0) - 60)))
        heldTokens.append(response.access_token)
        return response.access_token
    }

    /// Percent-encodes everything but RFC 3986 unreserved characters (form values and path segments).
    static func formEscaped(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .init(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? "" }

    struct TokenResponse: Decodable { var access_token: String; var expires_in: Int? }
    struct KeywordRequest: Encodable { var Keywords: String; var Limit: Int; var Offset: Int; var FilterOptionsRequest: FilterRequest? }
    /// `FilterOptionsRequest` of the v4 OpenAPI file: `FilterId.Id` is a string, `ParametricCategory.ParameterId` an integer; an absent filter is omitted.
    struct FilterID: Encodable { var Id: String }
    struct ParameterFilter: Encodable { var ParameterId: Int; var FilterValues: [FilterID] }
    struct ParameterRequest: Encodable { var ParameterFilters: [ParameterFilter] }
    struct FilterRequest: Encodable {
        var SeriesFilter: [FilterID]?
        var ManufacturerFilter: [FilterID]?
        var ParameterFilterRequest: ParameterRequest?
        init(series: String?, manufacturer: String?, package: SupplierParameterID?) {
            SeriesFilter = series.map { [FilterID(Id: $0)] }; ManufacturerFilter = manufacturer.map { [FilterID(Id: $0)] }
            ParameterFilterRequest = package.map { ParameterRequest(ParameterFilters: [ParameterFilter(ParameterId: $0.parameterID, FilterValues: [FilterID(Id: $0.valueID)])]) }
        }
    }
    struct KeywordResponse: Decodable { var Products: [Product]?; var ExactMatches: [Product]?; var ProductsCount: Int?; var FilterOptions: Lossy<Facets>? }
    /// The facets of a keyword answer (`BaseFilterV4`: Id, Value, ProductCount); only the manufacturers are read, the series id comes with the seed.
    struct Facets: Decodable {
        struct Facet: Decodable { var Id: ID?; var Value: String? }
        var Manufacturers: [Facet]?
    }
    /// An id DigiKey sends as a number (`Manufacturer.Id`, `Series.Id`, `ParameterId`, a facet `Id`) or a string (`ValueId`), kept as text; anything else is nil.
    struct ID: Decodable {
        var text: String?
        init(from decoder: any Decoder) throws {
            let c = try decoder.singleValueContainer()
            text = (try? c.decode(Int.self)).map(String.init) ?? (try? c.decode(String.self))
        }
    }
    struct DetailsResponse: Decodable { var Product: Product? }
    struct Product: Decodable {
        struct Named: Decodable { var Id: ID?; var Name: String? }
        struct Text: Decodable { var ProductDescription: String?; var DetailedDescription: String? }
        struct Status: Decodable { var Status: String? }
        struct Variation: Decodable { var DigiKeyProductNumber: String?; var PackageType: Named? }
        /// `CategoryNode`; the path follows the first child down.
        struct CategoryNode: Decodable {
            var Name: String?
            var ChildCategories: [CategoryNode]?
            var path: [String] { (Name.map { [$0] } ?? []) + (ChildCategories?.first?.path ?? []) }
        }
        var ManufacturerProductNumber: String?
        var Manufacturer: Named?
        var Description: Text?
        var DatasheetUrl: String?
        var PhotoUrl: String?
        var ProductUrl: String?
        var ProductStatus: Status?
        var Discontinued: Bool?
        var EndOfLife: Bool?
        var ProductVariations: [Variation]?
        /// `BaseProduct` {Id, Name}: the number is its Name.
        var BaseProductNumber: Named?
        var Series: Named?
        var Category: Lossy<CategoryNode>?
        struct Parameter: Decodable { var ParameterId: ID?; var ParameterText: String?; var ValueId: ID?; var ValueText: String? }
        var Parameters: Lossy<[Lossy<Parameter>]>?
        /// RoHS and REACH live here, not in `Parameters`; a malformed block is dropped, never fails the part.
        struct Classes: Decodable { var RohsStatus: String?; var ReachStatus: String?; var MoistureSensitivityLevel: String?; var ExportControlClassNumber: String?; var HtsusCode: String? }
        var Classifications: Lossy<Classes>?

        /// The Cut Tape number when DigiKey lists one (owner 2026-11-14, DF-710), else the first variation's.
        var supplierPartNumber: String? {
            let numbers = ProductVariations?.filter { $0.DigiKeyProductNumber != nil } ?? []
            return (numbers.first { $0.PackageType?.Name?.localizedCaseInsensitiveContains("Cut Tape") == true } ?? numbers.first)?.DigiKeyProductNumber
        }

        /// The lifecycle reads the status text, raised to Obsolete by `Discontinued` and to Last Time Buy by `EndOfLife`; never lowered (an Obsolete status stays).
        var part: SupplierPart {
            let seriesName = (Series?.Name?.trimmingCharacters(in: .whitespaces)).flatMap { $0.isEmpty || $0 == "-" ? nil : $0 }
            let parameters = (Parameters?.value ?? []).compactMap { $0.value }
            var ids: [String: SupplierParameterID] = [:]
            for p in parameters {
                guard let text = p.ParameterText?.trimmingCharacters(in: .whitespaces), !text.isEmpty, ids[text] == nil,
                      let id = p.ParameterId?.text.flatMap({ Int($0) }), let value = p.ValueId?.text else { continue }
                ids[text] = SupplierParameterID(parameterID: id, valueID: value)
            }
            var part = SupplierPart(provider: .digikey, manufacturer: Manufacturer?.Name ?? "", manufacturerPartNumber: ManufacturerProductNumber ?? "",
                         description: Description?.ProductDescription ?? Description?.DetailedDescription ?? "",
                         datasheetURL: DatasheetUrl.map(Self.absolute),
                         rawLifecycle: ProductStatus?.Status, supplierPartNumber: supplierPartNumber,
                         productURL: ProductUrl,
                         parameters: SupplierPart.joinedParameters(parameters.map { ($0.ParameterText, $0.ValueText) } + [
                            ("Moisture Sensitivity Level (MSL)", Classifications?.value?.MoistureSensitivityLevel), ("ECCN", Classifications?.value?.ExportControlClassNumber),
                            ("HTSUS", Classifications?.value?.HtsusCode)]),
                         rohs: Classifications?.value?.RohsStatus, reach: Classifications?.value?.ReachStatus,
                         manufacturerID: Manufacturer?.Id?.text, series: seriesName, seriesID: seriesName == nil ? nil : Series?.Id?.text,
                         baseNumber: BaseProductNumber?.Name, category: (Category?.value?.path).flatMap { $0.isEmpty ? nil : $0.joined(separator: " > ") },
                         photoURL: PhotoUrl.map(Self.absolute),
                         variations: (ProductVariations ?? []).compactMap { v in v.DigiKeyProductNumber.map { SupplierVariation(packageType: v.PackageType?.Name, digiKeyNumber: $0) } },
                         parameterIDs: ids)
            if Discontinued == true { part.lifecycle = .obsolete } else if EndOfLife == true, part.lifecycle != .obsolete { part.lifecycle = .lastTimeBuy }
            return part
        }
        /// DigiKey sometimes sends a protocol-relative link.
        static func absolute(_ url: String) -> String { url.hasPrefix("//") ? "https:" + url : url }
    }
}
