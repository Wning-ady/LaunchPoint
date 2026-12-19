import AppKit

@main
struct CompositionSearchFixture {
    @MainActor static func main() {
        _ = NSApplication.shared
        let editor = NSTextView()
        let url = URL(fileURLWithPath: "/Applications/系统设置.app")
        let item = AppItem(id: url.path, name: "系统设置", url: url,
                           icon: NSImage(size: NSSize(width: 16, height: 16)), bundleID: nil, alias: nil)
        let selection = NSRange(location: NSNotFound, length: 0)
        for input in ["x", "xi", "xi’tong", "xtsz", "x"] {
            editor.setMarkedText(input, selectedRange: NSRange(location: input.utf16.count, length: 0),
                                 replacementRange: selection)
            let query = SearchEngine.compositionPreview(editor.string, markedRange: editor.markedRange())
            guard let query, SearchEngine.rank(query, in: [item]).first?.id == item.id,
                  editor.hasMarkedText() else { print("FAIL",input,editor.string); exit(1) }
        }
        editor.insertText("系统", replacementRange: selection)
        precondition(SearchEngine.compositionPreview(editor.string, markedRange: editor.markedRange()) == nil)
        precondition(editor.string == "系统")
        precondition(SearchEngine.compositionPreview("A B xi'tong", markedRange: NSRange(location: 4, length: 7)) == "A B xitong")
        print("PASS live pinyin, initials, deletion, commit, separators")
    }
}
