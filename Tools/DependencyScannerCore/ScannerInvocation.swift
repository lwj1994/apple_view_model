import Foundation

public struct ScannerInvocation {
    /// Build stamp path; optional only when fixing sources in place.
    public let output: String?
    public let sources: [String]
    /// Other sources of the package, which are neither reported nor rewritten.
    /// What they do can prevent a fix.
    public let context: [String]
    public let lint: Bool
    /// Rewrites sources with safe lint fixes instead of only reporting.
    public let fix: Bool
    public let configurationPath: String?

    public init(arguments: [String]) throws {
        var output: String?
        var sources: [String] = []
        var context: [String] = []
        var isContext = false
        var seen: Set<String> = []
        var lint = false
        var fix = false
        var configurationPath: String?
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--lint": lint = true
            case "--fix": fix = true
            case "--context": isContext = true
            case "--output", "--config":
                index += 1
                guard index < arguments.count, !arguments[index].hasPrefix("--") else { throw InvocationError.usage }
                if argument == "--output" { output = arguments[index] }
                else { configurationPath = arguments[index] }
            default:
                guard !argument.hasPrefix("--") else { throw InvocationError.usage }
                let file = URL(fileURLWithPath: argument)
                // A file can be in several targets, also through a symbolic link.
                guard seen.insert(file.resolvingSymlinksInPath().path).inserted else { break }
                if isContext { context.append(file.standardizedFileURL.path) }
                else { sources.append(file.standardizedFileURL.path) }
            }
            index += 1
        }
        guard output != nil || fix, configurationPath == nil || lint, !fix || lint, !isContext || fix else {
            throw InvocationError.usage
        }
        self.output = output
        self.sources = sources
        self.context = context
        self.lint = lint
        self.fix = fix
        self.configurationPath = configurationPath
    }
}

private enum InvocationError: Error, CustomStringConvertible {
    case usage
    var description: String {
        "usage: AppleViewModelDependencyScanner --output <stamp.swift> [--lint [--config <config.json>]] [source.swift ...]\n"
            + "       AppleViewModelDependencyScanner --lint --fix [--config <config.json>] [source.swift ...] [--context other.swift ...]"
    }
}
