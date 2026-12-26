import Foundation

/// A point in the document's top-left normalized coordinate space.
public struct NormalizedPoint: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x.clamped
        self.y = y.clamped
    }

    public init(_ point: CGPoint) {
        self.init(x: Double(point.x), y: Double(point.y))
    }

    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }
    public init(visionPoint: CGPoint) { self.init(x: visionPoint.x, y: 1 - visionPoint.y) }
    public var visionPoint: CGPoint { CGPoint(x: x, y: 1 - y) }
    public func pixelPoint(width: Int, height: Int) -> CGPoint { CGPoint(x: x * Double(width), y: y * Double(height)) }
    public init(pixelPoint: CGPoint, pixelWidth: Int, pixelHeight: Int) { self.init(x: pixelPoint.x / CGFloat(max(1, pixelWidth)), y: pixelPoint.y / CGFloat(max(1, pixelHeight))) }
}

/// A rectangle in the document's top-left normalized coordinate space.
public struct NormalizedRect: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        let left = x.clamped
        let top = y.clamped
        self.x = left
        self.y = top
        self.width = max(0, min(width, 1 - left))
        self.height = max(0, min(height, 1 - top))
    }

    public init(_ rect: CGRect, in size: CGSize) {
        let w = max(1, size.width)
        let h = max(1, size.height)
        self.init(x: rect.minX / w, y: rect.minY / h, width: rect.width / w, height: rect.height / h)
    }

    public var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var center: NormalizedPoint { NormalizedPoint(x: x + width / 2, y: y + height / 2) }

    public func clamped() -> Self { Self(x: x, y: y, width: width, height: height) }

    /// Converts a Vision bottom-left normalized rectangle to top-left coordinates.
    public init(visionRect: CGRect) {
        self.init(x: visionRect.minX, y: 1 - visionRect.maxY, width: visionRect.width, height: visionRect.height)
    }

    public static func fromVision(_ rect: CGRect) -> Self { Self(visionRect: rect) }

    public var visionRect: CGRect {
        CGRect(x: x, y: 1 - maxY, width: width, height: height)
    }

    public var toVisionRect: CGRect { visionRect }

    public func pixelRect(width pixelWidth: Int, height pixelHeight: Int) -> CGRect {
        CGRect(x: x * Double(pixelWidth), y: y * Double(pixelHeight), width: width * Double(pixelWidth), height: height * Double(pixelHeight))
    }

    public init(pixelRect: CGRect, pixelWidth: Int, pixelHeight: Int) {
        self.init(pixelRect, in: CGSize(width: max(1, pixelWidth), height: max(1, pixelHeight)))
    }

    public func insetBy(x dx: Double, y dy: Double) -> Self {
        Self(x: x - dx, y: y - dy, width: width + 2 * dx, height: height + 2 * dy)
    }
}

public enum SolidRedactionFill: String, Codable, CaseIterable, Sendable {
    case black
    case white
    case gray
    case autoBackground
}

public enum RedactionStyle: Codable, Hashable, Sendable {
    case pixelate
    case gaussianBlur
    case crystallize
    case solid(SolidRedactionFill)

    private enum CodingKeys: String, CodingKey { case kind, fill }
    private enum Kind: String, Codable { case pixelate, gaussianBlur, crystallize, solid }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .pixelate: try container.encode(Kind.pixelate, forKey: .kind)
        case .gaussianBlur: try container.encode(Kind.gaussianBlur, forKey: .kind)
        case .crystallize: try container.encode(Kind.crystallize, forKey: .kind)
        case let .solid(fill):
            try container.encode(Kind.solid, forKey: .kind)
            try container.encode(fill, forKey: .fill)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .pixelate: self = .pixelate
        case .gaussianBlur: self = .gaussianBlur
        case .crystallize: self = .crystallize
        case .solid: self = .solid(try container.decode(SolidRedactionFill.self, forKey: .fill))
        }
    }
}

