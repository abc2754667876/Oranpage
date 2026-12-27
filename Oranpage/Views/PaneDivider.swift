import SwiftUI

struct PaneDivider: View {
    static let thickness: CGFloat = 1
    let axis: Axis
    let drag: GestureState<CGFloat?>
    let label: LocalizedStringKey
    let length: CGFloat
    var trailing = false
    let commit: (CGFloat) -> Void
    @State private var hovering = false

    private var horizontal: Bool { axis == .horizontal }

    private func translation(_ value: DragGesture.Value) -> CGFloat {
        horizontal ? value.translation.width : value.translation.height
    }

    var body: some View {
        handle
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating(drag) { value, state, _ in state = translation(value) }
                .onEnded { commit(translation($0)) })
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityValue("\(Int(length)) 点")
            .accessibilityAdjustableAction { direction in
                let step: CGFloat = trailing ? -24 : 24
                switch direction {
                case .increment: commit(step)
                case .decrement: commit(-step)
                @unknown default: break
                }
            }
            .frame(width: horizontal ? Self.thickness : nil, height: horizontal ? nil : Self.thickness)
            .zIndex(1)
    }

    @ViewBuilder private var handle: some View {
        let active = hovering || drag.wrappedValue != nil
        let thickness = active ? 2 : Self.thickness
        #if os(macOS)
        let hitSize: CGFloat = 11
        #else
        let hitSize: CGFloat = 24
        #endif
        let line = Rectangle()
            .fill(active ? Color.accentColor : .separatorColor)
            .frame(width: horizontal ? thickness : nil, height: horizontal ? nil : thickness)
            .frame(width: horizontal ? hitSize : nil, height: horizontal ? nil : hitSize)
            .contentShape(Rectangle())
        #if os(macOS)
        if #available(macOS 15, *) {
            line.pointerStyle(horizontal ? .columnResize : .rowResize).onHover { hovering = $0 }
        } else {
            line.onHover { inside in
                hovering = inside
                if inside { (horizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push() }
                else { NSCursor.pop() }
            }.onDisappear {
                if hovering { NSCursor.pop() }
            }
        }
        #else
        line
        #endif
    }
}
