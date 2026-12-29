import Foundation
import PinyinEngine
import PinyinUI

/// 输入法进程内共享的引擎服务：后台加载词典（约 2 秒），完成后按需创建 InputComposer。
/// 加载未完成时先放行按键（原始字母直接进 App），避免卡住宿主输入。
final class PinyinEngineService {
    static let shared = PinyinEngineService()

    private let lock = NSLock()
    private var lexicon: Lexicon?
    private var decoder: PinyinDecoder?
    private var started = false

    private init() {}

    var isReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return decoder != nil
    }

    func startLoadingIfNeeded() {
        lock.lock()
        if started {
            lock.unlock()
            return
        }
        started = true
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let start = CFAbsoluteTimeGetCurrent()
            let bundled = Bundle.main.path(forResource: "lexicon", ofType: "bin") ?? Bundle.main.path(forResource: "lexicon", ofType: "tsv")
            let devFallback = FileManager.default.currentDirectoryPath + "/data/lexicon.bin"
            let path = bundled ?? devFallback
            guard let loadedLexicon = try? Lexicon(contentsOf: URL(fileURLWithPath: path)) else {
                NSLog("[PinyinX] 词典加载失败: %@", path)
                return
            }
            let loadedUserWords = loadedLexicon.loadUserDictionary(from: Lexicon.defaultUserDictionaryURL)
            let loadedDecoder = PinyinDecoder(lexicon: loadedLexicon)
            let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000

            guard let self else { return }
            self.lock.lock()
            self.lexicon = loadedLexicon
            self.decoder = loadedDecoder
            self.lock.unlock()
            NSLog("[PinyinX] 词典加载完成: %d 条, 用户词 %d 个, %.0f ms (来源: %@)",
                  loadedLexicon.entryCount, loadedUserWords, elapsed, path)
        }
    }

    /// 引擎就绪后创建一个新的输入会话；未就绪返回 nil。
    func makeComposer() -> InputComposer? {
        lock.lock()
        let decoder = self.decoder
        let lexicon = self.lexicon
        lock.unlock()
        guard let decoder, let lexicon else { return nil }

        let session = InputSession(decoder: decoder, pageSize: 9)
        let userPath = Lexicon.defaultUserDictionaryURL
        session.onLearnWord = { word, pinyin in
            lexicon.addUserWord(word, pinyin: pinyin)
            lexicon.saveUserDictionary(to: userPath)
        }
        return InputComposer(session: session)
    }
}
