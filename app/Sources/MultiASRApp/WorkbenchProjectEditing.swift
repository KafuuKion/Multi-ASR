import Foundation

enum TranscriptMergeDirection: Sendable {
    case previous
    case next
}

extension AppViewModel {
    func storedSentenceBoundaries() async -> [String: ProjectTextBoundary] {
        guard let store, let documentID,
              let structure = try? await store.loadStructure(documentID: documentID) else { return [:] }
        return Dictionary(uniqueKeysWithValues: structure.sentences.map { ($0.id, $0.boundary) })
    }

    func markSentenceTimingsStale(paragraphID: String) async {
        guard let store, let documentID,
              var structure = try? await store.loadStructure(documentID: documentID) else { return }
        for index in structure.sentences.indices where structure.sentences[index].paragraphID == paragraphID {
            structure.sentences[index].boundary.state = structure.sentences[index].boundary.startSeconds == nil
                ? .unresolved : .stale
        }
        try? await store.replaceStructure(documentID: documentID, structure: structure)
    }

    func updateParagraphTiming(id: String, startSeconds: Double, endSeconds: Double) {
        guard startSeconds >= 0, endSeconds >= startSeconds,
              let index = segments.firstIndex(where: { $0.id == id }) else {
            errorMessage = "结束时间必须不早于开始时间。"
            return
        }
        segments[index].startSeconds = startSeconds
        segments[index].endSeconds = endSeconds
        segments[index].timingState = .manual
        Task {
            if let store, let documentID {
                try? await store.updateParagraphTiming(
                    documentID: documentID,
                    paragraphID: id,
                    boundary: ProjectTextBoundary(
                        startSeconds: startSeconds,
                        endSeconds: endSeconds,
                        state: .manual
                    )
                )
            }
            await createRevision(reason: "修改段落时间")
        }
    }

    func updateSentenceTiming(
        sentenceID: String,
        paragraphID: String,
        text: String,
        language: String,
        startSeconds: Double,
        endSeconds: Double
    ) {
        guard startSeconds >= 0, endSeconds >= startSeconds else {
            errorMessage = "结束时间必须不早于开始时间。"
            return
        }
        Task {
            guard let store, let documentID else { return }
            var structure = (try? await projectStructureSnapshot()) ?? TranscriptStructure(
                paragraphs: [], sentences: [], words: []
            )
            let boundary = ProjectTextBoundary(
                startSeconds: startSeconds,
                endSeconds: endSeconds,
                state: .manual
            )
            if let index = structure.sentences.firstIndex(where: { $0.id == sentenceID }) {
                structure.sentences[index].boundary = boundary
                structure.sentences[index].text = text
            } else {
                structure.sentences.append(
                    ProjectSentence(
                        id: sentenceID,
                        paragraphID: paragraphID,
                        text: text,
                        language: language,
                        boundary: boundary
                    )
                )
            }
            do {
                try await store.replaceStructure(documentID: documentID, structure: structure)
                _ = try await store.createStructureRevision(documentID: documentID, reason: "修改句子时间")
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func updateWordTiming(id: String, startSeconds: Double, endSeconds: Double) {
        guard startSeconds >= 0, endSeconds >= startSeconds,
              let index = words.firstIndex(where: { $0.id == id }) else {
            errorMessage = "结束时间必须不早于开始时间。"
            return
        }
        words[index].startSeconds = startSeconds
        words[index].endSeconds = endSeconds
        words[index].timingState = .manual
        Task {
            await saveWords()
            if let store, let documentID {
                try? await store.updateWordTiming(
                    documentID: documentID,
                    wordID: id,
                    boundary: ProjectTextBoundary(
                        startSeconds: startSeconds,
                        endSeconds: endSeconds,
                        state: .manual
                    )
                )
                _ = try? await store.createStructureRevision(documentID: documentID, reason: "修改字词时间")
            }
        }
    }

    func deleteSegment(id: String) {
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return }
        let deleted = segments.remove(at: index)
        words.removeAll { (deleted.startSeconds...deleted.endSeconds).overlaps($0.startSeconds...$0.endSeconds) }
        persistStructuralEdit(reason: "删除条目")
    }

    @discardableResult
    func mergeSegment(id: String, direction: TranscriptMergeDirection) -> String? {
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return nil }
        switch direction {
        case .previous:
            guard index > 0 else { return nil }
            let current = segments.remove(at: index)
            segments[index - 1].text = [segments[index - 1].text, current.text]
                .filter { !$0.isEmpty }.joined(separator: " ")
            segments[index - 1].endSeconds = max(segments[index - 1].endSeconds, current.endSeconds)
            segments[index - 1].timingState = .manual
            let selectedID = segments[index - 1].id
            persistStructuralEdit(reason: "向前合并条目")
            return selectedID
        case .next:
            guard index + 1 < segments.count else { return nil }
            let next = segments.remove(at: index + 1)
            segments[index].text = [segments[index].text, next.text]
                .filter { !$0.isEmpty }.joined(separator: " ")
            segments[index].endSeconds = max(segments[index].endSeconds, next.endSeconds)
            segments[index].timingState = .manual
            let selectedID = segments[index].id
            persistStructuralEdit(reason: "向后合并条目")
            return selectedID
        }
    }

    @discardableResult
    func insertSegmentAfter(id: String) -> String? {
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return nil }
        let newID = UUID().uuidString
        let insertionPoint = segments[index].endSeconds
        segments.insert(
            TranscriptSegment(
                id: newID,
                startSeconds: insertionPoint,
                endSeconds: insertionPoint,
                text: "",
                language: segments[index].language,
                timingState: .unresolved
            ),
            at: index + 1
        )
        persistStructuralEdit(reason: "向后插入条目")
        return newID
    }

