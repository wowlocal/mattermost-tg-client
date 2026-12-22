import Foundation

extension PageSnapshot {
    /// Version 1 of the optional browser observation. Use the same indexes and limits as the
    /// text observation, and never serialize an element's internal ref or a secret field value.
    func modelData(full: Bool, previousRefs: Set<String>?, sideways: String?) -> [String: Any] {
        let maxText = full ? 6000 : 1500
        let maxElements = full ? 150 : 60
        var page: [String: Any] = [
            "version": 1, "url": self.url, "title": self.title, "scroll": self.scrollDescription,
            "full": full, "more_elements": self.truncated || self.elements.count > maxElements,
            "visible_text": self.text.count > maxText ? String(self.text.prefix(maxText - 1)) + "…" : self.text
        ]
        if !self.readyState.isEmpty && self.readyState != "complete" {
            page["loading"] = true
        }
        page["sideways"] = sideways
        page["elements"] = self.elements.prefix(maxElements).map { element -> [String: Any] in
            var row: [String: Any] = ["index": element.index, "kind": element.kind, "label": element.text]
            if let previousRefs, !previousRefs.contains(element.ref) {
                row["new"] = true
            }
            if let href = element.href {
                row["href"] = Element.shortHref(href)
            }
            if let type = element.inputType, !type.isEmpty {
                row["input_type"] = type
            }
            row["placeholder"] = element.placeholder
            if element.isSecret {
                row["secret"] = true
                row["filled"] = element.isFilled
            } else {
                row["value"] = element.value
                row["context"] = element.context
            }
            row["checked"] = element.checked
            row["options"] = element.options
            if element.isDisabled { row["disabled"] = true }
            if !element.inView { row["offscreen"] = true }
            if element.text.isEmpty { row["hint"] = element.hint }
            return row
        }
        return page
    }
}
