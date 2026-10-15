import Foundation

enum TranscriptMergeDirection: Sendable {
    case previous
    case next
}

extension AppViewModel {
    func storedSentenceBoundaries() async -> [String: ProjectTextBoundary] {
        if !sentenceBoundaries.isEmpty { return sentenceBoundaries }
        guard let store, let documentID,
              let structure = try? await store.loadStructure(documentID: documentID) else { return [:] }
        let loaded = Dictionary(uniqueKeysWithValues: structure.sentences.map { ($0.id, $0.boundary) })
        sentenceBoundaries = loaded
        return loaded
    }

    func markSentenceTimingsStale(paragraphID: String) async {
        guard let store, let documentID,
              var structure = try? await store.loadStructure(documentID: documentID) else { return }
        for index in structure.sentences.indices where structure.sentences[index].paragraphID == paragraphID {
            structure.sentences[index].boundary.state = structure.sentences[index].boundary.startSeconds == nil
                ? .unresolved : .stale
            sentenceBoundaries[structure.sentences[index].id] = structure.sentences[index].boundary
        }
        try? await store.replaceStructure(documentID: documentID, structure: structure)
    }

    func updateParagraphTiming(id: String, startSeconds: Double, endSeconds: Double) {
        guard startSeconds >= 0, endSeconds >= startSeconds,
              let index = segments.firstIndex(where: { $0.id == id }) else {
            errorMessage = "结束时间必须不早于开始时间。"
            return
        }
        beginImmediateTranscriptEdit()
        hasUserEdits = true
        segments[index].startSeconds = startSeconds
        segments[index].endSeconds = endSeconds
        segments[index].timingState = .manual
        finishImmediateTranscriptEdit(actionName: "修改段落时间")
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
        beginImmediateTranscriptEdit()
        hasUserEdits = true
        let boundary = ProjectTextBoundary(
            startSeconds: startSeconds,
            endSeconds: endSeconds,
            state: .manual
        )
        sentenceBoundaries[sentenceID] = boundary
        finishImmediateTranscriptEdit(actionName: "修改句子时间")
        Task {
            guard let store, let documentID else { return }
            var structure = (try? await projectStructureSnapshot()) ?? TranscriptStructure(
                paragraphs: [], sentences: [], words: []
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
        beginImmediateTranscriptEdit()
        hasUserEdits = true
        words[index].startSeconds = startSeconds
        words[index].endSeconds = endSeconds
        words[index].timingState = .manual
        finishImmediateTranscriptEdit(actionName: "修改字词时间")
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
        beginImmediateTranscriptEdit()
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
            beginImmediateTranscriptEdit()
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
            beginImmediateTranscriptEdit()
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
        beginImmediateTranscriptEdit()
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

    func updateWordText(
        id: String,
        segmentID: String,
        sentenceRange: NSRange,
        sentenceWords: [WordTiming],
        text: String
    ) {
        guard let wordIndex = words.firstIndex(where: { $0.id == id }),
              words[wordIndex].text != text else { return }
        beginTranscriptTextEditing()
        if let range = textRange(
            forWordID: id,
            segmentID: segmentID,
            sentenceRange: sentenceRange,
            sentenceWords: sentenceWords
        ) {
            replaceSegmentText(segmentID: segmentID, range: range, replacement: text)
        }
        words[wordIndex].text = text
        words[wordIndex].timingState = .manual
        persistStructuralEdit(reason: "修改字词正文")
    }

    func deleteWord(
        id: String,
        segmentID: String,
        sentenceRange: NSRange,
        sentenceWords: [WordTiming]
    ) {
        guard let wordIndex = words.firstIndex(where: { $0.id == id }) else { return }
        beginImmediateTranscriptEdit()
        if let range = textRange(
            forWordID: id,
            segmentID: segmentID,
            sentenceRange: sentenceRange,
            sentenceWords: sentenceWords
        ) {
            replaceSegmentText(segmentID: segmentID, range: range, replacement: "")
        }
        words.remove(at: wordIndex)
        persistStructuralEdit(reason: "删除字词")
    }

    @discardableResult
    func mergeWord(
        id: String,
        direction: TranscriptMergeDirection,
        segmentID: String,
        sentenceRange: NSRange,
        sentenceWords: [WordTiming]
    ) -> String? {
        guard let localIndex = sentenceWords.firstIndex(where: { $0.id == id }) else { return nil }
        let neighborIndex: Int
        switch direction {
        case .previous:
            guard localIndex > 0 else { return nil }
            neighborIndex = localIndex - 1
        case .next:
            guard localIndex + 1 < sentenceWords.count else { return nil }
            neighborIndex = localIndex + 1
        }
        let firstLocalIndex = min(localIndex, neighborIndex)
        let secondLocalIndex = max(localIndex, neighborIndex)
        let first = sentenceWords[firstLocalIndex]
        let second = sentenceWords[secondLocalIndex]
        guard let firstRange = textRange(
            forWordID: first.id,
            segmentID: segmentID,
            sentenceRange: sentenceRange,
            sentenceWords: sentenceWords
        ), let secondRange = textRange(
            forWordID: second.id,
            segmentID: segmentID,
            sentenceRange: sentenceRange,
            sentenceWords: sentenceWords
        ) else { return nil }
        let replacement = first.text + separator(between: first.text, and: second.text) + second.text
        let combinedRange = NSRange(
            location: firstRange.location,
            length: NSMaxRange(secondRange) - firstRange.location
        )
        beginImmediateTranscriptEdit()
        replaceSegmentText(segmentID: segmentID, range: combinedRange, replacement: replacement)
        guard let keptIndex = words.firstIndex(where: { $0.id == first.id }),
              let removedIndex = words.firstIndex(where: { $0.id == second.id }) else { return nil }
        words[keptIndex].text = replacement
        words[keptIndex].startSeconds = min(first.startSeconds, second.startSeconds)
        words[keptIndex].endSeconds = max(first.endSeconds, second.endSeconds)
        words[keptIndex].timingState = .manual
        words.remove(at: removedIndex)
        persistStructuralEdit(reason: direction == .previous ? "向前合并字词" : "向后合并字词")
        return first.id
    }

    @discardableResult
    func insertWordAfter(
        id: String,
        segmentID: String,
        sentenceRange: NSRange,
        sentenceWords: [WordTiming]
    ) -> String? {
        guard let wordIndex = words.firstIndex(where: { $0.id == id }),
              let range = textRange(
                forWordID: id,
                segmentID: segmentID,
                sentenceRange: sentenceRange,
                sentenceWords: sentenceWords
              ) else { return nil }
        beginImmediateTranscriptEdit()
        let newID = UUID().uuidString
        let text = "新字词"
        let prefix = separator(between: words[wordIndex].text, and: text)
        replaceSegmentText(
            segmentID: segmentID,
            range: NSRange(location: NSMaxRange(range), length: 0),
            replacement: prefix + text
        )
        words.insert(
            WordTiming(
                id: newID,
                startSeconds: words[wordIndex].endSeconds,
                endSeconds: words[wordIndex].endSeconds,
                text: text,
                timingState: .unresolved
            ),
            at: wordIndex + 1
        )
        persistStructuralEdit(reason: "向后插入字词")
        return newID
    }

    func deleteSentence(_ sentence: SentenceProjection) {
        beginImmediateTranscriptEdit()
        replaceSegmentText(segmentID: sentence.segmentID, range: sentence.textRange, replacement: "")
        let wordIDs = Set(sentence.words.map(\.id))
        words.removeAll { wordIDs.contains($0.id) }
        persistStructuralEdit(reason: "删除句子")
    }

    @discardableResult
    func mergeSentence(
        id: String,
        direction: TranscriptMergeDirection,
        projections: [SentenceProjection]
    ) -> String? {
        guard let index = projections.firstIndex(where: { $0.id == id }) else { return nil }
        let neighborIndex: Int
        switch direction {
        case .previous:
            guard index > 0 else { return nil }
            neighborIndex = index - 1
        case .next:
            guard index + 1 < projections.count else { return nil }
            neighborIndex = index + 1
        }
        let first = projections[min(index, neighborIndex)]
        let second = projections[max(index, neighborIndex)]
        guard first.segmentID == second.segmentID else {
            return mergeSegment(
                id: direction == .previous ? second.segmentID : first.segmentID,
                direction: direction
            )
        }
        beginImmediateTranscriptEdit()
        let combinedRange = NSRange(
            location: first.textRange.location,
            length: NSMaxRange(second.textRange) - first.textRange.location
        )
        let firstText = first.text.trimmingCharacters(in: CharacterSet(charactersIn: "。！？.!?；;：:\n\r "))
        let replacement = firstText + separator(between: firstText, and: second.text) + second.text
        replaceSegmentText(segmentID: first.segmentID, range: combinedRange, replacement: replacement)
        persistStructuralEdit(reason: direction == .previous ? "向前合并句子" : "向后合并句子")
        return first.id
    }

    @discardableResult
    func insertSentenceAfter(_ sentence: SentenceProjection) -> String? {
        beginImmediateTranscriptEdit()
        let insertion = "\n新句子。"
        replaceSegmentText(
            segmentID: sentence.segmentID,
            range: NSRange(location: NSMaxRange(sentence.textRange), length: 0),
            replacement: insertion
        )
        persistStructuralEdit(reason: "向后插入句子")
        return "\(sentence.segmentID):\(NSMaxRange(sentence.textRange) + 1)"
    }

    private func textRange(
        forWordID id: String,
        segmentID: String,
        sentenceRange: NSRange,
        sentenceWords: [WordTiming]
    ) -> NSRange? {
        guard let segment = segments.first(where: { $0.id == segmentID }) else { return nil }
        let source = segment.text as NSString
        guard NSMaxRange(sentenceRange) <= source.length else { return nil }
        let sentenceText = source.substring(with: sentenceRange) as NSString
        var cursor = 0
        for word in sentenceWords {
            let remaining = NSRange(location: cursor, length: max(0, sentenceText.length - cursor))
            let localRange = sentenceText.range(of: word.text, options: [], range: remaining)
            guard localRange.location != NSNotFound else { continue }
            if word.id == id {
                return NSRange(
                    location: sentenceRange.location + localRange.location,
                    length: localRange.length
                )
            }
            cursor = NSMaxRange(localRange)
        }
        return nil
    }

    private func replaceSegmentText(segmentID: String, range: NSRange, replacement: String) {
        guard let segmentIndex = segments.firstIndex(where: { $0.id == segmentID }) else { return }
        let source = segments[segmentIndex].text as NSString
        guard range.location >= 0, NSMaxRange(range) <= source.length else { return }
        segments[segmentIndex].text = source.replacingCharacters(in: range, with: replacement)
    }

    private func separator(between left: String, and right: String) -> String {
        let latin = CharacterSet.alphanumerics
        let leftIsLatin = left.unicodeScalars.last.map(latin.contains) ?? false
        let rightIsLatin = right.unicodeScalars.first.map(latin.contains) ?? false
        return leftIsLatin && rightIsLatin ? " " : ""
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
            if let explicit = sentenceBoundaries[projection.id] {
                automaticBoundary = explicit
            } else if let start = projection.startSeconds, let end = projection.endSeconds {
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
        let token = mediaImportToken
        let audioStreamIndex = selectedAudioStreamIndex
        await saveWorkingCopy()
        guard mediaImportToken == token else { throw CancellationError() }
        let structure = try await projectStructureSnapshot()
        guard mediaImportToken == token, selectedAudioStreamIndex == audioStreamIndex else { throw CancellationError() }
        return ProjectDocument(
            id: documentID ?? UUID().uuidString,
            media: ProjectMediaReference(
                path: importedURL.standardizedFileURL.path,
                displayName: importedURL.lastPathComponent,
                durationSeconds: mediaDurationSeconds,
                fileIdentifier: nil,
                audioStreamIndex: audioStreamIndex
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
        let requestID = beginProjectImportRequest()
        try await validateProjectMedia(mediaURL, audioStreamIndex: project.media.audioStreamIndex)
        guard isCurrentProjectImportRequest(requestID) else { throw CancellationError() }
        let mediaImport = importFile(mediaURL, audioStreamIndex: project.media.audioStreamIndex, projectImportRequestID: requestID)
        await mediaImport.value
        guard isCurrentProjectImportRequest(requestID), !mediaImport.isCancelled,
              importedURL == mediaURL, mediaProbeReady else {
            throw CocoaError(.fileReadUnknown)
        }
        if let requestedIndex = project.media.audioStreamIndex,
           selectedAudioStreamIndex != requestedIndex {
            throw PlaybackAssetError.invalidAudioSelection
        }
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
        sentenceBoundaries = Dictionary(
            uniqueKeysWithValues: project.sentences.map { ($0.id, $0.boundary) }
        )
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
        guard let targetDocumentID = documentID else { throw CocoaError(.fileReadUnknown) }
        try await store.replaceStructure(
            documentID: targetDocumentID,
            structure: TranscriptStructure(
                paragraphs: project.paragraphs,
                sentences: project.sentences,
                words: project.words ?? []
            )
        )
        guard isCurrentProjectImportRequest(requestID), documentID == targetDocumentID else {
            throw CancellationError()
        }
    }

    func applyTranscriptImport(_ payload: TranscriptImportPayload) async throws -> TranscriptStructure {
        clearTranscriptionModelReference()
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
        sentenceBoundaries = Dictionary(
            uniqueKeysWithValues: structure.sentences.map { ($0.id, $0.boundary) }
        )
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
        hasUserEdits = true
        finishImmediateTranscriptEdit(actionName: reason)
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