    func projectStructureSnapshot() async throws -> TranscriptStructure {
        let existing: TranscriptStructure
        if let store, let documentID {
            existing = (try? await store.loadStructure(documentID: documentID))
                ?? TranscriptStructure(paragraphs: [], sentences: [], words: [])
        } else {
            existing = TranscriptStructure(paragraphs: [], sentences: [], words: [])
        }
        let validParagraphIDs = Set(segments.map(\.id))
        let existingSentences = Dictionary(uniqueKeysWithValues: existing.sentences.map { ($0.id, $0) })
        let projections = SentenceProjectionBuilder.build(
            segments: segments,
            words: words.sorted { $0.startSeconds < $1.startSeconds }
        )
        let sentences = projections.map { projection in
            let segment = segments.first(where: { $0.id == projection.segmentID })
            let automaticBoundary: ProjectTextBoundary
            if let start = projection.startSeconds, let end = projection.endSeconds {
                let state: TranscriptTimingState = projection.words.contains(where: { $0.timingState == .stale })
                    ? .stale : .aligned
                automaticBoundary = ProjectTextBoundary(
                    startSeconds: start,
                    endSeconds: end,
                    state: state
                )
            } else if let saved = existingSentences[projection.id], saved.text == projection.text {
                automaticBoundary = saved.boundary
            } else {
                automaticBoundary = .unresolved
            }
            return ProjectSentence(
                id: projection.id,
                paragraphID: projection.segmentID,
                text: projection.text,
                language: segment?.language ?? "自动",
                boundary: automaticBoundary
            )
        }
        var wordOwners: [String: (String, String)] = [:]
        for projection in projections {
            for word in projection.words {
                wordOwners[word.id] = (projection.segmentID, projection.id)
            }
        }
        let projectWords = words.map { word in
            let owner = wordOwners[word.id]
            return ProjectWord(
                id: word.id,
                paragraphID: owner?.0,
                sentenceID: owner?.1,
                text: word.text,
                boundary: ProjectTextBoundary(
                    startSeconds: word.startSeconds,
                    endSeconds: word.endSeconds,
                    state: word.timingState
                )
            )
        }
        let paragraphs = segments.map { segment in
            ProjectParagraph(
                id: segment.id,
                text: segment.text,
                language: segment.language,
                boundary: ProjectTextBoundary(
                    startSeconds: segment.timingState == .unresolved ? nil : segment.startSeconds,
                    endSeconds: segment.timingState == .unresolved ? nil : segment.endSeconds,
                    state: segment.timingState
                )
            )
        }
        return TranscriptStructure(
            paragraphs: paragraphs,
            sentences: sentences.filter { validParagraphIDs.contains($0.paragraphID) },
            words: projectWords
        )
    }

    func projectDocumentSnapshot(karaoke: KaraokeProject? = nil) async throws -> ProjectDocument {
        guard let importedURL else {
            throw CocoaError(.fileNoSuchFile)
        }
        await saveWorkingCopy()
        let structure = try await projectStructureSnapshot()
        return ProjectDocument(
            id: documentID ?? UUID().uuidString,
            media: ProjectMediaReference(
                path: importedURL.standardizedFileURL.path,
                displayName: importedURL.lastPathComponent,
                durationSeconds: mediaDurationSeconds,
                fileIdentifier: nil
            ),
            language: segments.first?.language ?? "und",
            selection: ProjectSelection(
                startSeconds: parsedSelectionStart,
                endSeconds: parsedSelectionEnd
            ),
            paragraphs: structure.paragraphs,
            sentences: structure.sentences,
            words: structure.words.isEmpty ? nil : structure.words,
            karaoke: karaoke
        )
    }

