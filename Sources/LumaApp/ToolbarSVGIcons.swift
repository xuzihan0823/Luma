import SwiftUI

/// Resolution-independent vector icons defined with standard 24×24 SVG `<path d="...">` geometry.
enum ToolbarSVGIcon: String, CaseIterable {
    case pin
    case copy
    case save
    case ocr
    case translate
    case blur
    case close
    case check

    var viewBoxSize: CGFloat { 24 }

    /// Standard SVG `<path d="...">` definitions (24×24 viewBox, uniform stroke geometry).
    var svgPaths: [String] {
        switch self {
        case .pin:
            return [
                "M14.5 3.5 L20.5 9.5",
                "M15.5 4.5 L9.8 10.2 L6.5 10.5 L5.5 11.5 L12.5 18.5 L13.5 17.5 L13.8 14.2 L19.5 8.5",
                "M9 15 L3.5 20.5"
            ]
        case .copy:
            return [
                "M10.9 8.5 H17.1 C18.43 8.5 19.5 9.57 19.5 10.9 V17.1 C19.5 18.43 18.43 19.5 17.1 19.5 H10.9 C9.57 19.5 8.5 18.43 8.5 17.1 V10.9 C8.5 9.57 9.57 8.5 10.9 8.5 Z",
                "M15.5 8.5 V6.9 C15.5 5.57 14.43 4.5 13.1 4.5 H6.9 C5.57 4.5 4.5 5.57 4.5 6.9 V13.1 C4.5 14.43 5.57 15.5 6.9 15.5 H8.5"
            ]
        case .save:
            return [
                "M12 4.5 V15",
                "M8 11.2 L12 15.2 L16 11.2",
                "M4.5 15.5 V17.5 C4.5 18.88 5.62 20 7 20 H17 C18.38 20 19.5 18.88 19.5 17.5 V15.5"
            ]
        case .ocr:
            return [
                "M4 8.5 V6.2 C4 5 5 4 6.2 4 H8.5",
                "M15.5 4 H17.8 C19 4 20 5 20 6.2 V8.5",
                "M4 15.5 V17.8 C4 19 5 20 6.2 20 H8.5",
                "M15.5 20 H17.8 C19 20 20 19 20 17.8 V15.5",
                "M8 9.5 H16",
                "M8 12.5 H16",
                "M8 15.5 H13"
            ]
        case .translate:
            return [
                "M4 6.5 H14",
                "M9 4 V6.5",
                "M12 6.5 Q10.5 11.5 5 15",
                "M6.5 9.5 Q8.5 12.2 12 14.5",
                "M13 20 L16.8 11 L20.5 20",
                "M14.3 17.2 H19.2"
            ]
        case .blur:
            return [
                "M5 6 H19 M5 10 H19 M5 14 H19 M5 18 H19",
                "M6 4 V20 M10 4 V20 M14 4 V20 M18 4 V20"
            ]
        case .close:
            return [
                "M6.5 6.5 L17.5 17.5",
                "M17.5 6.5 L6.5 17.5"
            ]
        case .check:
            return [
                "M5.5 12.5 L10 17 L18.5 7.5"
            ]
        }
    }
}

struct SVGIconView: View {
    let icon: ToolbarSVGIcon
    var size: CGFloat = 17
    var lineWidth: CGFloat = 1.75

    var body: some View {
        SVGMultiPathShape(paths: icon.svgPaths, viewBox: icon.viewBoxSize)
            .stroke(
                style: StrokeStyle(
                    lineWidth: lineWidth,
                    lineCap: .round,
                    lineJoin: .round
                )
            )
            .frame(width: size, height: size)
    }
}

private struct SVGMultiPathShape: Shape {
    let paths: [String]
    let viewBox: CGFloat

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / max(1, viewBox)
        let offsetX = rect.minX + (rect.width - viewBox * scale) / 2
        let offsetY = rect.minY + (rect.height - viewBox * scale) / 2

        var combined = Path()
        for d in paths {
            combined.addPath(SVGPathParser.parse(d, scale: scale, offsetX: offsetX, offsetY: offsetY))
        }
        return combined
    }
}

