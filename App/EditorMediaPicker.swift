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

struct ImagePlacement: Identifiable {
    let id = UUID()
    let page: UUID
    let point: Point
}

struct ImageFilePicker: UIViewControllerRepresentable {
    let selected: (URL?) -> Void
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let selected: (URL?) -> Void
        init(_ selected: @escaping (URL?) -> Void) { self.selected = selected }
        func documentPicker(_ controller: UIDocumentPickerViewController,didPickDocumentsAt urls: [URL]) { selected(urls.first) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { selected(nil) }
    }
    func makeCoordinator() -> Coordinator { Coordinator(selected) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes:[.png,.jpeg],asCopy:false)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ picker: UIDocumentPickerViewController,context: Context) {}
}

struct ShapeSelection: Identifiable {
    let page: UUID
    let shape: PageShape
    var id: UUID { shape.id }
}

struct ImageSelection: Identifiable {
    let page: UUID
    let object: PageImage
    var id: UUID { object.id }
}
