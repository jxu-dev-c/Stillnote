import Foundation

extension Meeting {
    public mutating func setManualTitle(_ text: String) throws {
        title = try Validation.title(text)
        automaticTitle = false
    }

    /// An explicit naming request may start on a manual title. Only apply its result if
    /// that is still the title the user saw when the request began.
    public mutating func finishNaming(_ suggestion: String, suffix: String, startedWith original: Meeting) throws {
        guard title == original.title, automaticTitle == original.automaticTitle else {
            throw ValidationError("The meeting title changed while naming was in progress. The newer title was kept.")
        }
        applySuggestedTitle(suggestion, suffix: suffix)
    }

    public func validatedLink(_ address: String, title: String, replacing original: ContextLink? = nil) throws -> ContextLink {
        if let original, !contextLinks.contains(original) {
            throw ValidationError("The link changed while it was being edited. Reopen it to edit the latest version.")
        }
        let others = contextLinks.filter { $0.url != original?.url }
        guard others.count < Validation.maxContextLinks else {
            throw ValidationError("You can attach at most \(Validation.maxContextLinks) links to a meeting.")
        }
        let url = try Validation.contextLinkURL(address, existing: others)
        let label = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard label.count <= Validation.maxLinkTitleLength else {
            throw ValidationError("Use a link title of at most \(Validation.maxLinkTitleLength) characters.")
        }
        return ContextLink(url: url, title: label)
    }

    /// Revalidate against the latest document inside Store.update, after any page title lookup.
    public mutating func saveLink(_ link: ContextLink, replacing original: ContextLink? = nil) throws {
        let checked = try validatedLink(link.url, title: link.title, replacing: original)
        if let original, let index = contextLinks.firstIndex(of: original) {
            contextLinks[index] = checked
        } else {
            contextLinks.append(checked)
        }
    }

    public mutating func removeLink(_ address: String) throws {
        let url = try Validation.contextLinkURL(address)
        guard let index = contextLinks.firstIndex(where: { $0.url == url }) else {
            throw CLIError.notFound("No matching link on this meeting.")
        }
        contextLinks.remove(at: index)
    }
}
