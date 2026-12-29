extension SeedFeed {
    /// Alternate languages by merge key so boosts do not change the
    /// proportion of foreign posts in the scroll and launch fixtures.
    public static func load(into store: InfluxStore, count: Int = 2_000, mixedLanguages: Bool) async throws {
        guard mixedLanguages else {
            try await load(into: store, count: count)
            return
        }
        try await store.save(sources: sources)
        var sample = items(count: count)
        var foreign = Set<String>()
        var seen = Set<String>()
        for i in sample.indices {
            let key = sample[i].mergeKey
            if seen.insert(key).inserted, seen.count.isMultiple(of: 2) { foreign.insert(key) }
            guard foreign.contains(key) else { continue }
            if sample[i].title != nil { sample[i].title = "Le retour des bateaux sur la rivière" }
            let sentence = "Le premier bateau vient de partir et on entend la sirène depuis la cuisine."
            sample[i].body = Array(repeating: sentence, count: max(1, sample[i].body.count / sentence.count)).joined(separator: " ")
        }
        try await store.insert(sample)
    }
}
