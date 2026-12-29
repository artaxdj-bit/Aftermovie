import Foundation

/// What the Developer window shows and «Copy diagnostics» copies, built from the last Generate run: the stage times the
/// pipeline recorded (`GenerateWorkflowRecorder`), the errors and warnings of the run, and the raw Gemma answers.
nonisolated enum DeveloperDiagnostics {
    struct Timing: Sendable, Equatable {
        let name: String
        let seconds: Double?
        var text: String { "\(name): \(seconds.map { String(format: "%.2f s", $0) } ?? "N/A")" }
    }

    private static func stage(_ run: MontageRunDiagnostic, _ name: String) -> GenerateWorkflowSnapshot.Stage? {
        run.workflow?.stages.last { $0.name == name && $0.seconds != nil }
    }

    /// Model load, the Gemma calls, plan building (from the end of Gemma's last answer to the validated plan), the
    /// Renderer, the rest and the total. Missing observations are N/A. The Renderer writes the frames and the audio in
    /// one pass, so its frame loop, audio and file write are one measurement.
    static func timings(_ run: MontageRunDiagnostic) -> [Timing] {
        func end(_ stage: GenerateWorkflowSnapshot.Stage?) -> Double? { stage.flatMap { s in s.seconds.map { s.offset + $0 } } }
        let decision = stage(run, "Gemma: Creative direction")
        // Only a film that came out too short asks for more materials.
        let more = stage(run, "Gemma: More materials")
        let plan: Double? = if let a = end(more ?? decision), let b = end(stage(run, "Renderer preflight / Validator")) { b - a } else { nil }
        let parts: [Timing] = [
            .init(name: "Model load", seconds: stage(run, "Gemma model load / resident model admission")?.seconds ?? run.directorRun?.modelLoadSeconds),
            // Runs stored before the concept call decided TEMPO / TRACK / DURATION name it "Concept acknowledgement".
            .init(name: "Gemma call 1 (concept)", seconds: (stage(run, "Gemma: Concept") ?? stage(run, "Gemma: Concept acknowledgement"))?.seconds),
            .init(name: "Gemma call 2 (index and decision)", seconds: decision?.seconds),
        ] + (more.map { [.init(name: "Gemma call 3 (more materials)", seconds: $0.seconds)] } ?? []) + [
            .init(name: "Plan building", seconds: plan),
            .init(name: "Render preparation (sources, music)", seconds: stage(run, "Renderer preparation")?.seconds),
            .init(name: "Render: frames, audio, file write", seconds: stage(run, "Renderer rendering / MP4 export")?.seconds),
        ]
        let total = run.elapsedSeconds ?? stage(run, "Generate total")?.seconds
        var result = parts
        if let total {
            result.append(.init(name: "Other (preparation, index, saving)", seconds: max(0, total - parts.compactMap(\.seconds).reduce(0, +))))
        }
        result.append(.init(name: "Total", seconds: total))
        return result
    }

    /// Errors and warnings of the run, nothing else; empty when there are none.
    static func problems(_ run: MontageRunDiagnostic) -> [String] {
        var lines: [String] = []
        var seen = Set<String>()
        func add(_ line: String) { if seen.insert(line).inserted { lines.append(line) } }
        for stage in run.workflow?.stages ?? [] {
            if let error = stage.error, stage.status == "failed" { add("ERROR — \(stage.name): \(error)") }
        }
        for call in run.directorRun?.calls ?? [] {
            if let reason = call.failureReason { add("ERROR — Gemma \(call.phase): \(reason)") }
        }
        if let error = run.render?.error { add("ERROR — Renderer: \(error)") }
        if let error = run.error, !lines.contains(where: { $0.hasSuffix(error) }) { add("ERROR — Generate: \(error)") }
        if run.status == "cancelled" { add("WARNING — Generate was cancelled") }
        if let warning = run.persistenceWarning { add("WARNING — saving the run: \(warning)") }
        if let issues = run.validation?.issues, !issues.isEmpty { add("WARNING — validator: " + issues.map(\.rawValue).joined(separator: ", ")) }
        for event in run.directorRun?.events ?? [] {
            for issue in event.issues ?? [] { add("WARNING — \(event.phase): \(issue)") }
        }
        for stage in run.workflow?.stages ?? [] where stage.name == "Gemma parse: skipped lines" {
            add("WARNING — Gemma answer: lines skipped\n\(stage.detail ?? "")")
        }
        return lines
    }

    /// App version and build number: the commit is not embedded in the build.
    static var build: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let number = info?["CFBundleVersion"] as? String ?? "?"
        return "Aftermovie \(version) (\(number)); commit not embedded"
    }

    /// The text «Copy diagnostics» puts on the pasteboard.
    static func copyText(run: MontageRunDiagnostic, index: String?, build: String = DeveloperDiagnostics.build) -> String {
        let date = ISO8601DateFormatter()
        let problems = problems(run)
        var sections = [
            "AFTERMOVIE DIAGNOSTICS\nBuild: \(build)\nRun: \(run.runID.uuidString) · started \(date.string(from: run.startedAt)) · status \(run.status)",
            "USER REQUEST\n\(run.prompt)",
            "GEMMA DECISION\n" + (GemmaDecisionSummary.make(run)?.summary ?? "N/A"),
            "MEDIA INDEX\n" + (index ?? "N/A"),
            "STAGE TIMING\n" + timings(run).map(\.text).joined(separator: "\n"),
            "ERRORS AND WARNINGS\n" + (problems.isEmpty ? "None" : problems.joined(separator: "\n")),
        ]
        for (number, call) in (run.directorRun?.calls ?? []).prefix(2).enumerated() {
            sections.append("GEMMA RESPONSE \(number + 1) — \(call.phase)\n\(call.response ?? "N/A")")
        }
        return sections.joined(separator: "\n\n")
    }
}
