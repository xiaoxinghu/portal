// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

/// A value from the options plist passed to `portal--open`: a string, a
/// number, t or nil.
enum ViewOption: Sendable {
    case string(String)
    case number(Double)
    case flag(Bool)
}

struct ViewOptions: Sendable {
    let values: [String: ViewOption]

    /// A string option; nil when absent or nil.
    func string(_ key: String) throws -> String? {
        switch values[key] {
        case nil, .flag(false): return nil
        case .string(let value): return value
        case .number, .flag(true): throw NativeError.message("Option :\(key) must be a string")
        }
    }

    /// A number option; nil when absent or nil.
    func number(_ key: String) throws -> Double? {
        switch values[key] {
        case nil, .flag(false): return nil
        case .number(let value): return value
        case .string, .flag(true): throw NativeError.message("Option :\(key) must be a number")
        }
    }

    /// A flag option; any non-nil value is true, as in Lisp.
    func flag(_ key: String) -> Bool {
        switch values[key] {
        case nil, .flag(false): return false
        default: return true
        }
    }
}

/// A value in a view's description, which `portal--inspect` returns.
enum ViewValue: Sendable {
    case flag(Bool)
    case integer(Int)
    case integers([Int])
    case number(Double)
    case string(String)
}

/// One view kind: its rendering, input and session. The C core owns each
/// view's identity and lifetime (native/Core/views.c), and `NativeView`
/// attaches it to frames and parks it; the kind only reacts.
@MainActor
protocol PortalView: AnyObject {
    /// Make the view, in no window yet. Its input starts in the parking window.
    init(target: String, options: ViewOptions) throws
    var surface: any NativeSurface { get }
    var input: NativeInput { get }
    /// The view is in a window for the first time: the parking window.
    func opened() throws
    /// The view is now shown in a frame.
    func attached()
    /// The view is about to be parked.
    func detaching()
    /// End the page or session, before the view leaves its window.
    func close()
    /// What only the view knows; `NativeView` adds focus, and the core the rest.
    func describe() -> [(String, ViewValue)]
    /// Copy the app's selection, and paste the clipboard into it, as its own
    /// Copy and Paste commands do.
    func copy() throws
    func paste() throws
    /// Give DONE a picture of what the view shows now, at its own size: a
    /// copy, which nothing the view draws later changes. Now or later, and
    /// nil when the view has no true picture to give (`portal_view_still`).
    func still(_ done: @escaping @MainActor (CGImage?) -> Void)
}

extension PortalView {
    func opened() throws {}
    func attached() {}
    func detaching() {}
    func close() {}
}

/// What every kind's still goes through on its way to the core.
enum Still {
    /// IMAGE drawn at OPACITY over BACKGROUND, a color as 0xRRGGBB in sRGB,
    /// as a PNG; nil if it cannot be drawn. Emacs shows the still as an
    /// image, and its own way to dim one, the `disabled` conversion, paints
    /// a grey block on macOS: so the still is dimmed here.
    static func png(of image: CGImage, over background: UInt32, opacity: Double) -> Data? {
        guard image.width > 0, image.height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let channel = { (shift: UInt32) in CGFloat(background >> shift & 0xff) / 255 }
        context.setFillColor(red: channel(16), green: channel(8), blue: channel(0), alpha: 1)
        context.fill(bounds)
        context.setAlpha(CGFloat(opacity))
        context.draw(image, in: bounds)
        guard let dimmed = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: dimmed).representation(using: .png, properties: [:])
    }
}

/// A Portal view as the core holds it, from `portal_view_create` to
/// `portal_view_destroy`: one kind's session, and the window it is in. A view
/// is always in a window: a frame's while it is attached, otherwise the
/// parking window. It moves between windows inside one call, so it is never
/// windowless, and Ghostty keeps draining its PTY.
@MainActor
final class NativeView {
    /// Detached views live in this offscreen window, which is never shown, so
    /// their sessions keep running whatever happens to Emacs frames.
    private static let parkingWindow: NSWindow = {
        let window = NSWindow(contentRect: CGRect(x: -20_000, y: -20_000, width: 960, height: 640),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }()
    static let parking = NativeHost.bind(window: parkingWindow)!

    let kind: any PortalView
    private var host = NativeView.parking
    /// Where the view is in its window. Parking keeps it, so hiding never
    /// resizes the page or the shell's grid.
    private var rectangle: CGRect
    /// Where Emacs put the view while it was away in a window of its own
    /// (`NativeInput.moved`): a frame's host, or the parking window's. Only
    /// the view's app may move it then; it goes here once back.
    private var wanted: NativeHost?

    /// Make a view of TYPE, in the parking window with its session running.
    convenience init(_ type: any PortalView.Type, target: String, options: ViewOptions) throws {
        try self.init(type.init(target: target, options: options))
    }

    /// Hold KIND, a view made by other means, such as a page's new window.
    init(_ kind: any PortalView) throws {
        self.kind = kind
        rectangle = host.view?.bounds ?? .zero
        kind.input.returned = { [weak self] in self?.returned() }
        move(to: host)
        do { try kind.opened() } catch {
            close()
            throw error
        }
        detach()
    }

    /// Show the view in HOST at RECTANGLE. Checked before anything moves, so
    /// a failure leaves the view where it was.
    func attach(to next: NativeHost, rectangle: CGRect) throws {
        guard next.view != nil else { throw NativeError.message("The view's frame was deleted") }
        self.rectangle = rectangle
        guard !kind.input.away else { return wanted = next }
        move(to: next)
        kind.attached()
    }

    func detach() {
        guard !kind.input.away else { return wanted = Self.parking }
        kind.detaching()
        move(to: Self.parking)
        host.hide(kind.surface)
    }

    /// A view away in a window of its own, which closing asks to end, leaves
    /// once back: its app's window would outlive it otherwise. Until then,
    /// the view keeps itself.
    func close() {
        kind.close()
        guard kind.input.away else { return host.remove(kind.surface) }
        kind.input.returned = { [self] in
            host.remove(kind.surface)
            kind.input.returned = nil
        }
    }

    /// Back from its own window: go where Emacs put it meanwhile.
    private func returned() {
        guard let next = wanted else { return }
        wanted = nil
        if next === Self.parking || (try? attach(to: next, rectangle: rectangle)) == nil { detach() }
    }

    func describe() -> [(String, ViewValue)] {
        [("focused", .flag(host.ownsFocus(kind.surface.nativeView)))] + kind.describe()
    }

    /// Take a still of the view, dimmed to OPACITY over BACKGROUND, and
    /// report it to the core with TOKEN, or report none. The core drops a
    /// report for a view closed meanwhile.
    func still(token: UInt64, background: UInt32, opacity: Double) {
        let target = kind.input.target
        kind.still { image in
            Core.stillTaken(target, token: token,
                            png: image.flatMap { Still.png(of: $0, over: background, opacity: opacity) })
        }
    }

    /// Remove the view from its current window and add it to NEXT's, in one step.
    private func move(to next: NativeHost) {
        if next !== host {
            host.remove(kind.surface)
            host = next
            kind.input.host = next
        }
        next.place(kind.surface, rectangle: rectangle)
    }
}
