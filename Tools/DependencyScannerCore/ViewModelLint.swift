import Foundation
import SwiftSyntax

public enum ViewModelLintRule: String, CaseIterable, Codable, Hashable {
    case dependencyCycle = "dependency-cycle"
    case cachedViewModel = "cached-view-model"
    case aliveForeverKey = "alive-forever-key"
    case unmanagedConstruction = "unmanaged-construction"
}

public struct ViewModelLintConfiguration: Decodable {
    public let disabledRules: Set<ViewModelLintRule>

    public init(disabledRules: Set<ViewModelLintRule> = []) {
        self.disabledRules = disabledRules
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let names = try container.decodeIfPresent(Set<String>.self, forKey: .disabledRules) ?? []
        disabledRules = try Set(names.filter { $0 != "parameterized-spec-key" }.map { name in
            guard let rule = ViewModelLintRule(rawValue: name) else {
                throw DecodingError.dataCorruptedError(forKey: .disabledRules, in: container,
                    debugDescription: "Unknown lint rule: \(name)")
            }
            return rule
        })
    }

    private enum CodingKeys: String, CodingKey { case disabledRules }
}

/// A single text replacement, in UTF-8 offsets of the scanned source.
struct ViewModelLintEdit: Equatable {
    let offset: Int
    let length: Int
    let replacement: String
}

public struct ViewModelLintWarning: Equatable {
    public let rule: ViewModelLintRule
    public let location: DependencyLocation
    public let message: String
    /// An edit that keeps the behavior. Only `ViewModelLint.fix` looks for one.
    let fix: ViewModelLintEdit?

    public var diagnostic: String {
        "\(location.diagnosticPrefix): warning: AppleViewModel [\(rule.rawValue)]: \(message)"
    }
}

public struct ViewModelLintReport {
    public let cycles: [DependencyCycle]
    public let warnings: [ViewModelLintWarning]
}

public enum ViewModelLint {
    public static func scan(
        _ sources: [ScannerSource],
        configuration: ViewModelLintConfiguration = .init()
    ) -> ViewModelLintReport {
        scan(parsed(sources), others: nil, configuration)
    }

    /// Applies every safe fix. Returns the sources that changed and what is left to
    /// report. `context` has the other sources of the package, which stay as they
    /// are. What they do can prevent a fix.
    public static func fix(
        _ sources: [ScannerSource],
        context: [ScannerSource] = [],
        configuration: ViewModelLintConfiguration = .init()
    ) -> (changed: [ScannerSource], report: ViewModelLintReport) {
        var files = parsed(sources)
        let others = context.map(ParsedFile.init)
        var changed: Set<String> = []
        var report = scan(files, others: others, configuration)
        // Each fix removes the warning it belongs to, so this ends.
        while report.warnings.contains(where: { $0.fix != nil }) {
            let fixes = Dictionary(grouping: report.warnings, by: \.location.path).mapValues { $0.compactMap(\.fix) }
            files = files.map { file in
                guard let edits = fixes[file.path], !edits.isEmpty else { return file }
                changed.insert(file.path)
                return ParsedFile(applying(edits, to: file.source))
            }
            report = scan(files, others: others, configuration)
        }
        return (files.filter { changed.contains($0.path) }.map(\.source), report)
    }

    private static func parsed(_ sources: [ScannerSource]) -> [ParsedFile] {
        sources.sorted { $0.path < $1.path }.map(ParsedFile.init)
    }

    /// `others` are the files of other targets, or nil if there is no need for fixes.
    private static func scan(
        _ files: [ParsedFile], others: [ParsedFile]?, _ configuration: ViewModelLintConfiguration
    ) -> ViewModelLintReport {
        let index = DeclarationIndex(files: files)
        // Warnings are the same as in a build, which only sees the target.
        let package = others.map { others in
            PackageContext(files: files + others, index: others.isEmpty ? index : DeclarationIndex(files: files, others: others))
        }
        let cycles = configuration.disabledRules.contains(.dependencyCycle)
            ? [] : DependencyScanner.scan(files: files, index: index)
        let warnings = files.flatMap { file in
            let visitor = UsageVisitor(file: file, index: index, configuration: configuration, package: package)
            visitor.walk(file.tree)
            return visitor.warnings
        }
        return ViewModelLintReport(cycles: cycles, warnings: warnings)
    }