public enum SensitiveCategory: String, Codable, CaseIterable, Sendable {
    case phone
    case email
    case identityCard
    case bankCard
    case ipAddress
    case apiKeyToken
    case passwordValue
    case urlSensitiveParameter

    public static var phoneNumber: Self { .phone }
    public static var idCard: Self { .identityCard }
    public static var password: Self { .passwordValue }
}

public enum RedactionGeometry: Codable, Hashable, Sendable {
    case rect(NormalizedRect)
    case stroke(points: [NormalizedPoint], normalizedWidth: Double)

    private enum CodingKeys: String, CodingKey { case kind, rect, points, normalizedWidth }
    private enum Kind: String, Codable { case rect, stroke }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .rect(rect):
            try c.encode(Kind.rect, forKey: .kind)
            try c.encode(rect, forKey: .rect)
        case let .stroke(points, width):
            try c.encode(Kind.stroke, forKey: .kind)
            try c.encode(points, forKey: .points)
            try c.encode(width.clamped, forKey: .normalizedWidth)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .rect: self = .rect(try c.decode(NormalizedRect.self, forKey: .rect))
        case .stroke:
            self = .stroke(points: try c.decode([NormalizedPoint].self, forKey: .points), normalizedWidth: try c.decode(Double.self, forKey: .normalizedWidth).clamped)
        }
    }
}

public enum RedactionSource: Codable, Hashable, Sendable {
    case manual
    case smartTextLine
    case smartSensitive(SensitiveCategory)
    case smartBarcode
    case smartFace

    private enum CodingKeys: String, CodingKey { case kind, category }
    private enum Kind: String, Codable { case manual, smartTextLine, smartSensitive, smartBarcode, smartFace }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .manual: try c.encode(Kind.manual, forKey: .kind)
        case .smartTextLine: try c.encode(Kind.smartTextLine, forKey: .kind)
        case let .smartSensitive(category):
            try c.encode(Kind.smartSensitive, forKey: .kind)
            try c.encode(category, forKey: .category)
        case .smartBarcode: try c.encode(Kind.smartBarcode, forKey: .kind)
        case .smartFace: try c.encode(Kind.smartFace, forKey: .kind)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .manual: self = .manual
        case .smartTextLine: self = .smartTextLine
        case .smartSensitive: self = .smartSensitive(try c.decode(SensitiveCategory.self, forKey: .category))
        case .smartBarcode: self = .smartBarcode
        case .smartFace: self = .smartFace
        }
    }
}

public struct RedactionItem: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public var geometry: RedactionGeometry
    public var style: RedactionStyle
    public var intensity: Double
    public var source: RedactionSource
    public var label: String?

    public init(id: UUID = UUID(), geometry: RedactionGeometry, style: RedactionStyle = .gaussianBlur, intensity: Double = 0.7, source: RedactionSource = .manual, label: String? = nil) {
        self.id = id
        self.geometry = geometry
        self.style = style
        self.intensity = intensity.clamped
        self.source = source
        self.label = label
    }
}

public struct RedactionDocument: Codable, Sendable {
    public private(set) var items: [RedactionItem]
    private var undoStack: [[RedactionItem]] = []
    private var redoStack: [[RedactionItem]] = []
    private var isRestoring = false

