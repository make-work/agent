import Foundation

package enum AgentTranscriptPolicyPipeline {
    package struct Result {
        package let transcript: AgentTranscript
        package let projection: AgentTranscriptProjection
        package let visibleToolResultRowIDs: Set<UUID>
        package let sanitizedActivityCount: Int
        package let retainedFullDetailBytes: Int

        package init(
            transcript: AgentTranscript,
            projection: AgentTranscriptProjection,
            visibleToolResultRowIDs: Set<UUID>,
            sanitizedActivityCount: Int,
            retainedFullDetailBytes: Int
        ) {
            self.transcript = transcript
            self.projection = projection
            self.visibleToolResultRowIDs = visibleToolResultRowIDs
            self.sanitizedActivityCount = sanitizedActivityCount
            self.retainedFullDetailBytes = retainedFullDetailBytes
        }
    }

    /// Storage needs the sanitized transcript and its saved summaries. Only presentation needs rows and anchors.
    package static func persistedTranscript(
        from transcript: AgentTranscript, cache: AgentToolResultPersistencePolicy.StorageCache? = nil
    ) -> AgentSanitizedTranscriptMetrics {
        let compacted = AgentTranscriptCompactor.compact(transcript)
        let sanitized = cache?.sanitize(compacted) ?? AgentToolResultPersistencePolicy.sanitizeTranscriptForPersistenceWithMetrics(
            AgentTranscriptHistoricalTruncationPolicy.truncatedTranscript(compacted)
        )
        return .init(
            transcript: AgentTranscriptProjectionBuilder.refreshCompletedFullTurnGroupedHistoryCaches(in: sanitized.transcript),
            sanitizedActivityCount: sanitized.sanitizedActivityCount,
            reusedTurnCount: sanitized.reusedTurnCount
        )
    }

    package static func handoffTranscript(
        from transcript: AgentTranscript,
        upToRowID: UUID?
    ) -> Result {
        let exportTurns = AgentTranscriptIO.turnsForExport(from: transcript, upToRowID: upToRowID)
        let truncatedTurns = AgentTranscriptHistoricalTruncationPolicy.truncatedExportSlice(exportTurns)
        let exportTranscript = AgentTranscript(
            version: transcript.version,
            turns: truncatedTurns,
            nextSequenceIndex: transcript.nextSequenceIndex,
            compactionFrontier: nil
        )
        return runtimeTranscript(exportTranscript)
    }

    package static func runtimeTranscript(_ transcript: AgentTranscript) -> Result {
        var visibleToolResultRowIDs = AgentTranscriptProjectionBuilder.visibleToolResultRowIDs(
            in: AgentTranscriptProjectionBuilder.build(from: transcript)
        )
        var finalMetrics = AgentToolResultPersistencePolicy.sanitizeTranscriptWithMetrics(
            transcript,
            preservedVisibleToolResultRowIDs: visibleToolResultRowIDs,
            purpose: .runtimePresentation
        )
        finalMetrics = .init(
            transcript: AgentTranscriptProjectionBuilder.refreshCompletedFullTurnGroupedHistoryCaches(in: finalMetrics.transcript),
            sanitizedActivityCount: finalMetrics.sanitizedActivityCount,
            reusedTurnCount: finalMetrics.reusedTurnCount
        )
        var finalProjection = AgentTranscriptProjectionBuilder.build(from: finalMetrics.transcript)

        for _ in 0 ..< 3 {
            let stabilizedVisibleToolResultRowIDs = AgentTranscriptProjectionBuilder.visibleToolResultRowIDs(
                in: finalProjection
            )
            guard stabilizedVisibleToolResultRowIDs != visibleToolResultRowIDs else {
                visibleToolResultRowIDs = stabilizedVisibleToolResultRowIDs
                break
            }
            visibleToolResultRowIDs = stabilizedVisibleToolResultRowIDs
            finalMetrics = AgentToolResultPersistencePolicy.sanitizeTranscriptWithMetrics(
                transcript,
                preservedVisibleToolResultRowIDs: visibleToolResultRowIDs,
                purpose: .runtimePresentation
            )
            finalMetrics = .init(
                transcript: AgentTranscriptProjectionBuilder.refreshCompletedFullTurnGroupedHistoryCaches(in: finalMetrics.transcript),
                sanitizedActivityCount: finalMetrics.sanitizedActivityCount,
                reusedTurnCount: finalMetrics.reusedTurnCount
            )
            finalProjection = AgentTranscriptProjectionBuilder.build(from: finalMetrics.transcript)
        }

        return Result(
            transcript: finalMetrics.transcript,
            projection: finalProjection,
            visibleToolResultRowIDs: visibleToolResultRowIDs,
            sanitizedActivityCount: finalMetrics.sanitizedActivityCount,
            retainedFullDetailBytes: AgentTranscriptCompactor.retainedFullDetailBytes(for: finalMetrics.transcript)
        )
    }
}
