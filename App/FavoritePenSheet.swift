// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import Combine
import UniformTypeIdentifiers
import DocumentCore
import EditorKit
import PDFEngine
import Persistence
import ImageEngine
import InkGeometry

struct FavoritePenSheet: View {
    @Binding var data: Data
    let brush: Brush
    let color: InkColor
    let use: (BrushFavorite) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var error: String?

    private func change(_ edit: (inout [BrushFavorite]) throws -> Void) {
        do {
            var items = try BrushFavorite.load(data)
            try edit(&items)
            data = try JSONEncoder().encode(items)
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("将当前书写设置存为常用笔刷") {
                    TextField("笔刷名称",text:$name)
                    Button("保存当前笔刷") {
                        change { items in
                            try items.append(BrushFavorite(name:name,brush:brush,color:color))
                            name = ""
                        }
                    }.disabled(name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                }
                switch Result(catching:{ try BrushFavorite.load(data) }) {
                case .success(let items):
                    ForEach(items) { item in
                        Button {
                            do { try use(item) } catch { self.error = error.localizedDescription }
                        } label: {
                            HStack {
                                Circle().fill(Color(cgColor:item.color.fillColor)).frame(width:12,height:12)
                                Text(item.name)
                                Spacer()
                                Text("\(item.brush.width.formatted()) pt").foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityLabel(item.name)
                        .accessibilityValue("\(item.color.title) · \(item.brush.width.formatted()) pt")
                        .accessibilityIdentifier("favorite-"+item.name)
                    }.onDelete { offsets in
                        let ids = Set(offsets.map { items[$0].id })
                        change { $0.removeAll { ids.contains($0.id) } }
                    }
                case .failure(let issue): Text(issue.localizedDescription).foregroundStyle(.red)
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("常用笔刷")
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement:.primaryAction) { EditButton() }
            }
        }
    }
}

extension InkColor {
    private static let additional:[(color:Self,name:String)] = [
        (.rgb(236,105,25),String(localized:"橙色")),
        (.rgb(194,43,120),String(localized:"玫红")),
        (.rgb(125,68,196),String(localized:"紫色")),
        (.rgb(0,139,152),String(localized:"青色")),
        (.rgb(130,83,57),String(localized:"棕色"))
    ]
    static var extraSwatches:[Self] { additional.map(\.color) }
    var title:String { Self.additional.first { $0.color == self }?.name ?? textColorName(self) }
}
