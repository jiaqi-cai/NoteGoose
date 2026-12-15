// SPDX-License-Identifier: MPL-2.0
import SwiftUI

struct EditorPageControls<AddPage: View>: View {
    let width: CGFloat
    let index, count: Int
    let vertical, atStart, atEnd: Bool
    let translation: GestureState<CGFloat>
    @Binding var onRight: Bool
    let turn: (Int) -> Void
    let jump, showGrid: () -> Void
    let addPageButton: AddPage

    var body: some View {
        let drag = DragGesture(minimumDistance:6,coordinateSpace:.named("page-dock-editor"))
            .updating(translation) { value,state,_ in state = value.translation.width }
            .onEnded { value in onRight = value.location.x > width/2 }
        let layout = vertical ? AnyLayout(VStackLayout(spacing:0)) : AnyLayout(HStackLayout(spacing:0))
        return layout {
            EditorIcon(title:String(localized: "上一页"),symbol:vertical ? "chevron.up" : "chevron.left") { turn(-1) }.disabled(atStart)
            Group {
                if vertical {
                    VStack(spacing:2) {
                        Text(String(index+1)).font(.subheadline.weight(.semibold))
                        Rectangle().fill(.secondary.opacity(0.4)).frame(width:18,height:1)
                        Text(String(count)).font(.body).foregroundStyle(.secondary)
                    }
                } else {
                    HStack(alignment:.firstTextBaseline,spacing:3) {
                        Text(String(index+1)).fontWeight(.semibold)
                        Text("/").foregroundStyle(.secondary)
                        Text(String(count)).foregroundStyle(.secondary)
                    }.font(.subheadline).padding(.horizontal,4)
                }
            }.monospacedDigit().fixedSize()
             .frame(minWidth:44,minHeight:44).contentShape(Rectangle())
                .gesture(drag.exclusively(before:TapGesture().onEnded { jump() }))
                .accessibilityElement(children:.ignore).accessibilityAddTraits(.isButton)
                .accessibilityAction { jump() }
                .accessibilityAction(named:String(localized: "切换停靠侧")) { onRight.toggle() }
                .accessibilityHint("轻点跳页，拖动页码可将翻页栏停靠在另一侧")
                .accessibilityIdentifier("primary-page-position").accessibilityLabel("跳转到页").accessibilityValue("\(index+1) / \(count)")
            EditorIcon(title:String(localized: "下一页"),symbol:vertical ? "chevron.down" : "chevron.right") { turn(1) }.disabled(atEnd)
            addPageButton
            EditorIcon(title:String(localized: "页面管理"),symbol:"square.grid.3x3") { showGrid() }
        }
    }
}

struct EditorRulerControls: View {
    @Binding var rulerDegrees: Double
    let close: () -> Void

    var body: some View {
        EditorGlassGroup {
            HStack(spacing:6) {
                Image(systemName:"ruler")
                Slider(value:$rulerDegrees,in:-90...90,step:1).frame(width:108).accessibilityLabel("尺规角度")
                Menu {
                    ForEach([-90,-60,-45,-30,0,30,45,60,90],id:\.self) { angle in
                        Button("\(angle)°") { rulerDegrees = Double(angle) }
                    }
                } label: { Text("\(Int(rulerDegrees))°").monospacedDigit().frame(minWidth:44,minHeight:44).contentShape(Rectangle()) }
                .accessibilityLabel("常用角度")
                EditorIcon(title:String(localized: "收起尺规"),symbol:"xmark") { close() }
            }.padding(.leading,10)
        }
    }
}
