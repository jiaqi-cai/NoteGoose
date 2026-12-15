import DocumentCore
import Foundation
import ZipArchive

public enum ZipExtract {
    // NoteError resolves these keys in the app's Errors.strings table.
    private static func message(for status: ng_zip_status) -> String {
        switch status {
        case NG_ZIP_CENTRAL_NAME_RANGE: return "ZIP 中央目录名称越界"
        case NG_ZIP_CENTRAL_ENTRY: return "ZIP 中央目录条目损坏"
        case NG_ZIP_CENTRAL_RANGE: return "ZIP 中央目录范围无效"
        case NG_ZIP_UNSUPPORTED_METHOD: return "ZIP 使用了不支持的压缩方式"
        case NG_ZIP_UNSAFE_PATH: return "ZIP 包含不安全的路径或文件名"
        case NG_ZIP_SYMLINK: return "ZIP 包含符号链接"
        case NG_ZIP_FILE_LIMIT: return "ZIP 单个文件过大"
        case NG_ZIP_DEFLATE_TRAILING: return "ZIP 压缩数据含有尾随字节"
        case NG_ZIP_DEFLATE_DATA: return "ZIP 压缩数据损坏"
        case NG_ZIP_DEFLATE_TRUNCATED: return "ZIP 压缩数据提前结束"
        case NG_ZIP_COMPRESSION_RATIO: return "ZIP 压缩比异常"
        case NG_ZIP_STORED_SIZE: return "ZIP 存储条目大小不符"
        case NG_ZIP_DATA_RANGE: return "ZIP 数据范围无效"
        case NG_ZIP_TRUNCATED: return "ZIP 文件不完整"
        case NG_ZIP_FILE_COUNT: return "ZIP 文件过多"
        case NG_ZIP_ARCHIVE_SIZE: return "ZIP 文件过大"
        case NG_ZIP_LOCAL_HEADER: return "ZIP 本地头损坏"
        case NG_ZIP_ENTRY_OFFSET: return "ZIP 条目偏移无效"
        case NG_ZIP_ENTRY_SIZE: return "ZIP 条目大小校验失败"
        case NG_ZIP_CRC: return "ZIP 条目校验失败"
        case NG_ZIP_ENTRY_LIMIT: return "ZIP 条目解压后过大"
        case NG_ZIP_ENTRY_COUNT: return "ZIP 条目过多"
        case NG_ZIP_TOTAL_LIMIT: return "ZIP 解压总量超过限制"
        case NG_ZIP_ZIP64_DIRECTORY: return "ZIP64 中央目录损坏"
        case NG_ZIP_ZIP64_LOCATOR: return "ZIP64 定位器缺失"
        case NG_ZIP_ENCRYPTED: return "不支持加密 ZIP"
        case NG_ZIP_CLOSE: return "关闭 ZIP 文件失败"
        case NG_ZIP_NO_MEMORY: return "内存不足"
        case NG_ZIP_WRITE: return "写入 ZIP 文件失败"
        case NG_ZIP_MISSING_DIRECTORY: return "找不到 ZIP 中央目录"
        case NG_ZIP_CREATE_DIRECTORY: return "无法创建 ZIP 目录"
        case NG_ZIP_CREATE_PARENT: return "无法创建 ZIP 目标目录"
        case NG_ZIP_INFLATE_INIT: return "无法初始化解压器"
        case NG_ZIP_MAP: return "无法映射 ZIP 文件"
        case NG_ZIP_OPEN: return "无法读取 ZIP"
        case NG_ZIP_MISSING_PATH: return "缺少 ZIP 路径"
        case NG_ZIP_DUPLICATE_PATH: return "ZIP 包含重复路径"
        case NG_ZIP_CREATE_FILE: return "无法写入 ZIP 文件"
        default: return "ZIP 解压失败"
        }
    }

    public static func extract(_ archive: URL, to destination: URL, progress: Progress? = nil) throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let parent = destination.deletingLastPathComponent()
        let reported = (try? parent.resourceValues(forKeys:[.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage) ?? 0
        let capacity = reported > 0 ? reported : 8 * 1024 * 1024 * 1024
        let reserve: Int64 = 768 * 1024 * 1024
        let available = capacity - reserve
        guard available > 64 * 1024 * 1024 else { throw NoteError.invalid("可用存储空间不足，无法解压 ZIP") }
        let limit = max(0, min(16 * 1024 * 1024 * 1024, available))

        let access = archive.startAccessingSecurityScopedResource()
        defer { if access { archive.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var outcome: Result<Void,Error>?
        NSFileCoordinator().coordinate(readingItemAt:archive,options:[],error:&coordinationError) { readable in
            outcome = Result {
                let result = readable.path.withCString { zip in
                    destination.path.withCString { dir in
                        // A coordinated read can run outside the caller's Swift task.
                        let state = progress.map { Unmanaged.passUnretained($0).toOpaque() }
                        return ng_unzip_status(zip, dir, UInt64(limit), { opaque in
                            let stopped = opaque.map { Unmanaged<Progress>.fromOpaque($0).takeUnretainedValue().isCancelled }
                            return Task.isCancelled || stopped == true ? 1 : 0
                        }, state)
                    }
                }
                if result == NG_ZIP_CANCELLED || Task.isCancelled || progress?.isCancelled == true {
                    throw CancellationError()
                }
                guard result == NG_ZIP_OK else { throw NoteError.invalid(message(for: result)) }
            }
        }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw NoteError.invalid("文件提供者未返回可读取的 ZIP") }
        try outcome.get()
    }
}
