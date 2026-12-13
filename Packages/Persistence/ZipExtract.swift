import DocumentCore
import Foundation
import ZipArchive

public enum ZipExtract {
    /// The project's ng_unzip validates paths and extracts stored or deflated
    /// records using zlib. The caller owns and removes the private destination.
    /// The C reader returns the same stable Chinese messages that the file
    /// format tests exercise. Translate them at this adapter boundary so the
    /// persistence layer and the C ABI stay unchanged.
    public static func localizedError(_ message:String) -> String {
        switch message {
        case "ZIP 中央目录名称越界": return String(localized:"ZIP 中央目录名称越界")
        case "ZIP 中央目录条目损坏": return String(localized:"ZIP 中央目录条目损坏")
        case "ZIP 中央目录范围无效": return String(localized:"ZIP 中央目录范围无效")
        case "ZIP 使用了不支持的压缩方式": return String(localized:"ZIP 使用了不支持的压缩方式")
        case "ZIP 包含不安全的路径或文件名": return String(localized:"ZIP 包含不安全的路径或文件名")
        case "ZIP 包含符号链接": return String(localized:"ZIP 包含符号链接")
        case "ZIP 单个文件过大": return String(localized:"ZIP 单个文件过大")
        case "ZIP 压缩数据含有尾随字节": return String(localized:"ZIP 压缩数据含有尾随字节")
        case "ZIP 压缩数据损坏": return String(localized:"ZIP 压缩数据损坏")
        case "ZIP 压缩数据提前结束": return String(localized:"ZIP 压缩数据提前结束")
        case "ZIP 压缩比异常": return String(localized:"ZIP 压缩比异常")
        case "ZIP 存储条目大小不符": return String(localized:"ZIP 存储条目大小不符")
        case "ZIP 数据范围无效": return String(localized:"ZIP 数据范围无效")
        case "ZIP 文件不完整": return String(localized:"ZIP 文件不完整")
        case "ZIP 文件过多": return String(localized:"ZIP 文件过多")
        case "ZIP 文件过大": return String(localized:"ZIP 文件过大")
        case "ZIP 本地头损坏": return String(localized:"ZIP 本地头损坏")
        case "ZIP 条目偏移无效": return String(localized:"ZIP 条目偏移无效")
        case "ZIP 条目大小校验失败": return String(localized:"ZIP 条目大小校验失败")
        case "ZIP 条目校验失败": return String(localized:"ZIP 条目校验失败")
        case "ZIP 条目解压后过大": return String(localized:"ZIP 条目解压后过大")
        case "ZIP 条目过多": return String(localized:"ZIP 条目过多")
        case "ZIP 解压总量超过限制": return String(localized:"ZIP 解压总量超过限制")
        case "ZIP64 中央目录损坏": return String(localized:"ZIP64 中央目录损坏")
        case "ZIP64 定位器缺失": return String(localized:"ZIP64 定位器缺失")
        case "不支持加密 ZIP": return String(localized:"不支持加密 ZIP")
        case "关闭 ZIP 文件失败": return String(localized:"关闭 ZIP 文件失败")
        case "内存不足": return String(localized:"内存不足")
        case "写入 ZIP 文件失败": return String(localized:"写入 ZIP 文件失败")
        case "找不到 ZIP 中央目录": return String(localized:"找不到 ZIP 中央目录")
        case "无法创建 ZIP 目录": return String(localized:"无法创建 ZIP 目录")
        case "无法创建 ZIP 目标目录": return String(localized:"无法创建 ZIP 目标目录")
        case "无法初始化解压器": return String(localized:"无法初始化解压器")
        case "无法映射 ZIP 文件": return String(localized:"无法映射 ZIP 文件")
        case "无法读取 ZIP": return String(localized:"无法读取 ZIP")
        case "缺少 ZIP 路径": return String(localized:"缺少 ZIP 路径")
        case "ZIP 包含重复路径": return String(localized:"ZIP 包含重复路径")
        case "无法写入 ZIP 文件": return String(localized:"无法写入 ZIP 文件")
        default: return message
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
                var error: UnsafeMutablePointer<CChar>?
                let result = readable.path.withCString { zip in
                    destination.path.withCString { dir in
                        // A coordinated read can run outside the caller's Swift task.
                        let state = progress.map { Unmanaged.passUnretained($0).toOpaque() }
                        return ng_unzip_cancellable(zip, dir, UInt64(limit), { opaque in
                            let stopped = opaque.map { Unmanaged<Progress>.fromOpaque($0).takeUnretainedValue().isCancelled }
                            return Task.isCancelled || stopped == true ? 1 : 0
                        }, state, &error)
                    }
                }
                defer { free(error) }
                if Task.isCancelled || progress?.isCancelled == true { throw CancellationError() }
                guard result == 0 else {
                    throw NoteError.invalid(error.map { localizedError(String(cString: $0)) } ?? String(localized:"ZIP 解压失败"))
                }
            }
        }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw NoteError.invalid("文件提供者未返回可读取的 ZIP") }
        try outcome.get()
    }
}