    public init(items: [RedactionItem] = []) { self.items = items }
    private enum CodingKeys: String, CodingKey { case items }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(items, forKey: .items)
    }
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        items = try container.decode([RedactionItem].self, forKey: .items)
    }
    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }
    public func item(id: UUID) -> RedactionItem? { items.first { $0.id == id } }

    @discardableResult public mutating func add(_ item: RedactionItem) -> UUID { record(); items.append(item); return item.id }
    @discardableResult public mutating func add(geometry: RedactionGeometry, style: RedactionStyle = .gaussianBlur, intensity: Double = 0.7, source: RedactionSource = .manual, label: String? = nil) -> RedactionItem {
        let item = RedactionItem(geometry: geometry, style: style, intensity: intensity, source: source, label: label)
        add(item)
        return item
    }
    @discardableResult public mutating func remove(id: UUID) -> RedactionItem? {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        record(); return items.remove(at: index)
    }
    public mutating func update(_ item: RedactionItem) { guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }; record(); items[i] = item }
    public mutating func clear() { guard items.isEmpty == false else { return }; record(); items.removeAll() }
    public mutating func undo() { guard let previous = undoStack.popLast() else { return }; redoStack.append(items); isRestoring = true; items = previous; isRestoring = false }
    public mutating func redo() { guard let next = redoStack.popLast() else { return }; undoStack.append(items); isRestoring = true; items = next; isRestoring = false }

    public mutating func setStyle(_ style: RedactionStyle, for id: UUID) { mutate(id) { $0.style = style } }
    public mutating func setIntensity(_ intensity: Double, for id: UUID) { mutate(id) { $0.intensity = intensity.clamped } }
    public mutating func updateStyle(for id: UUID, style: RedactionStyle) { setStyle(style, for: id) }
    public mutating func updateIntensity(for id: UUID, intensity: Double) { setIntensity(intensity, for: id) }
    public mutating func moveRect(id: UUID, by delta: NormalizedPoint) {
        mutate(id) {
            guard case let .rect(rect) = $0.geometry else { return }
            $0.geometry = .rect(NormalizedRect(x: rect.x + delta.x, y: rect.y + delta.y, width: rect.width, height: rect.height))
        }
    }
    public mutating func moveRect(id: UUID, by delta: CGPoint) {
        guard delta.x.isFinite, delta.y.isFinite else { return }
        guard let i = items.firstIndex(where: { $0.id == id }), case let .rect(rect) = items[i].geometry else { return }
        var copy = items[i]
        copy.geometry = .rect(NormalizedRect(x: rect.x + Double(delta.x), y: rect.y + Double(delta.y), width: rect.width, height: rect.height))
        guard copy != items[i] else { return }
        record(); items[i] = copy
    }
    public mutating func resizeRect(id: UUID, to rect: NormalizedRect) { mutate(id) { if case .rect = $0.geometry { $0.geometry = .rect(rect) } } }
    public func items(source: RedactionSource) -> [RedactionItem] { items.filter { $0.source == source } }
    public func items(matching category: SensitiveCategory) -> [RedactionItem] { items.filter { if case .smartSensitive(category) = $0.source { return true }; return false } }
    public mutating func removeAll(source: RedactionSource) { let old = items; items.removeAll { $0.source == source }; if old != items { undoStack.append(old); redoStack.removeAll() } }
    public mutating func removeAll(where predicate: (RedactionItem) -> Bool) { let old = items; items.removeAll(where: predicate); if old != items { undoStack.append(old); redoStack.removeAll() } }
    public mutating func clear(source: RedactionSource) { removeAll(source: source) }
    public mutating func addAll(_ newItems: [RedactionItem]) { guard newItems.isEmpty == false else { return }; record(); items.append(contentsOf: newItems) }
    public mutating func toggle(items newItems: [RedactionItem], source: RedactionSource) {
        let existing = items.filter { $0.source == source }
        if existing.isEmpty { addAll(newItems) } else { removeAll(source: source) }
    }
    public mutating func toggle(_ item: RedactionItem) { if items.contains(where: { $0.id == item.id }) { _ = remove(id: item.id) } else { add(item) } }

    private mutating func mutate(_ id: UUID, _ body: (inout RedactionItem) -> Void) { guard let i = items.firstIndex(where: { $0.id == id }) else { return }; var copy = items[i]; body(&copy); guard copy != items[i] else { return }; record(); items[i] = copy }
    private mutating func record() { guard !isRestoring else { return }; undoStack.append(items); redoStack.removeAll() }
}

private extension Double { var clamped: Double { min(1, max(0, self.isFinite ? self : 0)) } }
