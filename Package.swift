// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "NoteModules",
    platforms: [.iOS("18.0"), .macOS(.v14)],
    products: [
        .library(name: "DocumentThumbnail", targets: ["DocumentThumbnail"]),
        .library(name: "NoteModules", targets: [
            "DocumentCore", "SearchEngine", "AudioEngine", "Persistence", "InkSaving", "PDFEngine", "PDFTiles", "InkEngine", "EditorKit", "ExportEngine", "TextEngine", "ImageEngine", "ObjectEngine"
        ])
    ],
    targets: [
        .target(name:"DocumentThumbnail", dependencies:["DocumentCore","NativeDocumentReader","PDFEngine"], path:"Packages/DocumentThumbnail"),
        .target(name: "SearchEngine", dependencies:["DocumentCore","PDFEngine","Persistence","InkGeometry"],path:"Packages/SearchEngine"),
        .target(name: "AudioEngine", dependencies:["DocumentCore"], path:"Packages/AudioEngine"),
        .target(name: "DocumentCore", path: "Packages/DocumentCore"),
        .target(name: "ObjectEngine", dependencies: ["DocumentCore", "InkGeometry"], path: "Packages/ObjectEngine"),
        .target(name: "ImageEngine", dependencies: ["DocumentCore"], path: "Packages/ImageEngine"),
        .target(name: "TextEngine", dependencies: ["DocumentCore", "InkGeometry"], path: "Packages/TextEngine"),
        .systemLibrary(name: "CSQLite", path: "Packages/CSQLite"),
        .target(name: "InkGeometry", dependencies: ["DocumentCore"], path: "Packages/InkGeometry"),
        .target(name: "NativeDocumentReader", dependencies:["DocumentCore"], path:"Packages/NativeDocumentReader"),
        .target(name: "NativeDocumentIO", dependencies:["DocumentCore","NativeDocumentReader"], path:"Packages/NativeDocumentIO"),
        .target(name: "ZipArchive", path: "Packages/ZipArchive", publicHeadersPath: "include",
                linkerSettings: [.linkedLibrary("z")]),
        .target(name: "InkSaving", dependencies: ["DocumentCore", "Persistence"], path: "Packages/InkSaving"),
        .target(name: "Persistence", dependencies: ["AudioEngine", "ObjectEngine", "NativeDocumentIO", "NativeDocumentReader", "ImageEngine", "TextEngine", "DocumentCore", "CSQLite", "InkGeometry", "ZipArchive"], path: "Packages/Persistence"),
        .binaryTarget(name: "GoogleInkWindow", path: "Vendor/GoogleInkWindow.xcframework"),
        .target(name: "InkModel", path: "Packages/InkModel", publicHeadersPath: "include"),
        .target(name: "InkEngine", dependencies: ["DocumentCore", "InkModel", "GoogleInkWindow"], path: "Packages/InkEngine",
                linkerSettings: [.linkedLibrary("c++")]),
        .target(name: "PDFEngine", dependencies: ["ObjectEngine", "ImageEngine", "TextEngine", "DocumentCore", "InkGeometry"], path: "Packages/PDFEngine"),
        .target(name: "PDFTiles", dependencies: ["DocumentCore", "PDFEngine"], path: "Packages/PDFTiles"),
        .target(name: "ExportEngine", dependencies: ["InkGeometry", "NativeDocumentIO", "Persistence", "ObjectEngine", "ImageEngine", "TextEngine", "DocumentCore", "PDFEngine"], path: "Packages/ExportEngine"),
        .target(name: "EditorKit", dependencies: ["PDFTiles", "ObjectEngine", "ImageEngine", "TextEngine", "DocumentCore", "PDFEngine", "InkEngine", "InkGeometry"], path: "Packages/EditorKit"),
        .testTarget(name: "DataIntegrityTests", dependencies: [
            "CSQLite", "DocumentCore", "DocumentThumbnail", "ExportEngine", "ImageEngine",
            "InkEngine", "InkGeometry", "NativeDocumentIO", "PDFEngine", "PDFTiles", "Persistence", "InkSaving"
        ], path: "Tests/DataIntegrity")
    ], cxxLanguageStandard: .cxx20
)
