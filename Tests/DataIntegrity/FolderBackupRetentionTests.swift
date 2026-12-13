import DocumentCore
import Foundation
import NativeDocumentIO
@testable import Persistence
import XCTest

final class FolderBackupRetentionTests: XCTestCase {
    func testAutomaticBackupsKeepSevenAndNeverDeleteUserFiles() async throws {
        let root = try NativePackage.directory()
        defer { try? FileManager.default.removeItem(at:root) }
        let store = try NotebookStore(root:root.appendingPathComponent("Library"))
        _ = try await store.createBlank(title:"Retention")
        let folder = root.appendingPathComponent("Backups")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let manual = folder.appendingPathComponent("My Own Backup.ngbackup")
        try Data("keep me".utf8).write(to:manual)
        let backup = FolderBackup(store:store)
        try backup.configure(folder)
        for _ in 0..<9 {
            _ = try await backup.runIfDue(now:Date(),force:true)
        }
        let files = try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)
        let automatic = files.filter {
            $0.lastPathComponent.range(of:#"^NoteGoose-[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9A-Fa-f]{8}\.ngbackup$"#,
                                       options:.regularExpression) != nil
        }
        XCTAssertEqual(automatic.count,7)
        XCTAssertEqual(try Data(contentsOf:manual),Data("keep me".utf8))
    }
}