    /// Overlapping edits keep the one that starts last. The next round finds the rest.
    private static func applying(_ edits: [ViewModelLintEdit], to source: ScannerSource) -> ScannerSource {
        var bytes = Array(source.text.utf8)
        var limit = Int.max
        for edit in edits.sorted(by: { $0.offset > $1.offset }) where edit.offset + edit.length <= limit {
            bytes.replaceSubrange(edit.offset..<(edit.offset + edit.length), with: Array(edit.replacement.utf8))
            limit = edit.offset
        }
        return ScannerSource(path: source.path, text: String(decoding: bytes, as: UTF8.self))
    }
}

final class UsageVisitor: SyntaxVisitor {
    let file: ParsedFile
    let index: DeclarationIndex
    let configuration: ViewModelLintConfiguration
    /// Only there to find fixes.
    let package: PackageContext?
    var warnings: [ViewModelLintWarning] = []

    init(file: ParsedFile, index: DeclarationIndex, configuration: ViewModelLintConfiguration, package: PackageContext? = nil) {
        self.file = file
        self.index = index
        self.configuration = configuration
        self.package = package
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
        isLocal(node) ? .skipChildren : .visitChildren
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if specName(node) != nil {
            checkSpec(node)
        } else {
            if let type = constructedViewModel(node), !isManagedBuilder(node) {
                warn(.unmanagedConstruction, at: node,
                     "Direct construction of \(type.name) outside a recognized spec builder or ViewModelFactory.build/buildThrowing; resolve a stable spec through a binding instead.")
            }
            if isResolution(node), let property = storedDestination(node) {
                warn(.cachedViewModel, at: node,
                     "Resolved ViewModel stored in '\(property)' can remain stale after recycle; use a computed property that calls watch/read(spec).",
                     fix: cachedFix(node))
            }
        }
        return .visitChildren
    }

    private func warn(_ rule: ViewModelLintRule, at node: some SyntaxProtocol, _ message: String,
                      fix: ViewModelLintEdit? = nil) {
        guard !configuration.disabledRules.contains(rule) else { return }
        warnings.append(ViewModelLintWarning(rule: rule, location: file.location(node), message: message, fix: fix))
    }

    private func checkSpec(_ node: FunctionCallExprSyntax) {
        let key = argument("key", of: node)
        let missingKey = key == nil || key.flatMap(literalResult)?.is(NilLiteralExprSyntax.self) == true
        if missingKey, argument("aliveForever", of: node).flatMap(literalResult)?.as(BooleanLiteralExprSyntax.self)?.literal.text == "true" {
            warn(.aliveForeverKey, at: node,
                 "aliveForever is true without an explicit non-nil key; managed resolution requires a key.",
                 fix: keyFix(node))
        }
    }

    func specName(_ call: FunctionCallExprSyntax) -> String? {
        guard let name = constructorName(call), isSpec(name) else { return nil }
        // A locally declared type with the same name is not the framework spec.
        guard index.resolveType(name, scope: scope(of: call), file: file.path) == nil else { return nil }
        return name
    }

    private func constructorName(_ call: FunctionCallExprSyntax) -> String? {
        if let member = call.calledExpression.as(MemberAccessExprSyntax.self), member.declName.baseName.text == "init" {
            if let base = member.base {
                guard let name = expressionName(base), name != "self", name != "super" else { return nil }
                return name
            }
            // Contextual .init is supported for a directly annotated declaration.
            if let initializer = call.parent?.as(InitializerClauseSyntax.self),
               let binding = initializer.parent?.as(PatternBindingSyntax.self) {
                return binding.typeAnnotation.flatMap { nominalTypeName($0.type) }
            }
            return nil
        }
        return expressionName(call.calledExpression)
    }

