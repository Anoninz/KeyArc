import AppKit

struct RunningApps {
    struct Candidate {
        let bundleID: String?
        let localizedName: String?
        let activationPolicy: NSApplication.ActivationPolicy
        let isTerminated: Bool

        var selectableID: String? {
            guard activationPolicy == .regular, !isTerminated, let bundleID, !bundleID.isEmpty else { return nil }
            return bundleID
        }
    }

    struct Entry: Equatable {
        let bundleID: String
        let name: String
    }

    private var recentIDs: [String] = []

    mutating func recordActivation(of candidate: Candidate) {
        guard let id = candidate.selectableID?.lowercased() else { return }
        recentIDs.removeAll { $0 == id }
        recentIDs.insert(id, at: 0)
        if recentIDs.count > 128 { recentIDs.removeLast() }
    }

    func entries(from candidates: [Candidate], excluding bundleID: String?) -> [Entry] {
        var seen = Set<String>()
        if let bundleID { seen.insert(bundleID.lowercased()) }
        let ranks = Dictionary(uniqueKeysWithValues: recentIDs.enumerated().map { ($0.element, $0.offset) })
        let entries = candidates.compactMap { candidate -> Entry? in
            guard let id = candidate.selectableID, seen.insert(id.lowercased()).inserted else { return nil }
            let name = candidate.localizedName.flatMap { $0.isEmpty ? nil : $0 } ?? id
            return Entry(bundleID: id, name: name)
        }
        return entries.sorted { first, second in
            let firstID = first.bundleID.lowercased()
            let secondID = second.bundleID.lowercased()
            let firstRank = ranks[firstID] ?? Int.max
            let secondRank = ranks[secondID] ?? Int.max
            if firstRank != secondRank { return firstRank < secondRank }
            let names = first.name.localizedStandardCompare(second.name)
            return names == .orderedSame ? firstID < secondID : names == .orderedAscending
        }
    }
}
