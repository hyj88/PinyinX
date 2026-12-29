import Carbon
import Foundation

// 检查系统输入源列表中是否已注册 PinyinX。
// 用法：swift scripts/check_input_source.swift

func prop<T>(_ source: TISInputSource, _ key: CFString) -> T? {
    guard let raw = TISGetInputSourceProperty(source, key) else { return nil }
    return Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue() as? T
}

let all = TISCreateInputSourceList(nil, true).takeRetainedValue() as! [TISInputSource]
var found = false

for source in all {
    let id: String = prop(source, kTISPropertyInputSourceID) ?? ""
    guard id.contains("pinyinx") else { continue }
    found = true
    let name: String = prop(source, kTISPropertyLocalizedName) ?? "?"
    let enabled: Bool = prop(source, kTISPropertyInputSourceIsEnabled) ?? false
    let selectable: Bool = prop(source, kTISPropertyInputSourceIsSelectCapable) ?? false
    print("id=\(id) name=\(name) enabled=\(enabled) selectable=\(selectable)")
}

print(found ? "FOUND: PinyinX 已注册 (总输入源 \(all.count) 个)" : "NOT FOUND: PinyinX 未出现在输入源列表 (总输入源 \(all.count) 个)")
exit(found ? 0 : 1)