    /// Whether `call` makes a spec or a factory, which builds what a closure of it returns.
    private func takesBuilder(_ call: FunctionCallExprSyntax) -> Bool {
        let place = scope(of: call)
        if let name = constructorName(call), index.isFactoryName(name, scope: place, file: file.path) { return true }
        let member = call.calledExpression.as(MemberAccessExprSyntax.self)
        guard member?.declName.baseName.text == "init" else {
            let function = member?.declName ?? call.calledExpression.as(DeclReferenceExprSyntax.self)
            return function.map { index.makesFactory($0.baseName.text) } == true
        }
        // `self.init` and `super.init` make the type around them. What another
        // contextual `.init` makes is unknown here, and can be a spec.
        return constructorName(call) == nil
            && (member?.base == nil || index.isFactoryName(place, scope: "", file: file.path))
    }

    /// Whether `closure` builds the ViewModel of a spec or a factory. Only the
    /// builder is exempt, never a key or tag closure.
    private func isBuilder(_ closure: ClosureExprSyntax) -> Bool {
        let value = outcome(of: closure)
        let call: Syntax?
        let label: String?
        if let declaration = value.parent?.as(InitializerClauseSyntax.self)?.parent {
            return isDefaultBuilder(declaration)
        } else if let argument = value.parent?.as(LabeledExprSyntax.self) {
            (call, label) = (argument.parent?.parent, argument.label?.text)
        } else if let argument = value.parent?.as(MultipleTrailingClosureElementSyntax.self) {
            (call, label) = (argument.parent?.parent, argument.label.text)
        } else {
            (call, label) = (value.parent, nil)
        }
        guard let call = call?.as(FunctionCallExprSyntax.self), takesBuilder(call) else { return false }
        // Next to an explicit builder, a trailing closure belongs to another parameter.
        if label == nil, call.arguments.contains(where: { ["builder", "throwingBuilder"].contains($0.label?.text) }) {
            return false
        }
        return label.map(options.contains) != true
    }

    /// Whether `declaration` is the property of a factory, or a parameter of what
    /// makes a spec or a factory. Its default value is a builder then.
    private func isDefaultBuilder(_ declaration: Syntax) -> Bool {
        let name = declaration.as(FunctionParameterSyntax.self)?.firstName
            ?? declaration.as(PatternBindingSyntax.self)?.pattern.as(IdentifierPatternSyntax.self)?.identifier
        guard let name, !options.contains(name.text), !isLocal(declaration) else { return false }
        let place = scope(of: declaration)
        // The list, its parentheses and the signature are in between.
        if let function = declaration.parent?.parent?.parent?.parent?.as(FunctionDeclSyntax.self) {
            let result = function.signature.returnClause.flatMap { nominalTypeName($0.type) }
            return result.map { index.isFactoryName($0, scope: place, file: file.path) } == true
        }
        return index.isFactoryName(place, scope: "", file: file.path)
    }

    private func constructedViewModel(_ call: FunctionCallExprSyntax) -> TypeDeclaration? {
        guard let name = constructorName(call) else { return nil }
        if !name.contains("."), localValue(named: name, at: call) != nil { return nil }
        guard let type = index.resolveType(name, scope: scope(of: call), file: file.path),
              index.viewModels.contains(type.id) else { return nil }
        return type
    }

    private func isManagedBuilder(_ call: FunctionCallExprSyntax) -> Bool {
        var ancestor = call.parent
        while let node = ancestor {
            if let closure = node.as(ClosureExprSyntax.self), isBuilder(closure) { return true }
            if let function = node.as(FunctionDeclSyntax.self),
               !isLocal(function),
               ["build", "buildThrowing"].contains(function.name.text),
               function.signature.parameterClause.parameters.isEmpty,
               !function.modifiers.contains(where: { ["static", "class"].contains($0.name.text) }) {
                if index.isFactoryName(scope(of: function), scope: "", file: file.path) { return true }
                // Conformance can also be declared on an extension in this target.
                var parent = function.parent
                while let context = parent {
                    if let ext = context.as(ExtensionDeclSyntax.self) {
                        return ext.inheritanceClause?.inheritedTypes.contains {
                            ["ViewModelFactory", "AppleViewModel.ViewModelFactory"].contains(typeName($0.type))
                        } == true
                    }
                    if scopeName(context) != nil { break }
                    parent = context.parent
                }
            }
            // Do not exempt a nested type's methods merely because its declaration
            // happens to be inside a builder closure.
            if scopeName(node) != nil { return false }
            ancestor = node.parent
        }
        return false
    }