/// Lightweight SVG path data parser supporting M/m, L/l, H/h, V/v, C/c, Q/q, Z/z commands.
private enum SVGPathParser {
    static func parse(_ data: String, scale: CGFloat, offsetX: CGFloat, offsetY: CGFloat) -> Path {
        var path = Path()
        let tokens = tokenize(data)
        var index = 0
        var current = CGPoint.zero
        var subpathStart = CGPoint.zero
        var activeCommand: Character = "M"

        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: offsetX + x * scale, y: offsetY + y * scale)
        }

        func nextNumber() -> CGFloat? {
            guard index < tokens.count, let value = Double(tokens[index]) else { return nil }
            index += 1
            return CGFloat(value)
        }

        while index < tokens.count {
            let token = tokens[index]
            if token.count == 1, let ch = token.first, ch.isLetter {
                activeCommand = ch
                index += 1
                if ch == "Z" || ch == "z" {
                    path.closeSubpath()
                    current = subpathStart
                }
                continue
            }

            switch activeCommand {
            case "M", "m":
                guard let x = nextNumber(), let y = nextNumber() else { return path }
                let target = activeCommand == "M" ? CGPoint(x: x, y: y) : CGPoint(x: current.x + x, y: current.y + y)
                path.move(to: pt(target.x, target.y))
                current = target
                subpathStart = target
                activeCommand = activeCommand == "M" ? "L" : "l"

            case "L", "l":
                guard let x = nextNumber(), let y = nextNumber() else { return path }
                let target = activeCommand == "L" ? CGPoint(x: x, y: y) : CGPoint(x: current.x + x, y: current.y + y)
                path.addLine(to: pt(target.x, target.y))
                current = target

            case "H", "h":
                guard let x = nextNumber() else { return path }
                let targetX = activeCommand == "H" ? x : current.x + x
                current = CGPoint(x: targetX, y: current.y)
                path.addLine(to: pt(current.x, current.y))

            case "V", "v":
                guard let y = nextNumber() else { return path }
                let targetY = activeCommand == "V" ? y : current.y + y
                current = CGPoint(x: current.x, y: targetY)
                path.addLine(to: pt(current.x, current.y))

            case "C", "c":
                guard let x1 = nextNumber(), let y1 = nextNumber(),
                      let x2 = nextNumber(), let y2 = nextNumber(),
                      let x = nextNumber(), let y = nextNumber() else { return path }
                let c1 = activeCommand == "C" ? CGPoint(x: x1, y: y1) : CGPoint(x: current.x + x1, y: current.y + y1)
                let c2 = activeCommand == "C" ? CGPoint(x: x2, y: y2) : CGPoint(x: current.x + x2, y: current.y + y2)
                let end = activeCommand == "C" ? CGPoint(x: x, y: y) : CGPoint(x: current.x + x, y: current.y + y)
                path.addCurve(to: pt(end.x, end.y), control1: pt(c1.x, c1.y), control2: pt(c2.x, c2.y))
                current = end

            case "Q", "q":
                guard let x1 = nextNumber(), let y1 = nextNumber(),
                      let x = nextNumber(), let y = nextNumber() else { return path }
                let c = activeCommand == "Q" ? CGPoint(x: x1, y: y1) : CGPoint(x: current.x + x1, y: current.y + y1)
                let end = activeCommand == "Q" ? CGPoint(x: x, y: y) : CGPoint(x: current.x + x, y: current.y + y)
                path.addQuadCurve(to: pt(end.x, end.y), control: pt(c.x, c.y))
                current = end

            default:
                index += 1
            }
        }
        return path
    }

    private static func tokenize(_ data: String) -> [String] {
        var result: [String] = []
        var buffer = ""

        func flush() {
            if !buffer.isEmpty {
                result.append(buffer)
                buffer.removeAll(keepingCapacity: true)
            }
        }

        for ch in data {
            if ch.isLetter {
                flush()
                result.append(String(ch))
            } else if ch == "," || ch.isWhitespace {
                flush()
            } else if ch == "-" && !buffer.isEmpty && !buffer.hasSuffix("e") && !buffer.hasSuffix("E") {
                flush()
                buffer.append(ch)
            } else {
                buffer.append(ch)
            }
        }
        flush()
        return result
    }
}
