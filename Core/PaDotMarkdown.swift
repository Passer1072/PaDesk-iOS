import Foundation

// Presentation only. These tokens never carry URLs, HTML attributes, or attachment requests.
struct DotMarkdown {
    enum Style { case plain, strong, code, citation }
    enum Kind: Equatable { case paragraph, title, quote, bullet, ordered(String), code }
    struct Span {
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
        #"\x60([^\x60\n]+)\x60|\*\*([^*\n]+)\*\*|__([^_\n]+)__|!?\[([^\[\]\n]*)\]\([^()\n]*\)|\[([0-9]{1,4})\]"#)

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
            let styles: [Style] = [.code,.strong,.strong,.plain,.citation]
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

    init(_ text: String) {
        var result: [Block] = []
        var fenced = false, gap = false
        var code: [String] = []
        func flush() {
            if !code.isEmpty {
                result.append(Block(kind:.code,gap:gap,runs:[Span(text:code.joined(separator:"\n"),style:.code)]))
                code.removeAll()
                gap = false
            }
        }
        for raw in text.replacingOccurrences(of:"\r\n",with:"\n").components(separatedBy:"\n") {
            let trimmed = raw.trimmingCharacters(in:.whitespaces)
            if trimmed.hasPrefix("```") {
                if fenced { flush() }
                fenced.toggle()
            } else if fenced {
                code.append(raw)
            } else if trimmed.isEmpty {
                gap = !result.isEmpty
            } else {
                let (kind,body) = Self.classify(raw)
                result.append(Block(kind:kind,gap:gap,runs:Self.inline(body)))
                gap = false
            }
        }
        flush()
        if result.isEmpty { result = [Block(kind:.paragraph,gap:false,runs:[Span(text:text,style:.plain)])] }
        blocks = result
    }

    var summary: String {
        blocks.map { block in
            block.runs.filter { $0.style != .citation }.map(\.text).joined()
        }.joined(separator:" ")
    }
}
