import Foundation

func checkPaDotTables() throws {
    let heading = "| 名字 | 备注 | 数量 |\r\n| :- | :-: | -: |"
    let body = "| **甲** | `x|y` | 1 |\r\n| *乙* | a\\|b | 2 |"
    let message = "说明\n\n" + heading + "\r\n" + body + "\n\n结束"
    let rendered = DotMarkdown(message)
    try expect(rendered.blocks.count == 3)
    guard case .table(let table) = rendered.blocks[1].kind else { throw CheckFailure(line:#line) }
    try expect(table.columns == [.left,.center,.right])
    try expect(table.rows.count == 3)
    try expect(table.rows[1][0].first?.style == .strong)
    try expect(table.rows[1][1].first?.style == .code && table.rows[1][1].first?.text == "x|y")
    try expect(table.rows[2][0].first?.style == .emphasis)
    try expect(table.rows[2][1].first?.text == "a|b")
    try expect(rendered.summary == "说明 名字 备注 数量 甲 x|y 1 乙 a|b 2 结束")

    func firstTable(_ s: String) -> DotMarkdown.Table? {
        if case .table(let parsed) = DotMarkdown(s).blocks[0].kind { return parsed }
        return nil
    }
    try expect(firstTable("a|b\n---|:---:\n1|2")?.columns == [.left,.center])
    try expect(firstTable("| 列 |\n| - |\n| 值 |")?.rows.count == 2)
    try expect(firstTable(heading + "\n| A | B")?.rows.last?.last?.isEmpty == true)
    try expect(firstTable(heading + "\n| A | B | C |")?.rows.last?.last?.first?.text == "C")
    for text in ["标题\n---","a|b\n--", "a|b\n-|-|-", "a\\|b\n-|-", "`a|b`\n-|-",
                 "```swift\n" + heading + "\n```","~~~\n" + heading + "\n~~~"] {
        try expect(firstTable(text) == nil)
    }
    let inert = DotMarkdown("| A | B |\n|-|-|\n| <img> | ![预览](https://example.org) |")
    try expect(inert.summary == "A B <img> 预览")
    print("PASS shared Petite and PaDot Markdown tables, stream fragments, inline style and inert content")
}
