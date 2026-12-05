import Foundation

/// Mouser Search API v1 (keyword and part-number search), authenticated by the `apiKey` query parameter.
/// Official reference: api.mouser.com/api/docs (Swagger). The request URL carries the key, so it never reaches an error.
public struct MouserClient: SupplierClient, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let provider = SupplierProvider.mouser
    static let baseURL = URL(string: "https://api.mouser.com/api/v1/search/")!
    let apiKey: String
    let transport: any SupplierTransport
    /// Every request starts through here: the shared pacer keeps Mouser under 30 requests per minute across clients and runs.
    let pacer: RequestPacer

    public init(apiKey: String, transport: any SupplierTransport = URLSessionSupplierTransport(), pacer: RequestPacer = .shared) {
        self.apiKey = apiKey; self.transport = transport; self.pacer = pacer
    }

    public var description: String { "MouserClient(<redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["provider": provider]) }

    /// `limit` is clamped to 1...50.
    public func search(keyword: String, limit: Int) async throws -> [SupplierPart] { try await keywordSearch(keyword, limit: limit, offset: 0) }

    /// Mouser has no series filter: the keyword search of `seed.seriesKeyword` paged by `startingRecord`, sifted by manufacturer name; `total` is nil
    /// (the result count is the keyword's, not the series') and `packageFilter` is ignored.
    public func seriesPage(of seed: SupplierPart, offset: Int, limit: Int, packageFilter: SupplierParameterID?) async throws -> SupplierSeriesPage {
        SupplierSeriesPage(parts: try await keywordSearch(seed.seriesKeyword, limit: limit, offset: offset).filter { SupplierPart.sameManufacturer($0.manufacturer, seed.manufacturer) })
    }

    private func keywordSearch(_ keyword: String, limit: Int, offset: Int) async throws -> [SupplierPart] {
        guard !keyword.isEmpty else { throw SupplierError.invalidRequest("empty keyword") }
        return try await send("keyword", KeywordRoot(SearchByKeywordRequest: .init(keyword: keyword, records: min(max(limit, 1), 50), startingRecord: max(offset, 0))))
            .map { $0.redacting([apiKey]) }
    }

    public func part(manufacturerPartNumber mpn: String) async throws -> SupplierPart? {
        try await exact(mpn).first { $0.manufacturerPartNumber.caseInsensitiveCompare(mpn) == .orderedSame }?.redacting([apiKey])
    }

    /// The part-number search takes Mouser numbers too; the hit is the part whose Mouser number is `number`.
    public func part(supplierPartNumber number: String) async throws -> SupplierPart? {
        try await exact(number).first { sameNumber($0.supplierPartNumber, number) }?.redacting([apiKey])
    }

    private func exact(_ number: String) async throws -> [SupplierPart] {
        // The field takes up to ten `|`-separated numbers; one number must not become several.
        guard !number.isEmpty, !number.contains("|") else { throw SupplierError.invalidRequest("part number must be one non-empty number") }
        return try await send("partnumber", PartRoot(SearchByPartRequest: .init(mouserPartNumber: number, partSearchOptions: "Exact")))
    }

    func request(_ endpoint: String, _ body: some Encodable) throws -> URLRequest {
        var url = Self.baseURL.appending(path: endpoint)
        url.append(queryItems: [.init(name: "apiKey", value: apiKey)])
        return try jsonRequest(url, body: body)
    }

    private func send(_ endpoint: String, _ body: some Encodable) async throws -> [SupplierPart] {
        let urlRequest = try request(endpoint, body)
        let transport = transport
        let data = try await pacer.run { try await supplierSend(urlRequest, transport) }
        let response = try supplierDecode(Response.self, data)
        if let errors = response.Errors, !errors.isEmpty {
            throw SupplierError.service  // messages can echo the request, so none is kept
        }
        return response.SearchResults?.Parts?.map(\.part) ?? []
    }

    struct KeywordRoot: Encodable {
        struct Request: Encodable { var keyword: String; var records: Int; var startingRecord: Int }
        var SearchByKeywordRequest: Request
    }
    struct PartRoot: Encodable {
        struct Request: Encodable { var mouserPartNumber: String; var partSearchOptions: String }
        var SearchByPartRequest: Request
    }
    struct Response: Decodable {
        struct Failure: Decodable {}
        struct Results: Decodable { var Parts: [Part]? }
        var Errors: [Failure]?
        var SearchResults: Results?
    }
    struct Part: Decodable {
        var Manufacturer: String?
        var ManufacturerPartNumber: String?
        var Description: String?
        var DataSheetUrl: String?
        var ProductDetailUrl: String?
        var MouserPartNumber: String?
        var LifecycleStatus: String?
        var ProductAttributes: Lossy<[Lossy<Attribute>]>?
        struct Attribute: Decodable { var AttributeName: String?; var AttributeValue: String? }
        var ROHSStatus: String?
        /// Trade codes (ECCN, USHTS...) as parameters; an entry named like REACH is the REACH status.
        var ProductCompliance: Lossy<[Lossy<Compliance>]>?
        struct Compliance: Decodable { var ComplianceName: String?; var ComplianceValue: String? }

        var part: SupplierPart {
            SupplierPart(provider: .mouser, manufacturer: Manufacturer ?? "", manufacturerPartNumber: ManufacturerPartNumber ?? "",
                         description: Description ?? "", datasheetURL: DataSheetUrl, rawLifecycle: LifecycleStatus,
                         supplierPartNumber: MouserPartNumber, productURL: ProductDetailUrl,
                         parameters: SupplierPart.joinedParameters((ProductAttributes?.value ?? []).compactMap { $0.value }.map { ($0.AttributeName, $0.AttributeValue) }
                            + compliance.filter { $0.ComplianceName?.localizedCaseInsensitiveContains("REACH") != true }.map { ($0.ComplianceName, $0.ComplianceValue) }),
                         rohs: ROHSStatus, reach: compliance.first { $0.ComplianceName?.localizedCaseInsensitiveContains("REACH") == true }?.ComplianceValue)
        }
        private var compliance: [Compliance] { (ProductCompliance?.value ?? []).compactMap(\.value) }
    }
}
