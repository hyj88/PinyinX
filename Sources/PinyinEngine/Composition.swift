import Foundation

/// 一次输入会话的拼音缓冲（M0 最小实现）。
/// 只维护原始拼音串，候选生成与上屏策略由上层 InputController 决定。
public struct Composition: Equatable {
    public private(set) var raw: String

    public init() {
        raw = ""
    }

    public var isEmpty: Bool { raw.isEmpty }

    /// 追加一个字母；非 ASCII 字母返回 false（交给系统处理）。
    @discardableResult
    public mutating func append(_ character: Character) -> Bool {
        guard character.isASCII, character.isLetter else { return false }
        raw.append(contentsOf: character.lowercased())
        return true
    }

    /// 删除末尾字符；空缓冲返回 false。
    @discardableResult
    public mutating func deleteBackward() -> Bool {
        guard !raw.isEmpty else { return false }
        raw.removeLast()
        return true
    }

    public mutating func clear() {
        raw = ""
    }
}
