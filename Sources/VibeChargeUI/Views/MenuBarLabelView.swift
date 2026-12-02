import AppKit
import SwiftUI

/// The menu bar content (PID F18/F22): icon, percentage and the selected items, separated by `spacing`.
public struct MenuBarLabelContent: View {
    let label: MenuBarLabelModel
    var color: Color = .primary

    public init(label: MenuBarLabelModel, color: Color = .primary) { self.label = label; self.color = color }

    public var body: some View {
        HStack(spacing: label.spacing) {
            if let symbol = label.symbolName {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(label.tinted ? Color.yellow : color)
            }
            if let pct = label.percentageText {
                Text(pct).monospacedDigit()
            }
            ForEach(Array(label.items.enumerated()), id: \.offset) { _, item in
                Text(item).monospacedDigit()
            }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(color)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label.accessibilityLabel)
    }
}

/// `MenuBarExtra` labels only display a single image and text, so the full label is rendered into one
/// image. Without the Low Power Mode tint it is a template image (macOS colours it for the menu bar);
/// with the tint it keeps its colours, using the menu bar's current appearance for the text.
public struct MenuBarLabel: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: UISettings

    public init(model: AppModel) { self.model = model; self.settings = model.settings }

    public var body: some View {
        let label = model.menuBarLabel
        if let image = Self.render(label) {
            Image(nsImage: image).accessibilityLabel(label.accessibilityLabel)
        } else {
            Text(label.plainText.isEmpty ? "VibeCharge" : label.plainText)
        }
    }

    @MainActor
    public static func render(_ label: MenuBarLabelModel, scale: CGFloat = NSScreen.main?.backingScaleFactor ?? 2) -> NSImage? {
        guard !label.isEmpty else { return nil }
        let dark = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let color: Color = label.tinted ? (dark ? .white : .black) : .black
        let renderer = ImageRenderer(content: MenuBarLabelContent(label: label, color: color).frame(height: 18))
        renderer.scale = scale
        guard let cg = renderer.cgImage else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width) / scale, height: CGFloat(cg.height) / scale))
        image.isTemplate = !label.tinted
        image.accessibilityDescription = label.accessibilityLabel
        return image
    }
}
