// The model's text for raw snapshots (PageSnapshot.modelDescription, as AgentBrowserExecutor.observe renders it):
// reads a JSON array of snapshot objects on stdin, writes a JSON array of strings. build.sh compiles it with the
// PageSnapshot.swift of a revision, so "before" and "after" are each rendered by their own code.
import Foundation

@main
struct Render {
    static func main() {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let list = (try? JSONSerialization.jsonObject(with: input)) as? [Any] ?? []
        let out: [String] = list.map { raw in
            guard let snap = PageSnapshot.from(json: raw) else { return "" }
            return snap.modelDescription(maxTextChars: 1500, maxElements: 60, previousRefs: nil)
        }
        FileHandle.standardOutput.write(try! JSONSerialization.data(withJSONObject: out))
    }
}
