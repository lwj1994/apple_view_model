import DependencyScannerCore
import Foundation

// A cycle is a warning and always succeeds. Invocation/I/O failures are errors:
// silently skipping a requested scan would hide a broken build integration.
do {
    let invocation = try ScannerInvocation(arguments: Array(CommandLine.arguments.dropFirst()))
    let read = { path in ScannerSource(path: path, text: try String(contentsOfFile: path, encoding: .utf8)) }
    let sources = try invocation.sources.map(read)
    let configuration = try invocation.configurationPath.map {
        try JSONDecoder().decode(ViewModelLintConfiguration.self, from: Data(contentsOf: URL(fileURLWithPath: $0)))
    } ?? ViewModelLintConfiguration()
    let cycles: [DependencyCycle]
    let warnings: [ViewModelLintWarning]
    if invocation.fix {
        // Write each changed file, then report what still needs a person.
        let fixed = ViewModelLint.fix(sources, context: try invocation.context.map(read), configuration: configuration)
        for source in fixed.changed {
            // Writing to a symbolic link would replace it with a file.
            let file = URL(fileURLWithPath: source.path).resolvingSymlinksInPath()
            try source.text.write(to: file, atomically: true, encoding: .utf8)
            print("AppleViewModelLint: fixed \(source.path)")
        }
        cycles = fixed.report.cycles
        warnings = fixed.report.warnings
    } else if invocation.lint {
        let report = ViewModelLint.scan(sources, configuration: configuration)
        cycles = report.cycles
        warnings = report.warnings
    } else {
        cycles = DependencyScanner.scan(sources)
        warnings = []
    }
    for cycle in cycles {
        for diagnostic in cycle.diagnostics { print(diagnostic) }
    }
    for warning in warnings { print(warning.diagnostic) }
    if let path = invocation.output {
        let output = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        let usageSummary = invocation.lint ? " Usage warnings: \(warnings.count)." : ""
        try "// AppleViewModel dependency scan completed. Potential cycles: \(cycles.count).\(usageSummary)\n"
            .write(to: output, atomically: true, encoding: .utf8)
    }
} catch {
    FileHandle.standardError.write(Data("error: AppleViewModel dependency scanner: \(error)\n".utf8))
    exit(1)
}
