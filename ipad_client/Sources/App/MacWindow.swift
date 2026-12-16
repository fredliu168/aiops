import SwiftUI

private struct WindowControls {
    let page: DesktopPage
    let front: Bool
    let zoomed: Bool
    let close: () -> Void
    let minimize: () -> Void
    let zoom: () -> Void
    let move: (CGSize?) -> Void
}

private struct WindowControlsKey: EnvironmentKey {
    static let defaultValue: WindowControls? = nil
}

private extension EnvironmentValues {
    var macWindowControls: WindowControls? {
        get { self[WindowControlsKey.self] }
        set { self[WindowControlsKey.self] = newValue }
    }
}

extension View {
    func macWindowToolbar<Actions: View>(@ViewBuilder actions: () -> Actions) -> some View {
        VStack(spacing: 0) {
            MacTitleBar(actions: actions())
            self.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct MacTitleBar<Actions: View>: View {
    let actions: Actions
    @Environment(\.macWindowControls) private var controls
    @State private var hovering = false

    var body: some View {
        if let controls {
            GeometryReader { area in
                ZStack {
                    Text(controls.page.rawValue)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(controls.front ? MacStyle.text : MacStyle.secondary)
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .padding(.horizontal, area.size.width < 390 ? 86 : 116)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 5, coordinateSpace: .global)
                            .onChanged { controls.move($0.translation) }
                            .onEnded { _ in controls.move(nil) })
                        .onTapGesture(count: 2, perform: controls.zoom)
                        .accessibilityIdentifier("window.title.\(controls.page.image)")
                    HStack(spacing: 0) {
                        HStack(spacing: 0) {
                            light("关闭窗口", id: "close", color: Color(red: 1, green: 0.37, blue: 0.34),
                                  symbol: "xmark", action: controls.close)
                            light("最小化", id: "minimize", color: Color(red: 1, green: 0.74, blue: 0.18),
                                  symbol: "minus", action: controls.minimize)
                            light(controls.zoomed ? "还原窗口" : "最大化", id: "zoom",
                                  color: Color(red: 0.16, green: 0.79, blue: 0.25),
                                  symbol: controls.zoomed ? "arrow.down.right.and.arrow.up.left" : "plus",
                                  action: controls.zoom)
                        }
                        .onHover { hovering = $0 }
                        Spacer(minLength: 0)
                        HStack(spacing: 2) { actions }
                            .labelStyle(.iconOnly)
                            .buttonStyle(WindowButtonStyle())
                    }
                    .padding(.horizontal, area.size.width < 390 ? 3 : 8)
                }
            }
            .frame(height: 46)
            .background(MacStyle.titleBar)
            .overlay(alignment: .bottom) { MacStyle.separator.frame(height: 0.5) }
        }
    }

    private func light(_ title: String, id: String, color: Color, symbol: String,
                       action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Circle()
                .fill(controls?.front == true ? color : .gray.opacity(0.35))
                .overlay { Circle().strokeBorder(.black.opacity(0.13), lineWidth: 0.6) }
                .overlay {
                    if hovering {
                        Image(systemName: symbol).font(.system(size: 9, weight: .heavy))
                            .foregroundStyle(.black.opacity(0.65))
                    }
                }
                .frame(width: 16, height: 16)
                .frame(width: 29, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier("window.\(id).\(controls?.page.image ?? "")")
        .help(title)
    }
}

private struct WindowButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(MacStyle.text.opacity(enabled ? 0.82 : 0.36))
            .frame(minWidth: 38, minHeight: 38)
            .background(MacStyle.text.opacity(configuration.isPressed ? 0.1 : 0),
                        in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
    }
}

struct MacWindow<Content: View>: View {
    let page: DesktopPage
    let area: CGSize
    let front: Bool
    let zoomed: Bool
    let focus: () -> Void
    let close: () -> Void
    let minimize: () -> Void
    let zoom: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var placement: WindowPlacement?
    @State private var dragOrigin: CGRect?
    private let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

    var body: some View {
        let current = placement ?? WindowPlacement(page)
        let frame = current.frame(for: page, in: area, zoomed: zoomed)
        let movable = area.width >= 720 && area.height >= 435 && !zoomed
        let controls = WindowControls(page: page, front: front, zoomed: zoomed,
                                      close: close, minimize: minimize, zoom: zoom) { translation in
            guard movable, let translation else { dragOrigin = nil; return }
            let start = dragOrigin ?? frame
            dragOrigin = start
            var next = current
            next.move(CGPoint(x: start.minX + translation.width, y: start.minY + translation.height),
                      size: start.size, in: area)
            placement = next
        }
        content()
            .environment(\.macWindowControls, controls)
            .frame(width: frame.width, height: frame.height)
            .background(MacStyle.canvas)
            .disabled(!front)
            .overlay(alignment: .bottomTrailing) {
                if movable && front && page != .connect {
                    resizeHandle(frame)
                }
            }
            .overlay {
                if !front {
                    // A tap in an exposed part of a background window raises it
                    // without accidentally submitting a command or Docker action.
                    Color.clear.contentShape(Rectangle()).onTapGesture(perform: focus)
                }
            }
            .clipShape(shape)
            .overlay { shape.strokeBorder(.white.opacity(0.46), lineWidth: 1).allowsHitTesting(false) }
            .shadow(color: .black.opacity(front ? 0.24 : 0.14), radius: front ? 17 : 8, y: 7)
            .shadow(color: .black.opacity(0.15), radius: 1, y: 0)
            .position(x: frame.midX, y: frame.midY)
            .accessibilityHidden(!front)
            .onChange(of: area) { _, _ in dragOrigin = nil }
    }

    private func resizeHandle(_ frame: CGRect) -> some View {
        Path { path in
            for offset in [CGFloat(5), 10] {
                path.move(to: CGPoint(x: 10 - offset, y: 10))
                path.addLine(to: CGPoint(x: 10, y: 10 - offset))
            }
        }
            .stroke(MacStyle.secondary.opacity(0.65), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            .frame(width: 10, height: 10)
            .padding(6)
            .frame(width: 32, height: 32, alignment: .bottomTrailing)
            .contentShape(Rectangle())
            .accessibilityElement()
            .accessibilityLabel("调整窗口大小")
            .accessibilityIdentifier("window.resize.\(page.image)")
            .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .onChanged { value in
                    let start = dragOrigin ?? frame
                    dragOrigin = start
                    var next = placement ?? WindowPlacement(page)
                    var requested = start
                    requested.size.width += value.translation.width
                    requested.size.height += value.translation.height
                    next.resize(requested, in: area)
                    placement = next
                }
                .onEnded { _ in dragOrigin = nil })
    }
}
