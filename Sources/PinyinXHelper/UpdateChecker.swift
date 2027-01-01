import Foundation

/// 从 GitHub Releases 检查并下载更新（只在用户点菜单「检查更新…」时触发，不做后台自动检查）。
enum UpdateChecker {
    // MARK: - 仓库位置

    static let owner = "hyj88"
    static let repo = "PinyinX"

    /// 发布页（检查失败时引导用户手动打开）
    static let releasesPageURL = URL(string: "https://github.com/\(owner)/\(repo)/releases")!
    /// GitHub REST API：最新正式 Release（不含草稿与预发布）
    static let latestAPIURL = URL(string: "https://api.github.com/repos/\(owner)/\(repo)/releases/latest")!
    /// 备用源：Releases 的 Atom feed（html 页面同域，不受 API 匿名限流影响）
    static let releasesAtomURL = URL(string: "https://github.com/\(owner)/\(repo)/releases.atom")!

    // MARK: - 当前版本

    /// 当前 App 版本，取自 Info.plist 的 CFBundleShortVersionString
    static var currentVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.0.0"
    }

    // MARK: - 数据模型

    struct ReleaseInfo: Sendable {
        /// 去掉前缀 v 的版本号，如 "0.6.1"
        let version: String
        /// 原始 tag，如 "v0.6.1"
        let tag: String
        let name: String
        /// Release 说明原文（Markdown）
        let notes: String
        let htmlURL: URL
        /// 安装包（.pkg 附件）直链；该版本没传附件时为 nil
        let pkgURL: URL?
        let pkgSize: Int64?
        let pkgName: String?
    }

    enum UpdateError: LocalizedError {
        case httpStatus(Int)
        case badResponse
        case downloadFailed(Int)
        case cancelled
        case incomplete
        case sizeMismatch(expected: Int64, actual: Int64)
        case fetchFailed(api: String, atom: String)

        var errorDescription: String? {
            switch self {
            case .httpStatus(403):
                return "GitHub API 返回 403（匿名请求可能被限流，稍后再试）。"
            case .httpStatus(404):
                return "GitHub 上还没有正式发布的 Release（404）。"
            case .httpStatus(let code):
                return "GitHub 返回错误状态 \(code)。"
            case .badResponse:
                return "GitHub 返回的内容无法解析。"
            case .downloadFailed(let code):
                return "下载安装包失败（HTTP \(code)）。"
            case .cancelled:
                return "已取消下载。"
            case .incomplete:
                return "安装包下载不完整（网络连接中断），可重新点「下载并安装」再试。"
            case .sizeMismatch(let expected, let actual):
                return "安装包大小校验失败（期望 \(expected) 字节，实际 \(actual) 字节），文件不完整或已变化，请重新下载。"
            case .fetchFailed(let api, let atom):
                return "无法从 GitHub 获取版本信息。\nAPI：\(api)\n备用源：\(atom)"
            }
        }
    }

    // MARK: - 版本比较

    /// 去掉前缀 v 与 -beta / +build 之类后缀，得到纯版本号
    static func normalizedVersionString(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("v") { s.removeFirst() }
        if let cut = s.firstIndex(where: { $0 == "-" || $0 == "+" || $0 == " " }) {
            s = String(s[..<cut])
        }
        return s
    }

    private static func versionParts(_ raw: String) -> [Int] {
        normalizedVersionString(raw).split(separator: ".").map { part in
            Int(part.prefix(while: { $0.isNumber })) ?? 0
        }
    }

    /// candidate 是否比 current 新（逐段数字比较，缺失段按 0，如 0.10.0 > 0.9.9）
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = versionParts(candidate)
        let b = versionParts(current)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    // MARK: - 请求

    private static func makeRequest(_ url: URL, timeout: TimeInterval = 15) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        // GitHub API 要求带 User-Agent；同时不携带任何本机信息
        request.setValue("PinyinX/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        return request
    }

    /// 查询 GitHub 上最新的正式 Release：先走 REST API；失败（如匿名限流 403、api 域名不可达）自动退回 releases.atom
    static func fetchLatest() async throws -> ReleaseInfo {
        do {
            return try await fetchLatestViaAPI()
        } catch {
            let apiError = error
            do {
                return try await fetchLatestViaAtom()
            } catch {
                throw UpdateError.fetchFailed(api: apiError.localizedDescription, atom: error.localizedDescription)
            }
        }
    }

    /// 官方 REST API 方式（信息最全：附件名、大小、正式版过滤）
    static func fetchLatestViaAPI() async throws -> ReleaseInfo {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let (data, response) = try await session.data(for: makeRequest(latestAPIURL))
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw UpdateError.httpStatus(http.statusCode)
        }
        return try parseLatestRelease(data)
    }

    /// 备用方式：解析 releases.atom（第一条 entry 即最新 Release）
    static func fetchLatestViaAtom() async throws -> ReleaseInfo {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: releasesAtomURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("PinyinX/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/atom+xml, application/xml;q=0.9, */*;q=0.8", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw UpdateError.httpStatus(http.statusCode)
        }
        var release = try parseAtomFeed(data)
        // Atom feed 不含附件列表：按 Release 的固定命名约定探测安装包是否存在
        let candidate = URL(string: "https://github.com/\(owner)/\(repo)/releases/download/\(release.tag)/PinyinX-\(release.version).pkg")
        var pkgURL: URL?
        var pkgSize: Int64?
        if let candidate {
            let probe = await probeAsset(candidate)
            if probe.exists {
                pkgURL = candidate
                pkgSize = probe.size
            }
        }
        release = ReleaseInfo(
            version: release.version,
            tag: release.tag,
            name: release.name,
            notes: release.notes,
            htmlURL: release.htmlURL,
            pkgURL: pkgURL,
            pkgSize: pkgSize,
            pkgName: pkgURL?.lastPathComponent
        )
        return release
    }

    /// HEAD 探测附件是否存在（跟随重定向到对象存储），顺带取回文件大小（取不到为 nil）
    private static func probeAsset(_ url: URL) async -> (exists: Bool, size: Int64?) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "HEAD"
        request.setValue("PinyinX/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<400).contains(http.statusCode) else {
                return (false, nil)
            }
            let length = http.expectedContentLength
            return (true, length > 0 ? length : nil)
        } catch {
            return (false, nil)
        }
    }

    /// 解析 releases.atom 的第一条 entry（单独拆出来方便自检）
    static func parseAtomFeed(_ data: Data) throws -> ReleaseInfo {
        let collector = AtomEntryCollector()
        let parser = XMLParser(data: data)
        parser.delegate = collector
        guard parser.parse(), let entry = collector.firstEntry else {
            throw UpdateError.badResponse
        }
        // 优先用 entry 里的 alternate 链接（releases/tag/<tag>），没有就用 id 末段拼出来
        var href = entry.link
        if href.isEmpty {
            let idTail = entry.id.components(separatedBy: "/").last ?? ""
            if !idTail.isEmpty {
                href = "https://github.com/\(owner)/\(repo)/releases/tag/\(idTail)"
            }
        }
        guard let htmlURL = URL(string: href), let tag = href.components(separatedBy: "/").last, !tag.isEmpty else {
            throw UpdateError.badResponse
        }
        let version = normalizedVersionString(tag)
        let title = entry.title.isEmpty ? tag : entry.title
        // Atom 的 content 是 HTML（已由 XMLParser 解码实体），转成纯文本供弹窗展示
        let notes = htmlToPlain(entry.content)
        return ReleaseInfo(
            version: version,
            tag: tag,
            name: title,
            notes: notes,
            htmlURL: htmlURL,
            pkgURL: nil,
            pkgSize: nil,
            pkgName: nil
        )
    }

    /// 极简 HTML → 纯文本（Release 说明里常见 h2/h3/ul/li/p/strong/code/br）
    static func htmlToPlain(_ html: String) -> String {
        var s = html.replacingOccurrences(of: "\r\n", with: "\n")
        let blockBreaks = [
            "<br>", "<br/>", "<br />", "</p>", "</li>", "</h1>", "</h2>", "</h3>", "</h4>", "</div>", "</tr>", "</ul>", "</ol>",
        ]
        for token in blockBreaks {
            s = s.replacingOccurrences(of: token, with: "\n", options: .caseInsensitive)
        }
        s = s.replacingOccurrences(of: "<li>", with: "- ", options: .caseInsensitive)
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let entities: [(String, String)] = [
            ("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
            ("&#39;", "'"), ("&#x27;", "'"), ("&#x2F;", "/"), ("&amp;", "&"),
        ]
        for (entity, replacement) in entities {
            s = s.replacingOccurrences(of: entity, with: replacement)
        }
        // 连续空行压成一个
        s = s.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 收集 Atom feed 里的第一条 entry
    private final class AtomEntryCollector: NSObject, XMLParserDelegate {
        struct Entry {
            var title = ""
            var id = ""
            var link = ""
            var content = ""
        }

        private(set) var firstEntry: Entry?
        private var current: Entry?
        private var buffer = ""

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            if elementName == "entry" {
                if firstEntry == nil, current == nil {
                    current = Entry()
                    buffer = ""
                }
                return
            }
            guard current != nil else { return }
            buffer = ""
            if elementName == "link", current?.link.isEmpty == true, let href = attributeDict["href"] {
                let rel = attributeDict["rel"] ?? "alternate"
                if rel == "alternate" { current?.link = href }
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard current != nil else { return }
            buffer += string
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            guard var entry = current else { return }
            switch elementName {
            case "title":
                entry.title = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                current = entry
            case "id":
                entry.id = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                current = entry
            case "content":
                entry.content = buffer
                current = entry
            case "entry":
                firstEntry = entry
                current = nil
            default:
                break
            }
            buffer = ""
        }
    }

    /// 解析 /releases/latest 的 JSON（单独拆出来方便自检）
    static func parseLatestRelease(_ data: Data) throws -> ReleaseInfo {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = obj["tag_name"] as? String, !tag.isEmpty else {
            throw UpdateError.badResponse
        }
        let version = normalizedVersionString(tag)
        let htmlURL = (obj["html_url"] as? String).flatMap(URL.init(string:)) ?? releasesPageURL
        let notes = obj["body"] as? String ?? ""
        let name = obj["name"] as? String ?? tag

        var pkgURL: URL?
        var pkgSize: Int64?
        var pkgName: String?
        if let assets = obj["assets"] as? [[String: Any]] {
            let pkgs = assets.filter { (($0["name"] as? String) ?? "").lowercased().hasSuffix(".pkg") }
            // 优先挑与本版本号匹配的安装包，其次任意第一个 .pkg
            let expected = "pinyinx-\(version).pkg".lowercased()
            let chosen = pkgs.first { (($0["name"] as? String) ?? "").lowercased() == expected } ?? pkgs.first
            if let asset = chosen,
               let urlString = asset["browser_download_url"] as? String,
               let url = URL(string: urlString) {
                pkgURL = url
                pkgName = asset["name"] as? String
                pkgSize = (asset["size"] as? NSNumber)?.int64Value
            }
        }
        return ReleaseInfo(
            version: version,
            tag: tag,
            name: name,
            notes: notes,
            htmlURL: htmlURL,
            pkgURL: pkgURL,
            pkgSize: pkgSize,
            pkgName: pkgName
        )
    }

    // MARK: - 下载

    /// 更新安装包的保存目录（放缓存目录，避免触发「下载文件夹」权限弹窗）
    static var updatesDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("PinyinX/Updates", isDirectory: true)
    }

    /// 下载句柄：让界面上的「取消下载」能真正中止正在进行的 URLSession 下载任务
    final class DownloadHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionTask?
        private var cancelled = false

        func attach(_ task: URLSessionTask) {
            lock.lock()
            let alreadyCancelled = cancelled
            self.task = task
            lock.unlock()
            if alreadyCancelled { task.cancel() }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let current = task
            lock.unlock()
            current?.cancel()
        }
    }

    /// 下载响应对应的落盘方式（200 / 206 + Content-Range 的判定结果，单独拆出便于自检）
    enum RangeResponse: Equatable {
        /// 200：服务端忽略 Range（或本来就没带 Range），清空临时文件从头写
        case full(expectedTotal: Int64)
        /// 206 但从字节 0 开始：同样清空从头写；总量取 Content-Range 的 total，而不是本段长度
        case restart(expectedTotal: Int64)
        /// 206 从请求的偏移继续写
        case resume(baseOffset: Int64, expectedTotal: Int64)
        /// 206 但 Content-Range 缺失/损坏/起点不对：本轮放弃
        case reject
    }

    /// 解析 Content-Range: `bytes <start>-<end>/<total>`；格式不对或 total 缺失返回 nil
    static func parseContentRange(_ header: String?) -> (start: Int64, end: Int64, total: Int64)? {
        guard let header else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let rest = trimmed.dropFirst(6)
        let parts = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let span = parts[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard span.count == 2,
              let start = Int64(span[0].trimmingCharacters(in: .whitespaces)),
              let end = Int64(span[1].trimmingCharacters(in: .whitespaces)),
              let total = Int64(parts[1].trimmingCharacters(in: .whitespaces)),
              start >= 0, end >= start, total > end else { return nil }
        return (start, end, total)
    }

    /// 根据状态码与 Content-Range 判定下载响应类型。关键点：206 一律必须带合法 Content-Range，
    /// 且总量用 total（整文件大小），不能用本段长度 http.expectedContentLength 冒充。
    static func resolveRangeResponse(
        statusCode: Int,
        contentRangeHeader: String?,
        expectedContentLength: Int64,
        requestedOffset: Int64
    ) -> RangeResponse {
        if statusCode == 200 {
            return .full(expectedTotal: expectedContentLength > 0 ? expectedContentLength : -1)
        }
        guard statusCode == 206, let range = parseContentRange(contentRangeHeader) else {
            return .reject
        }
        if range.start == 0 {
            return .restart(expectedTotal: range.total)
        }
        guard range.start == requestedOffset else { return .reject }
        return .resume(baseOffset: range.start, expectedTotal: range.total)
    }

    /// 下载安装包到 destination，返回落地后的文件 URL；可用 handle.cancel() 中止
    ///
    /// 网络不稳（连接被中间设备重置、超时）时的策略：
    /// - 边收边写到 `<destination>.download` 临时文件，连接断了已收的字节不丢；
    /// - 下一轮带 HTTP `Range: bytes=<已收字节>-` 续传（GitHub 对象存储支持 206）；
    /// - 只要某一轮还在收到数据就一直续传（最多 40 轮）；连续 3 轮一个字节都没收到才放弃；
    /// - 取消或最终失败会清理临时文件；服务端忽略 Range（返回 200）时自动从头覆盖重下。
    /// - expectedSize 非空时（Release 附件声明的字节数）落地前会校验文件大小，对不上绝不当成完成。
    static func download(
        _ url: URL,
        to destination: URL,
        expectedSize: Int64? = nil,
        handle: DownloadHandle,
        onProgress: ((_ downloaded: Int64, _ total: Int64) -> Void)? = nil
    ) async throws -> URL {
        let fm = FileManager.default
        let partial = destination.appendingPathExtension("download")
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            try? fm.removeItem(at: destination)
        }

        var lastError: Error = UpdateError.incomplete
        var zeroProgressRounds = 0
        for round in 0..<40 {
            let before = fm.fileExists(atPath: partial.path) ? fileSize(partial) : 0
            do {
                let outcome = try await downloadRound(url, partial: partial, startOffset: before, expectedSize: expectedSize, handle: handle, onProgress: onProgress)
                switch outcome {
                case .complete:
                    let produced = fm.fileExists(atPath: partial.path) ? fileSize(partial) : 0
                    if let expectedSize, expectedSize > 0, produced != expectedSize {
                        if produced > expectedSize {
                            // 比声明还大：多半是错误页面/换了附件，重试无意义，直接报错
                            try? fm.removeItem(at: partial)
                            throw UpdateError.sizeMismatch(expected: expectedSize, actual: produced)
                        }
                        // 偏短：保留临时文件，下一轮按 Range 续传补齐
                        lastError = UpdateError.incomplete
                    } else {
                        if fm.fileExists(atPath: destination.path) {
                            try? fm.removeItem(at: destination)
                        }
                        try fm.moveItem(at: partial, to: destination)
                        return destination
                    }
                case .incomplete:
                    lastError = UpdateError.incomplete
                }
            } catch UpdateError.cancelled {
                try? fm.removeItem(at: partial)
                throw UpdateError.cancelled
            } catch let error as UpdateError {
                switch error {
                case .sizeMismatch, .cancelled:
                    try? fm.removeItem(at: partial)
                    throw error
                default:
                    lastError = error
                }
            } catch {
                lastError = error
                if !isTransientNetworkError(error) {
                    try? fm.removeItem(at: partial)
                    throw error
                }
            }

            let after = fm.fileExists(atPath: partial.path) ? fileSize(partial) : 0
            if after > before {
                zeroProgressRounds = 0
            } else {
                zeroProgressRounds += 1
                if zeroProgressRounds >= 3 { break }
            }
            if round < 39 {
                try await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        try? fm.removeItem(at: partial)
        throw lastError
    }

    /// 可重试的网络抖动错误（离线、取消不重试）
    private static func isTransientNetworkError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .networkConnectionLost, .timedOut, .cannotConnectToHost, .dnsLookupFailed, .secureConnectionFailed:
            return true
        default:
            return false
        }
    }

    private enum DownloadOutcome {
        case complete
        case incomplete
    }

    private static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }

    /// 单轮下载：从 startOffset 起（0 = 从头），数据一边到一边追加写 partial
    private static func downloadRound(
        _ url: URL,
        partial: URL,
        startOffset: Int64,
        expectedSize: Int64?,
        handle: DownloadHandle,
        onProgress: ((Int64, Int64) -> Void)?
    ) async throws -> DownloadOutcome {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 900
        let delegate = StreamDownloadDelegate(partial: partial, requestedOffset: startOffset, expectedSize: expectedSize, onProgress: onProgress)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = makeRequest(url, timeout: 60)
        if startOffset > 0 {
            request.setValue("bytes=\(startOffset)-", forHTTPHeaderField: "Range")
        }
        let task = session.dataTask(with: request)
        handle.attach(task)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<DownloadOutcome, Error>) in
                delegate.start(task: task, continuation: continuation)
                task.resume()
            }
        } onCancel: {
            handle.cancel()
        }
    }

    /// 流式下载代理：把 dataTask 收到的数据直接写进临时文件，断线时已收字节得以保留
    private final class StreamDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let partial: URL
        private let requestedOffset: Int64
        /// Release 附件声明的字节数（取不到为 nil）；服务端没给总量时作兜底校验
        private let expectedSize: Int64?
        private let onProgress: ((Int64, Int64) -> Void)?
        private let fm = FileManager.default
        private var fileHandle: FileHandle?
        private var baseOffset: Int64 = 0
        private var received: Int64 = 0
        private var expectedTotal: Int64 = -1
        private var statusCode = 0
        private var continuation: CheckedContinuation<DownloadOutcome, Error>?
        private var task: URLSessionDataTask?
        private var didFinish = false

        init(partial: URL, requestedOffset: Int64, expectedSize: Int64?, onProgress: ((Int64, Int64) -> Void)?) {
            self.partial = partial
            self.requestedOffset = requestedOffset
            self.expectedSize = expectedSize
            self.onProgress = onProgress
        }

        func start(task: URLSessionDataTask, continuation: CheckedContinuation<DownloadOutcome, Error>) {
            self.task = task
            self.continuation = continuation
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                finish(.failure(UpdateError.badResponse))
                return
            }
            statusCode = http.statusCode
            if statusCode == 416 {
                // 本地残留的临时文件不被服务端接受（比如比远端还大）：删掉，下一轮从头下
                try? fm.removeItem(at: partial)
                completionHandler(.cancel)
                finish(.success(.incomplete))
                return
            }
            guard statusCode == 200 || statusCode == 206 else {
                completionHandler(.cancel)
                finish(.failure(UpdateError.downloadFailed(statusCode)))
                return
            }

            // 200 / 206 的落盘方式统一由 resolveRangeResponse 判定：
            // 206 必须带合法 Content-Range，且总量取整文件大小（range.total），绝不能用本段长度 http.expectedContentLength。
            let resolution = UpdateChecker.resolveRangeResponse(
                statusCode: statusCode,
                contentRangeHeader: http.value(forHTTPHeaderField: "Content-Range"),
                expectedContentLength: http.expectedContentLength,
                requestedOffset: requestedOffset
            )
            switch resolution {
            case .full(let total), .restart(let total):
                // 服务端忽略 Range、本来就从 0 开始、或 206 返回的就是从 0 起的一段：清空临时文件，从 0 写
                baseOffset = 0
                expectedTotal = total > 0 ? total : (expectedSize ?? -1)
                do {
                    if fm.fileExists(atPath: partial.path) {
                        try fm.removeItem(at: partial)
                    }
                    guard fm.createFile(atPath: partial.path, contents: nil) else {
                        completionHandler(.cancel)
                        finish(.failure(UpdateError.incomplete))
                        return
                    }
                    fileHandle = try FileHandle(forWritingTo: partial)
                } catch {
                    completionHandler(.cancel)
                    finish(.failure(error))
                    return
                }
            case .resume(let base, let total):
                // 正常续传：接着已有文件往后写
                guard base == requestedOffset,
                      fm.fileExists(atPath: partial.path),
                      let handle = try? FileHandle(forWritingTo: partial) else {
                    completionHandler(.cancel)
                    finish(.success(.incomplete))
                    return
                }
                let existing = (try? handle.seekToEnd()) ?? 0
                guard existing == UInt64(base) else {
                    // 临时文件长度和服务端返回的起点对不上：本轮作废，下一轮按文件实际长度重新请求
                    try? handle.close()
                    completionHandler(.cancel)
                    finish(.success(.incomplete))
                    return
                }
                baseOffset = base
                expectedTotal = total > 0 ? total : (expectedSize ?? -1)
                fileHandle = handle
            case .reject:
                // 206 但 Content-Range 缺失/损坏/起点不对：不能把这一轮当成完成；
                // 如果之前已有临时文件，删掉让下一轮从 0 重新下（避免一直拿残缺区间续传）
                if requestedOffset > 0 {
                    try? fm.removeItem(at: partial)
                }
                completionHandler(.cancel)
                finish(.success(.incomplete))
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard let fileHandle else { return }
            do {
                try fileHandle.write(contentsOf: data)
            } catch {
                task?.cancel()
                finish(.failure(error))
                return
            }
            received += Int64(data.count)
            onProgress?(baseOffset + received, expectedTotal)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            try? fileHandle?.close()
            fileHandle = nil
            if let error {
                if let urlError = error as? URLError, urlError.code == .cancelled {
                    finish(.failure(UpdateError.cancelled))
                } else {
                    finish(.failure(error))
                }
                return
            }
            if expectedTotal > 0 {
                finish(.success(baseOffset + received >= expectedTotal ? .complete : .incomplete))
            } else if statusCode == 200 {
                // 200 且服务端没给 Content-Length（chunked 等）：HTTP 正常收完才算完整；
                // 若 Release 声明了 expectedSize，外层 download() 落地前还会再比对一次文件大小
                finish(.success(received > 0 ? .complete : .incomplete))
            } else {
                // 206 却没有任何总量信息：宁可当不完整让外层重试，也不能把一段当成整包
                finish(.success(.incomplete))
            }
        }

        private func finish(_ result: Result<DownloadOutcome, Error>) {
            guard !didFinish else { return }
            didFinish = true
            guard let continuation else { return }
            self.continuation = nil
            continuation.resume(with: result)
        }
    }

    /// 下载保存的本地文件名：把 `\` 也当路径分隔符，只取最后一段；
    /// 空 / `.` / `..` / 含控制字符的结果一律退回 fallback（防目录穿越与非法文件名）
    static func safeFileName(_ raw: String?, fallback: String) -> String {
        let normalized = (raw ?? "").replacingOccurrences(of: "\\", with: "/")
        let last = normalized.components(separatedBy: "/").last(where: { !$0.isEmpty }) ?? ""
        let cleaned = String(last.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." { return fallback }
        return cleaned
    }

    // MARK: - 展示辅助

    /// 把 Release 说明的 Markdown 压成弹窗能读的纯文本（去标题 #、**、反引号，列表改 •），过长截断
    static func plainNotes(from markdown: String, maxLength: Int = 900) -> String {
        var lines: [String] = []
        for raw in markdown.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") {
                let stripped = line.drop(while: { $0 == "#" })
                line = String(stripped).trimmingCharacters(in: .whitespaces)
            }
            if line.hasPrefix("- ") || line.hasPrefix("* ") {
                line = "• " + String(line.dropFirst(2))
            }
            line = line.replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "__", with: "")
                .replacingOccurrences(of: "`", with: "")
            lines.append(line)
        }
        // 连续空行压成一个
        var compact: [String] = []
        var blankRun = 0
        for line in lines {
            if line.isEmpty {
                blankRun += 1
                if blankRun > 1 { continue }
            } else {
                blankRun = 0
            }
            compact.append(line)
        }
        var text = compact.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count > maxLength {
            text = String(text.prefix(maxLength)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return text
    }

    /// 字节数转「12.3 MB」这样的展示文本
    static func formatBytes(_ bytes: Int64) -> String {
        if bytes <= 0 { return "大小未知" }
        let mb = Double(bytes) / 1_048_576.0
        if mb >= 1 { return String(format: "%.1f MB", mb) }
        return String(format: "%.0f KB", Double(bytes) / 1024.0)
    }
}
