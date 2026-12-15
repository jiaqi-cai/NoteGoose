// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import DocumentCore

struct EditorColorSwatches: View {
    var palette: [InkColor] = InkColor.presets
    let colors: Set<InkColor>
    let label: (InkColor) -> String
    let apply: (InkColor) -> Void

    var body: some View {
        HStack(spacing:0) {
            ForEach(palette,id:\.self) { color in
                Button { apply(color) } label: {
                    InkColorSwatch(color:color,selected:colors.contains(color),mixed:colors.count>1)
                }.accessibilityLabel(label(color))
                    .accessibilityIdentifier("ink-swatch-"+color.rawValue)
                    .accessibilityAddTraits(colors == [color] ? .isSelected : [])
                    .accessibilityValue(colors.contains(color) ? (colors.count>1 ? String(localized: "部分选中") : String(localized: "已选")) : String(localized: "未选"))
            }
        }.buttonStyle(.plain)
    }
}

struct EditorBrushSettings: View {
    @Binding var brush: Brush
    let save: () -> Void

    private struct Control {
        let name: String
        let key: WritableKeyPath<Brush, Double>
        let range: ClosedRange<Double>
        init(_ name: String, _ key: WritableKeyPath<Brush, Double>, _ range: ClosedRange<Double>) {
            self.name = name; self.key = key; self.range = range
        }
    }
    private static let controls = [
        Control(String(localized: "宽度"), \.width, 0.3...14), Control(String(localized: "平滑"), \.smoothing, 0...1),
        Control(String(localized: "速度"), \.velocity, 0...1), Control(String(localized: "保角"), \.corner, 0...1),
        Control(String(localized: "压力曲线"), \.pressureCurve, 0.1...3), Control(String(localized: "收锋"), \.taper, 0...1),
        Control(String(localized: "笔尖比例"), \.aspect, 0.1...1), Control(String(localized: "笔尖角度"), \.angle, -.pi ... .pi)
    ]

    var body: some View {
        VStack(alignment: .leading) {
            Text("笔刷设置").font(.title2.bold())
            ForEach(Self.controls, id: \.name) { control in
                HStack {
                    Text(control.name).frame(width: 65, alignment: .leading)
                    Slider(value: Binding(get: { brush[keyPath: control.key] },
                                          set: { brush[keyPath: control.key] = $0 }), in: control.range)
                    Text(brush[keyPath: control.key], format: .number.precision(.fractionLength(2)))
                        .font(.caption.monospacedDigit()).frame(width: 38)
                }
            }
            Button("保存笔刷预设", action: save)
        }.padding().frame(minWidth: 310)
    }
}