    func isResolution(_ call: FunctionCallExprSyntax) -> Bool {
        guard let member = call.calledExpression.as(MemberAccessExprSyntax.self),
              resolutions.contains(member.declName.baseName.text),
              let receiver = member.base.flatMap(expressionName) else { return false }
        if ["ViewModel", "AppleViewModel.ViewModel"].contains(receiver) {
            return index.resolveType(receiver, scope: scope(of: call), file: file.path) == nil
        }
        if !receiver.contains("."), let local = localValue(named: receiver, at: call) {
            return isBinding(type: local.type, initializer: local.initializer)
        }
        if ["viewModelBinding", "self.viewModelBinding"].contains(receiver) { return true }
        guard let value = index.resolveValue(receiver, scope: scope(of: call), file: file.path) else { return false }
        return isBinding(type: value.type, initializer: value.initializer)
    }

    /// The property that keeps the ViewModel of `call`. Local temporaries,
    /// computed getters, closures and transformed results such as
    /// `title(read(spec))` do not store it.
    private func storedDestination(_ call: FunctionCallExprSyntax) -> String? {
        let value = outcome(of: call)
        if let binding = value.parent?.as(InitializerClauseSyntax.self)?.parent?.as(PatternBindingSyntax.self) {
            // `lazy var setUp: Void = { … }()` only runs the closure once.
            let type = binding.typeAnnotation?.type.trimmedDescription
            guard !isLocal(binding), !["Void", "()"].contains(type) else { return nil }
            return binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text
        }
        guard let name = assignee(of: value).flatMap(expressionName),
              name.contains(".") || !isLocalName(name, at: call),
              index.resolveValue(name, scope: scope(of: call), file: file.path)?.isStored == true else { return nil }
        return name
    }
}

/// Parameters of a spec that do not build its ViewModel.
private let options: Set<String> = ["key", "tag", "aliveForever"]

/// Methods of a binding that return one ViewModel. A cached lookup cannot create
/// it, but the result is as stale after `recycle` as any other.
private let resolutions: Set<String> = [
    "read", "readThrowing", "readCached", "maybeReadCached", "maybeReadCachedThrowing",
    "watch", "watchThrowing", "watchCached", "maybeWatchCached", "maybeWatchCachedThrowing"
]

func isStoredProperty(_ binding: PatternBindingSyntax) -> Bool {
    guard let block = binding.accessorBlock else { return true }
    guard case .accessors(let accessors) = block.accessors else { return false }
    return accessors.allSatisfy { ["willSet", "didSet"].contains($0.accessorSpecifier.text) }
}

/// An argument of a spec, which can be one of several trailing closures.
func argument(_ label: String, of call: FunctionCallExprSyntax) -> ExprSyntax? {
    call.arguments.first { $0.label?.text == label }?.expression
        ?? call.additionalTrailingClosures.first { $0.label.text == label }.map { ExprSyntax($0.closure) }
}

private func literalResult(_ expression: ExprSyntax) -> ExprSyntax? {
    guard let closure = expression.as(ClosureExprSyntax.self) else { return expression }
    return onlyExpression(closure.statements)
}

private func isBinding(type: TypeSyntax?, initializer: ExprSyntax?) -> Bool {
    let name = type.flatMap(nominalTypeName)
        ?? initializer?.as(FunctionCallExprSyntax.self).flatMap { expressionName($0.calledExpression) }
    return ["ViewModelBinding", "HostedViewModelBinding", "AppleViewModel.ViewModelBinding", "AppleViewModel.HostedViewModelBinding"]
        .contains(name)
}
