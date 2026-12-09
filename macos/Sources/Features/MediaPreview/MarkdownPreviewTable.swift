import AppKit

@MainActor
struct MarkdownPreviewTable {
    struct Position {
        let tableID: Int
        let columns: [PresentationIntent.TableColumn]
        let row: Int
        let column: Int

        init?(_ components: [PresentationIntent.IntentType]) {
            guard case let .tableCell(column) = components.first?.kind,
                  let table = components.first(where: { if case .table = $0.kind { true } else { false } }),
                  case let .table(columns) = table.kind, columns.indices.contains(column) else { return nil }
            self.tableID = table.identity
            self.columns = columns
            self.column = column
            if components.contains(where: { $0.kind == .tableHeaderRow }) {
                self.row = 0
            } else if let component = components.first(where: { if case .tableRow = $0.kind { true } else { false } }),
                      case let .tableRow(index) = component.kind {
                self.row = index
            } else {
                return nil
            }
        }
    }

    let id: Int
    private static let maximumNativeCells = 4096
    private let columns: [PresentationIntent.TableColumn]
    private var cells: [Int: [Int: NSMutableAttributedString]] = [:]

    init(position: Position) {
        self.id = position.tableID
        self.columns = position.columns
    }

    mutating func cell(at position: Position) -> NSMutableAttributedString {
        if let cell = cells[position.row]?[position.column] { return cell }
        let cell = NSMutableAttributedString()
        cells[position.row, default: [:]][position.column] = cell
        return cell
    }

    func append(to result: NSMutableAttributedString, headerBackground: NSColor) {
        guard let lastRow = cells.keys.max() else { return }
        guard lastRow < Self.maximumNativeCells / columns.count else {
            appendPlainRows(to: result)
            return
        }
        let table = NSTextTable()
        table.numberOfColumns = columns.count
        table.collapsesBorders = true
        table.hidesEmptyCells = false
        table.layoutAlgorithm = .fixed
        table.setContentWidth(100, type: .percentage)

        // Foundation omits empty cells. The row and column indices preserve their positions.
        for row in 0...lastRow {
            for column in columns.indices {
                let cell = cells[row]?[column] ?? NSMutableAttributedString()
                let block = NSTextTableBlock(table: table, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: 1)
                block.setWidth(0.5, type: .absolute, for: .border)
                block.setBorderColor(.separatorColor)
                block.setWidth(6, type: .absolute, for: .padding)
                if row == 0 {
                    block.backgroundColor = headerBackground
                    block.setContentWidth(100 / CGFloat(columns.count), type: .percentage)
                }
                let paragraph = NSMutableParagraphStyle()
                paragraph.textBlocks = [block]
                paragraph.alignment = switch columns[column].alignment {
                case .left: .left
                case .center: .center
                case .right: .right
                @unknown default: .left
                }
                cell.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 13)]))
                cell.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: cell.length))
                result.append(cell)
            }
        }
    }

    private func appendPlainRows(to result: NSMutableAttributedString) {
        for row in cells.keys.sorted() {
            guard let values = cells[row] else { continue }
            for (index, column) in values.keys.sorted().enumerated() {
                if index > 0 { result.append(NSAttributedString(string: "\t")) }
                if let value = values[column] { result.append(value) }
            }
            result.append(NSAttributedString(string: "\n"))
        }
    }
}
