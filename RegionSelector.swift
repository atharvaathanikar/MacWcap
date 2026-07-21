import SwiftUI
import AppKit

class RegionSelectorWindow: NSPanel {
    static func present(onSelection: @escaping (CGRect) -> Void) {
        guard let screen = NSScreen.main else { return }
        let panel = RegionSelectorWindow(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.level = .screenSaver
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.contentView = NSHostingView(rootView: RegionSelectorView { crop in
            panel.close()
            if let crop = crop { onSelection(crop) }
        })
        panel.makeKeyAndOrderFront(nil)
    }
}

struct RegionSelectorView: View {
    let onComplete: (CGRect?) -> Void
    @State private var startPoint: CGPoint?
    @State private var currentPoint: CGPoint?

    var rect: CGRect? {
        guard let s = startPoint, let c = currentPoint else { return nil }
        return CGRect(x: min(s.x, c.x), y: min(s.y, c.y), width: abs(c.x - s.x), height: abs(c.y - s.y))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(0.25).edgesIgnoringSafeArea(.all)
                if let r = rect {
                    Rectangle()
                        .stroke(Color.red, lineWidth: 2)
                        .frame(width: r.width, height: r.height)
                        .position(x: r.midX, y: r.midY)
                }
            }
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { v in
                        if startPoint == nil { startPoint = v.startLocation }
                        currentPoint = v.location
                    }
                    .onEnded { _ in
                        if let r = rect, r.width > 5, r.height > 5 {
                            let flippedY = geo.size.height - r.maxY
                            onComplete(CGRect(x: r.minX, y: flippedY, width: r.width, height: r.height))
                        } else {
                            onComplete(nil)
                        }
                    }
            )
        }
    }
}