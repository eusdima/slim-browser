import Foundation

public enum SnapshotDiffer {
    public static func diff(previous: SemanticSnapshot, current: SemanticSnapshot) -> SnapshotDiff {
        let urlChanged = previous.url != current.url
        let titleChanged = previous.title != current.title

        var prevByRef: [String: SemanticNode] = [:]
        var prevByKey: [String: SemanticNode] = [:]
        for n in previous.nodes {
            prevByRef[n.ref] = n
            prevByKey[semanticKey(n)] = n
        }

        var matchedPrevRefs = Set<String>()
        var added: [SemanticNode] = []
        var changed: [SemanticNode] = []

        for curr in current.nodes {
            if let prev = prevByRef[curr.ref], sameIdentity(prev, curr) {
                matchedPrevRefs.insert(prev.ref)
                if prev != curr {
                    changed.append(curr)
                }
            } else if let prev = prevByKey[semanticKey(curr)], !matchedPrevRefs.contains(prev.ref) {
                matchedPrevRefs.insert(prev.ref)
                if hasContentChange(prev, curr) {
                    changed.append(curr)
                }
            } else {
                added.append(curr)
            }
        }

        let removed = previous.nodes
            .filter { !matchedPrevRefs.contains($0.ref) }
            .map(\.ref)

        let markdownChanged = previous.markdown != current.markdown
        var markdownSnippet: String?
        if markdownChanged {
            let prevLines = Set(
                previous.markdown
                    .components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            )
            let newLines = current.markdown
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !prevLines.contains($0) }

            if !newLines.isEmpty {
                let joined = newLines.prefix(40).joined(separator: "\n")
                markdownSnippet = joined.count > 1500
                    ? String(joined.prefix(1500)) + "\n…[truncated]"
                    : joined
            }
        }

        return SnapshotDiff(
            tabId: current.tabId,
            url: current.url,
            urlChanged: urlChanged,
            titleChanged: titleChanged,
            title: current.title,
            added: added,
            removed: removed,
            changed: changed,
            markdownChanged: markdownChanged,
            markdownSnippet: markdownSnippet
        )
    }

    private static func semanticKey(_ node: SemanticNode) -> String {
        "\(node.role)|\(node.tag)|\(node.name)|\(node.selector ?? "")"
    }

    private static func sameIdentity(_ a: SemanticNode, _ b: SemanticNode) -> Bool {
        a.role == b.role && a.tag == b.tag && (a.selector == b.selector || a.name == b.name)
    }

    private static func hasContentChange(_ a: SemanticNode, _ b: SemanticNode) -> Bool {
        a.name != b.name
            || a.value != b.value
            || a.href != b.href
            || a.checked != b.checked
            || a.disabled != b.disabled
            || a.placeholder != b.placeholder
    }
}