    func importProjectDocument(_ project: ProjectDocument, mediaURL: URL) async throws {
        importedURL = mediaURL
        mediaDurationSeconds = project.media.durationSeconds ?? 0
        selectionStart = Self.formatTimestamp(project.selection.startSeconds ?? 0)
        selectionEnd = Self.formatTimestamp(
            project.selection.endSeconds ?? project.media.durationSeconds ?? 0
        )
        segments = project.paragraphs.map { paragraph in
            TranscriptSegment(
                id: paragraph.id,
                startSeconds: paragraph.boundary.startSeconds ?? 0,
                endSeconds: paragraph.boundary.endSeconds ?? 0,
                text: paragraph.text,
                language: paragraph.language,
                timingState: paragraph.boundary.state
            )
        }
        words = (project.words ?? []).compactMap { word in
            guard let start = word.boundary.startSeconds, let end = word.boundary.endSeconds else { return nil }
            return WordTiming(
                id: word.id,
                startSeconds: start,
                endSeconds: end,
                text: word.text,
                timingState: word.boundary.state
            )
        }
        taskState = "工程已载入"
        progress = segments.isEmpty ? 0 : 1
        guard let store else { return }
        let stored = try await store.openDocument(
            url: mediaURL,
            durationSeconds: project.media.durationSeconds ?? 0
        )
        documentID = stored.id
        try await store.replaceStructure(
            documentID: stored.id,
            structure: TranscriptStructure(
                paragraphs: project.paragraphs,
                sentences: project.sentences,
                words: project.words ?? []
            )
        )
    }

    func applyTranscriptImport(_ payload: TranscriptImportPayload) async throws -> TranscriptStructure {
        guard let importedURL else { throw CocoaError(.fileNoSuchFile) }
        var structure = try await projectStructureSnapshot()

        if let paragraphs = payload.paragraphs {
            structure.paragraphs = paragraphs
            structure.sentences = payload.sentences ?? []
            structure.words = payload.words ?? []
        } else {
            if let sentences = payload.sentences { structure.sentences = sentences }
            if var importedWords = payload.words {
                for index in importedWords.indices {
                    let boundary = importedWords[index].boundary
                    guard let start = boundary.startSeconds, let end = boundary.endSeconds else { continue }
                    if importedWords[index].paragraphID == nil {
                        importedWords[index].paragraphID = structure.paragraphs.first(where: {
                            guard let paragraphStart = $0.boundary.startSeconds,
                                  let paragraphEnd = $0.boundary.endSeconds else { return false }
                            return start >= paragraphStart && end <= paragraphEnd
                        })?.id
                    }
                    if importedWords[index].sentenceID == nil {
                        importedWords[index].sentenceID = structure.sentences.first(where: {
                            guard let sentenceStart = $0.boundary.startSeconds,
                                  let sentenceEnd = $0.boundary.endSeconds else { return false }
                            return start >= sentenceStart && end <= sentenceEnd
                        })?.id
                    }
                }
                structure.words = importedWords
            }
        }

        segments = structure.paragraphs.map { paragraph in
            TranscriptSegment(
                id: paragraph.id,
                startSeconds: paragraph.boundary.startSeconds ?? 0,
                endSeconds: paragraph.boundary.endSeconds ?? 0,
                text: paragraph.text,
                language: paragraph.language,
                timingState: paragraph.boundary.state
            )
        }
        words = structure.words.compactMap { word in
            guard let start = word.boundary.startSeconds, let end = word.boundary.endSeconds else { return nil }
            return WordTiming(
                id: word.id,
                startSeconds: start,
                endSeconds: end,
                text: word.text,
                timingState: word.boundary.state
            )
        }
        if let selection = payload.selection {
            if let start = selection.startSeconds { selectionStart = Self.formatTimestamp(start) }
            if let end = selection.endSeconds { selectionEnd = Self.formatTimestamp(end) }
        }
        taskState = "已导入转录文件"
        progress = segments.isEmpty ? 0 : 1

        guard let store else {
            completeTranscriptImport(revisions: revisions)
            return structure
        }
        let targetDocumentID: String
        if let documentID {
            targetDocumentID = documentID
        } else {
            let stored = try await store.openDocument(
                url: importedURL,
                durationSeconds: mediaDurationSeconds
            )
            targetDocumentID = stored.id
            documentID = stored.id
        }
        try await store.replaceStructure(documentID: targetDocumentID, structure: structure)
        _ = try await store.createStructureRevision(
            documentID: targetDocumentID,
            reason: "导入转录文件"
        )
        let updatedRevisions = try await store.loadRevisions(documentID: targetDocumentID)
        completeTranscriptImport(revisions: updatedRevisions)
        return structure
    }

    func relinkCurrentDocument(to url: URL) async throws {
        guard let store, let documentID else { return }
        try await store.relinkDocument(
            documentID: documentID,
            to: url,
            durationSeconds: mediaDurationSeconds > 0 ? mediaDurationSeconds : nil
        )
        importedURL = url
    }

    private func persistStructuralEdit(reason: String) {
        scheduleAutosave()
        Task {
            guard let store, let documentID else { return }
            do {
                let structure = try await projectStructureSnapshot()
                try await store.replaceStructure(documentID: documentID, structure: structure)
                _ = try await store.createStructureRevision(documentID: documentID, reason: reason)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
