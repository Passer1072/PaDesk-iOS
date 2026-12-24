import Foundation

// Presentation only. These tokens never carry URLs, HTML attributes, or attachment requests.
struct DotMarkdown {
    enum Style: Equatable { case plain, strong, code, citation, emphasis }
    enum Kind: Equatable { case paragraph, title, quote, bullet, ordered(String), code, table(Table) }
    struct Table: Equatable {
        enum Column: Equatable { case left, center, right }
        let columns: [Column]
        let rows: [[[Span]]]
    }
    struct Span: Equatable {
        let text: String
        let style: Style
    }
    struct Block {
        let kind: Kind
        let gap: Bool
        let runs: [Span]
    }
    let blocks: [Block]

    private static let token = try? NSRegularExpression(pattern:
        #"`([^`\n]+)`|\*\*([^*\n]+)\*\*|__([^_\n]+)__|!?\[([^\[\]\n]*)\]\([^()\n]*\)|\[([0-9]{1,4})\]|\*([^*\s](?:[^*\n]*[^*\s])?)\*"#)

    private static func inline(_ line: String) -> [Span] {
        let full = NSRange(line.startIndex...,in:line)
        let matches = token?.matches(in:line,range:full) ?? []
        var runs: [Span] = []
        var cursor = line.startIndex
        for match in matches {
            guard let range = Range(match.range,in:line) else { continue }
            if cursor < range.lowerBound {
                runs.append(Span(text:String(line[cursor..<range.lowerBound]),style:.plain))
            }
            let styles: [Style] = [.code,.strong,.strong,.plain,.citation,.emphasis]
            for (i,style) in styles.enumerated() {
                guard let body = Range(match.range(at:i+1),in:line) else { continue }
                let text = String(line[body])
                runs.append(Span(text:text.isEmpty ? "图片" : text,style:style))
                break
            }
            cursor = range.upperBound
        }
        if cursor < line.endIndex { runs.append(Span(text:String(line[cursor...]),style:.plain)) }
        return runs
    }

    private static func classify(_ line: String) -> (Kind,String) {
        let trimmed = line.drop(while:{ $0 == " " || $0 == "\t" })
        if trimmed.first == ">" {
            return (.quote,String(trimmed.dropFirst().drop(while:{ $0 == " " })))
        }
        let hashes = trimmed.prefix(while:{ $0 == "#" }).count
        if (1...6).contains(hashes), trimmed.dropFirst(hashes).first == " " {
            return (.title,String(trimmed.dropFirst(hashes+1)))
        }
        if ["- ","* ","+ "].contains(where:{ trimmed.hasPrefix($0) }) {
            return (.bullet,String(trimmed.dropFirst(2)))
        }
        let digits = trimmed.prefix(while:{ $0.isNumber })
        if (1...6).contains(digits.count), [". ",") "].contains(where:{ trimmed.dropFirst(digits.count).hasPrefix($0) }) {
            return (.ordered(String(digits)),String(trimmed.dropFirst(digits.count+2)))
        }
        return (.paragraph,line)
    }

    // Only genuine separators count. Escaped pipes and closed code spans
    // stay in their cells. Never promote an incomplete delimiter line.
    private static func cells(_ raw: String) -> [String]? {
        guard raw.contains("|"), !raw.hasPrefix("    "), !raw.hasPrefix("\t") else { return nil }
        let line = raw.trimmingCharacters(in:.whitespaces)
        var index = line.startIndex, start = index
        var fields: [String] = []
        func field(until end: String.Index) -> String {
            String(line[start..<end]).trimmingCharacters(in:.whitespaces)
                .replacingOccurrences(of:"\\|",with:"|")
        }
        while index < line.endIndex {
            let here = index
            index = line.index(after:index)
            switch line[here] {
            case "\\":
                if index < line.endIndex { index = line.index(after:index) }
            case "`":
                if let end = line[index...].firstIndex(of:"`") { index = line.index(after:end) }
            case "|":
                if here != line.startIndex { fields.append(field(until:here)) }
                guard fields.count <= 48 else { return nil }
                start = index
            default: break
            }
        }
        guard start != line.startIndex else { return nil }
        if start != line.endIndex { fields.append(field(until:line.endIndex)) }
        guard (1...48).contains(fields.count),
              fields.count > 1 || (line.first == "|" && start == line.endIndex) else { return nil }
        return fields
    }

    private static func table(_ lines: [String], at first: Int) -> (Table,Int)? {
        guard first+1 < lines.count, lines[first+1].contains("-"),
              let separators = cells(lines[first+1]), let header = cells(lines[first]),
              header.count == separators.count, header.contains(where:{ !$0.isEmpty }) else { return nil }
        var alignments: [Table.Column] = []
        for rule in separators {
            let left = rule.first == ":", right = rule.last == ":"
            let body = rule.dropFirst(left ? 1 : 0).dropLast(right ? 1 : 0)
            guard !body.isEmpty, body.allSatisfy({ $0 == "-" }) else { return nil }
            alignments.append(right ? (left ? .center : .right) : .left)
        }
        var rows = [header.map(inline)]
        var cursor = first+2
        // SwiftUI only builds bounded grids. Excess lines remain visible as prose.
        while cursor < lines.count, (rows.count+1)*header.count <= 4096 {
            let raw = lines[cursor]
            let trimmed = raw.drop(while:{ $0.isWhitespace })
            guard !trimmed.hasPrefix("```"), !trimmed.hasPrefix("~~~"),
                  var values = cells(raw), values.count <= header.count else { break }
            values += Array(repeating:"",count:header.count-values.count)
            rows.append(values.map(inline))
            cursor += 1
        }
        return (Table(columns:alignments,rows:rows),cursor)
    }

    init(_ text: String) {
        var result: [Block] = []
        var fence: String?, gap = false
        var code: [String] = []
        func flush() {
            if !code.isEmpty {
                result.append(Block(kind:.code,gap:gap,runs:[Span(text:code.joined(separator:"\n"),style:.code)]))
                code.removeAll()
                gap = false
            }
        }
        let lines = text.replacingOccurrences(of:"\r\n",with:"\n")
            .replacingOccurrences(of:"\r",with:"\n").components(separatedBy:"\n")
        var index = 0
        while index < lines.count {
            let raw = lines[index]
            let trimmed = raw.trimmingCharacters(in:.whitespaces)
            if let marker = fence {
                if trimmed.hasPrefix(marker) && trimmed.allSatisfy({ $0 == marker.first }) {
                    flush()
                    fence = nil
                } else { code.append(raw) }
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = String(trimmed.prefix(while:{ $0 == trimmed.first }))
            } else if trimmed.isEmpty {
                gap = !result.isEmpty
            } else if raw.contains("|"), let (parsed,next) = Self.table(lines,at:index) {
                result.append(Block(kind:.table(parsed),gap:gap,runs:[]))
                gap = false
                index = next
                continue
            } else {
                let (kind,body) = Self.classify(raw)
                result.append(Block(kind:kind,gap:gap,runs:Self.inline(body)))
                gap = false
            }
            index += 1
        }
        flush()
        if result.isEmpty { result = [Block(kind:.paragraph,gap:false,runs:[Span(text:text,style:.plain)])] }
        blocks = result
    }

    var summary: String {
        func plain(_ runs: [Span]) -> String {
            runs.filter { $0.style != .citation }.map(\.text).joined()
        }
        return blocks.map { block in
            if case .table(let table) = block.kind {
                return table.rows.flatMap { $0.map(plain) }.joined(separator:" ")
            }
            return plain(block.runs)
        }.joined(separator:" ")
    }
}
