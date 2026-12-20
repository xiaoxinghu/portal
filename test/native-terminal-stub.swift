// SPDX-License-Identifier: GPL-3.0-or-later
// Stands in for the terminal kind, so the standalone AppKit checks build without Ghostty.
import AppKit

@MainActor
final class TerminalSession: PortalView {
    init(target: String, options: ViewOptions) throws {
        throw NativeError.message("The standalone checks have no terminals")
    }
    var surface: any NativeSurface { fail("The standalone checks have no terminals") }
    var input: NativeInput { fail("The standalone checks have no terminals") }
    func describe() -> [(String, ViewValue)] { [] }
    func applyTheme(light: String?, dark: String?) throws {}
    func paste(_ text: String) throws {}
    func pressEnter() throws {}
    func copyGrid() -> portal_grid { portal_grid() }
    func cells(_ columns: Int, _ range: ClosedRange<Int>) throws -> String { "" }
    func highlight(_ columns: Int, _ anchor: Int, _ point: Int) throws {}
    func scroll(_ row: Int, _ prompt: Bool) throws {}
    func find(_ query: String) throws {}
    func findStep(_ backward: Bool) throws {}
    func text() throws -> String { "" }
    func parse(_ output: Data) throws {}
    func drain() throws {}
    func pending() throws -> Int { 0 }
    func place(_ frame: CGRect, fromBottom: Bool) throws {}
    func holdFrame(_ hold: Bool) throws {}
    func setTextSize(_ points: Double) throws {}
    func setOpacity(_ opacity: Double) throws {}
    func copy() throws {}
    func paste() throws {}
    func still(_ done: @escaping @MainActor (CGImage?) -> Void) { done(nil) }
}

@MainActor
enum Terminals {
    static func themeNames() -> [String] { [] }
}
