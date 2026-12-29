import SwiftParser
import SwiftSyntax

public struct ScannerSource {
    public let path: String
    public let text: String

    public init(path: String, text: String) {
        self.path = path
        self.text = text
    }
}

public struct DependencyLocation: Equatable {
    public let path: String
    public let line: Int
    public let column: Int

    public var diagnosticPrefix: String { "\(path):\(line):\(column)" }
}

public struct DependencyEdge: Equatable {
    public let source: String
    public let target: String
    public let location: DependencyLocation
}

public struct DependencyCycle: Equatable {
    public let edges: [DependencyEdge]

    public var path: String {
        (edges.map(\.source) + [edges.last!.target]).joined(separator: " -> ")
    }

    public var diagnostics: [String] {
        ["\(edges[0].location.diagnosticPrefix): warning: AppleViewModel: potential dependency cycle: \(path)"]
            + edges.map {
                "\($0.location.diagnosticPrefix): note: \($0.source) -> \($0.target) resolved here"
            }
    }
}

/// Source-only, target-local analysis. Edges represent possible type dependencies,
/// not runtime instance identity or proof that a getter will execute.
public enum DependencyScanner {
    public static func scan(_ sources: [ScannerSource]) -> [DependencyCycle] {
        let files = sources.sorted { $0.path < $1.path }.map(ParsedFile.init)
        let index = DeclarationIndex(files: files)
        return scan(files: files, index: index)
    }

    static func scan(files: [ParsedFile], index: DeclarationIndex) -> [DependencyCycle] {
        var graph: [String: [GraphEdge]] = [:]
        for file in files {
            let visitor = ResolutionVisitor(file: file, index: index)
            visitor.walk(file.tree)
            for edge in visitor.edges { graph[edge.source.id, default: []].append(edge) }
        }
        return cycles(in: graph)
    }

    // Deterministic DFS back edges yield cycle witnesses without enumerating an
    // exponential number of simple cycles in dense graphs.
    private static func cycles(in graph: [String: [GraphEdge]]) -> [DependencyCycle] {
        var complete: Set<String> = []
        var active: [String: Int] = [:]
        var path: [GraphEdge] = []
        var result: [DependencyCycle] = []

        func visit(_ node: String) {
            guard !complete.contains(node) else { return }
            active[node] = path.count
            var seenTargets: Set<String> = []
            let edges = (graph[node] ?? []).sorted {
                if $0.target.id != $1.target.id { return $0.target.id < $1.target.id }
                if $0.location.path != $1.location.path { return $0.location.path < $1.location.path }
                if $0.location.line != $1.location.line { return $0.location.line < $1.location.line }
                return $0.location.column < $1.location.column
            }
            for edge in edges where seenTargets.insert(edge.target.id).inserted {
                if let start = active[edge.target.id] {
                    result.append(DependencyCycle(edges: (Array(path[start...]) + [edge]).map {
                        DependencyEdge(source: $0.source.name, target: $0.target.name, location: $0.location)
                    }))
                } else if !complete.contains(edge.target.id) {
                    path.append(edge)
                    visit(edge.target.id)
                    path.removeLast()
                }
            }
            active[node] = nil
            complete.insert(node)
        }

        for node in graph.keys.sorted() { visit(node) }
        return result
    }
}

final class ParsedFile {
    let source: ScannerSource
    let tree: SourceFileSyntax
    let locations: SourceLocationConverter
    private(set) lazy var declarations = Declarations(of: tree, in: path)
    var path: String { source.path }

    init(_ source: ScannerSource) {
        self.source = source
        tree = Parser.parse(source: source.text)
        locations = SourceLocationConverter(fileName: source.path, tree: tree)
    }

    func location(_ node: some SyntaxProtocol) -> DependencyLocation {
        let value = locations.location(for: node.positionAfterSkippingLeadingTrivia)
        return DependencyLocation(path: path, line: value.line, column: value.column)
    }
}

struct TypeDeclaration {
    enum Kind { case actor, `class`, `enum`, `protocol`, `struct` }

    let name: String
    let file: String
    let kind: Kind
    let isGeneric: Bool
    var bases: [String]
    var id: String { file + "#" + name }
}

struct SpecTarget {
    let name: String
    let scope: String
    let file: String
}

struct PropertyDeclaration {
    let name: String
    /// The type that it belongs to, which is empty for a global one.
    let scope: String
    let file: String
    /// What it specifies, if it is a spec.
    let target: SpecTarget?
    let type: TypeSyntax?
    let initializer: ExprSyntax?
    let isStored: Bool
    let declaration: VariableDeclSyntax
    /// What a computed property returns, if nothing else happens in its getter.
    let getter: ExprSyntax?

    var isConstant: Bool { declaration.bindingSpecifier.tokenKind == .keyword(.let) }
    var isStatic: Bool { has("static") || has("class") }
    var isPrivate: Bool { has("private") || has("fileprivate") }

    /// `private(set)` is not `private`.
    func has(_ modifier: String) -> Bool { declaration.modifiers.contains { $0.name.text == modifier && $0.detail == nil } }
}

struct FunctionDeclaration {
    let name: String
    let scope: String
    let file: String
    let result: String?
    /// Whether a subclass can have another one of a `class func`.
    let isClassMember: Bool
}

private struct GraphEdge {
    let source: TypeDeclaration
    let target: TypeDeclaration
    let location: DependencyLocation
}

final class DeclarationIndex {
    private(set) var types: [String: [TypeDeclaration]] = [:]
    private(set) var properties: [String: [PropertyDeclaration]] = [:]
    private(set) var functions: [String: [FunctionDeclaration]] = [:]
    private(set) var viewModels: Set<String> = []
    private(set) var factories: Set<String> = []
    /// The cases of each enum.
    private(set) var cases: [String: Set<String>] = [:]
    /// Types and protocols with a member that changes a value of them.
    private(set) var mutable: Set<String> = []
    /// Names that need not stand for one type everywhere: generic parameters,
    /// associated types and type aliases.
    private(set) var placeholders: Set<String> = []
    private let target: Set<String>
    private var lineages: [String: [String]] = [:]
    private lazy var descendants: [String: [String]] = types.keys.reduce(into: [:]) { descendants, type in
        for ancestor in lineage(of: type).dropFirst() { descendants[ancestor, default: []].append(type) }
    }

    /// `others` are files of other targets. What `files` declare hides an equal name there.
    init(files: [ParsedFile], others: [ParsedFile] = []) {
        target = Set(files.map(\.path))
        var extensions: [(name: String, file: String, bases: [String])] = []
        for declarations in (files + others).map(\.declarations) {
            for type in declarations.types { types[type.name, default: []].append(type) }
            for property in declarations.properties {
                properties[qualified(property.scope, property.name), default: []].append(property)
            }
            for function in declarations.functions { functions[function.name, default: []].append(function) }
            cases.merge(declarations.cases) { $0.union($1) }
            mutable.formUnion(declarations.mutable)
            placeholders.formUnion(declarations.placeholders)
            extensions += declarations.extensions
        }
        for ext in extensions {
            guard let type = resolveType(ext.name, scope: "", file: ext.file),
                  let position = types[type.name]?.firstIndex(where: { $0.id == type.id }) else { continue }
            types[type.name]?[position].bases.append(contentsOf: ext.bases)
        }
        // Fixed point also recognizes subclasses of locally declared VM bases.
        var changed = true
        while changed {
            changed = false
            for type in types.values.flatMap({ $0 }) {
                let isVM = type.kind == .class && type.bases.contains { base in
                    if ["ViewModel", "StateViewModel", "AppleViewModel.ViewModel", "AppleViewModel.StateViewModel"]
                        .contains(base) { return true }
                    return resolveType(base, scope: parentScope(type.name), file: type.file)
                        .map { viewModels.contains($0.id) } ?? false
                }
                if isVM, viewModels.insert(type.id).inserted { changed = true }
                let isFactory = type.bases.contains { isFactoryName($0, scope: parentScope(type.name), file: type.file) }
                if isFactory, factories.insert(type.id).inserted { changed = true }
            }
        }
    }

    /// Whether `name` is a type that a binding resolves: a spec or a factory.
    func isFactoryName(_ name: String, scope: String, file: String) -> Bool {
        if let type = resolveType(name, scope: scope, file: file) { return factories.contains(type.id) }
        // In an extension of a spec.
        let name = name == "Self" ? scope : name
        return isSpec(name) || ["ViewModelFactory", "AppleViewModel.ViewModelFactory"].contains(name)
    }

    /// Whether each function called `name` returns a spec or a factory.
    func makesFactory(_ name: String) -> Bool {
        functions[name]?.allSatisfy { function in
            function.result.map { isFactoryName($0, scope: function.scope, file: function.file) } == true
        } == true
    }

    func resolveType(_ name: String, scope: String, file: String) -> TypeDeclaration? {
        candidates(name, scope: scope).lazy.compactMap { self.types[$0] }.first.flatMap { only($0, \.file, file) }
    }

    func resolveSpec(_ name: String, scope: String, file: String) -> SpecTarget? {
        resolveValue(name, scope: scope, file: file)?.target
    }

    func resolveValue(_ name: String, scope: String, file: String) -> PropertyDeclaration? {
        candidates(name, scope: scope).lazy.compactMap { self.properties[unescaped($0)] }.first.flatMap { only($0, \.file, file) }
    }

    /// The declaration in `file` or else the only one, first of the target and then of all.
    private func only<Declaration>(_ matches: [Declaration], _ path: KeyPath<Declaration, String>, _ file: String) -> Declaration? {
        for isNear in [{ $0 == file }, target.contains, { _ in true }] as [(String) -> Bool] {
            let near = matches.filter { isNear($0[keyPath: path]) }
            if near.count == 1 { return near[0] }
        }
        return nil
    }

    // MARK: - Inheritance

    /// `type`, and after it the types and protocols of the sources that it inherits from.
    func lineage(of type: String) -> [String] {
        if let known = lineages[type] { return known }
        var result = [type]
        var next = 0
        while next < result.count {
            let scope = parentScope(result[next])
            for base in (types[result[next]] ?? []).flatMap(\.bases) {
                guard let found = typeName(base, in: scope), !result.contains(found) else { continue }
                result.append(found)
            }
            next += 1
        }
        lineages[type] = result
        return result
    }

    /// `type` and all others that an object of it can have.
    func family(of type: String) -> [String] { lineage(of: type) + (descendants[type] ?? []) }

    /// The full name of the type that the sources declare as `name`, as seen from `scope`.
    func typeName(_ name: String, in scope: String) -> String? {
        candidates(name, scope: scope).first { types[$0] != nil }
    }

    /// Whether `type` is a ViewModel, or inherits from what another module may declare as one.
    func canBeViewModel(_ type: String) -> Bool { inherits(type) { $0.hasSuffix("ViewModel") } }

    /// Whether only a class can adopt the protocol `type`.
    func isClassBound(_ type: String) -> Bool { inherits(type) { $0 == "AnyObject" || $0.hasSuffix("ViewModel") } }

    private func inherits(_ type: String, _ isBase: (String) -> Bool) -> Bool {
        lineage(of: type).contains { types[$0]?.contains { $0.bases.contains(where: isBase) } == true }
    }

    /// The type that has the property `name` for code in `scope`: the one around it,
    /// or one that this inherits from. A name that none has is a global one.
    func owner(of name: String, in scope: String) -> String {
        var scope = scope
        while !scope.isEmpty {
            if let owner = lineage(of: scope).first(where: { properties[qualified($0, name)] != nil }) { return owner }
            scope = parentScope(scope)
        }
        return ""
    }

    func property(_ name: String, in scope: String, file: String) -> PropertyDeclaration? {
        properties[qualified(owner(of: name, in: scope), name)].flatMap { only($0, \.file, file) }
    }

    func member(_ name: String, of type: String, file: String) -> PropertyDeclaration? {
        guard !type.isEmpty else { return nil }
        return lineage(of: type).lazy.compactMap { self.properties[qualified($0, name)] }.first.flatMap { only($0, \.file, file) }
    }

    /// Whether the sources declare the first name of `path`, as seen from `scope`.
    func declares(_ path: String, in scope: String) -> Bool {
        let name = unescaped(String(path.prefix { $0 != "." }))
        return ["self", "Self"].contains(name) || typeName(name, in: scope) != nil
            || properties[qualified(owner(of: name, in: scope), name)] != nil
    }

    /// Whether code in `scope` can belong to several types that differ in their
    /// members: those that adopt a protocol, and a generic one with other arguments.
    func isShared(_ scope: String) -> Bool {
        !scope.isEmpty && (types[scope]?.contains { $0.kind == .protocol || $0.isGeneric } != false || isShared(parentScope(scope)))
    }

    func isOverridden(_ property: PropertyDeclaration) -> Bool {
        (descendants[property.scope] ?? []).contains { properties[qualified($0, property.name)] != nil }
    }
}

/// What a file declares, without anything inside functions.
final class Declarations: SyntaxVisitor {
    private let file: String
    private(set) var types: [TypeDeclaration] = []
    private(set) var properties: [PropertyDeclaration] = []
    private(set) var functions: [FunctionDeclaration] = []
    private(set) var extensions: [(name: String, file: String, bases: [String])] = []
    private(set) var cases: [String: Set<String>] = [:]
    private(set) var mutable: Set<String> = []
    private(set) var placeholders: Set<String> = []

    init(of tree: SourceFileSyntax, in file: String) {
        self.file = file
        super.init(viewMode: .sourceAccurate)
        walk(tree)
    }

    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
        add(node, node.name, .actor, node.genericParameterClause)
    }

    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
        add(node, node.name, .class, node.genericParameterClause)
    }

    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
        add(node, node.name, .enum, node.genericParameterClause)
    }

    override func visit(_ node: ProtocolDeclSyntax) -> SyntaxVisitorContinueKind { add(node, node.name, .protocol, nil) }

    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
        add(node, node.name, .struct, node.genericParameterClause)
    }

    private func add(_ node: some DeclGroupSyntax, _ name: TokenSyntax, _ kind: TypeDeclaration.Kind,
                     _ generics: GenericParameterClauseSyntax?) -> SyntaxVisitorContinueKind {
        guard !isLocal(node) else { return .skipChildren }
        types.append(TypeDeclaration(
            name: qualified(scope(of: node), name.text), file: file, kind: kind, isGeneric: generics != nil,
            bases: node.inheritanceClause?.inheritedTypes.compactMap { typeName($0.type) } ?? []
        ))
        return .visitChildren
    }

    override func visit(_ node: EnumCaseDeclSyntax) -> SyntaxVisitorContinueKind {
        cases[scope(of: node), default: []].formUnion(node.elements.map { unescaped($0.name.text) })
        return .visitChildren
    }

    override func visit(_ node: GenericParameterSyntax) -> SyntaxVisitorContinueKind {
        placeholders.insert(node.name.text)
        return .visitChildren
    }

    override func visit(_ node: AssociatedTypeDeclSyntax) -> SyntaxVisitorContinueKind {
        placeholders.insert(node.name.text)
        return .visitChildren
    }

    override func visit(_ node: TypeAliasDeclSyntax) -> SyntaxVisitorContinueKind {
        placeholders.insert(node.name.text)
        return .visitChildren
    }

    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
        if let name = typeName(node.extendedType), let inheritance = node.inheritanceClause {
            extensions.append((name, file, inheritance.inheritedTypes.compactMap { typeName($0.type) }))
        }
        return .visitChildren
    }

    override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
        guard !isLocal(node) else { return .visitChildren }
        let context = scope(of: node)
        for binding in node.bindings {
            guard let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else { continue }
            let target = binding.typeAnnotation.flatMap { specType($0.type) }
                ?? binding.initializer.flatMap { specConstruction($0.value) }
            properties.append(PropertyDeclaration(
                name: unescaped(name), scope: context, file: file,
                target: target.map { SpecTarget(name: $0, scope: context, file: file) },
                type: binding.typeAnnotation?.type, initializer: binding.initializer?.value,
                isStored: isStoredProperty(binding), declaration: node,
                getter: binding.accessorBlock.flatMap(returnedExpression)
            ))
        }
        return .visitChildren
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        functions.append(FunctionDeclaration(name: node.name.text, scope: scope(of: node), file: file,
                                             result: node.signature.returnClause.flatMap { nominalTypeName($0.type) },
                                             isClassMember: node.modifiers.contains { $0.name.text == "class" }))
        if node.modifiers.contains(where: { $0.name.text == "mutating" }) { mutable.insert(scope(of: node)) }
        return .visitChildren
    }

    override func visit(_ node: AccessorDeclSyntax) -> SyntaxVisitorContinueKind {
        if node.accessorSpecifier.text == "set" { mutable.insert(scope(of: node)) }
        return .visitChildren
    }
}

private final class ResolutionVisitor: SyntaxVisitor {
    let file: ParsedFile
    let index: DeclarationIndex
    var edges: [GraphEdge] = []

    init(file: ParsedFile, index: DeclarationIndex) {
        self.file = file
        self.index = index
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
        isLocal(node) ? .skipChildren : .visitChildren
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        guard let member = node.calledExpression.as(MemberAccessExprSyntax.self),
              ["read", "watch", "readThrowing", "watchThrowing"].contains(member.declName.baseName.text),
              let receiver = member.base.flatMap(expressionName),
              ["viewModelBinding", "self.viewModelBinding"].contains(receiver),
              let argument = node.arguments.first, argument.label == nil,
              isInstanceContext(node) else { return .visitChildren }
        let context = scope(of: node)
        if receiver == "viewModelBinding", localTarget(receiver, at: node, scope: context).found {
            return .visitChildren
        }
        guard let source = index.resolveType(context, scope: "", file: file.path),
              index.viewModels.contains(source.id),
              let spec = target(of: argument.expression, at: node, scope: context),
              let destination = index.resolveType(spec.name, scope: spec.scope, file: spec.file),
              index.viewModels.contains(destination.id) else { return .visitChildren }
        edges.append(GraphEdge(source: source, target: destination, location: file.location(node)))
        return .visitChildren
    }

    private func target(of expression: ExprSyntax, at call: FunctionCallExprSyntax, scope: String) -> SpecTarget? {
        if let name = specConstruction(expression) {
            return SpecTarget(name: name, scope: scope, file: file.path)
        }
        // Applying an arg spec keeps its declared ViewModel type.
        let reference = expression.as(FunctionCallExprSyntax.self)?.calledExpression ?? expression
        guard let name = expressionName(reference) else { return nil }
        if !name.contains(".") {
            let local = localTarget(name, at: call, scope: scope)
            if local.found { return local.target }
        }
        return index.resolveSpec(name, scope: scope, file: file.path)
    }

    // Prefer lexical bindings over global specs; an unresolved local shadow must
    // not accidentally create an edge using an unrelated global declaration.
    private func localTarget(_ name: String, at call: FunctionCallExprSyntax, scope: String)
        -> (found: Bool, target: SpecTarget?) {
        var ancestor = Syntax(call).parent
        while let node = ancestor {
            if let statements = localStatements(in: node) {
                for item in statements.reversed() where item.position < call.position {
                    guard let declaration = item.item.as(VariableDeclSyntax.self) else { continue }
                    for binding in declaration.bindings {
                        guard binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == name else { continue }
                        let type = binding.typeAnnotation.flatMap { specType($0.type) }
                            ?? binding.initializer.flatMap { specConstruction($0.value) }
                        return (true, type.map { SpecTarget(name: $0, scope: scope, file: file.path) })
                    }
                }
            }
            let parameters: FunctionParameterListSyntax?
            if let function = node.as(FunctionDeclSyntax.self) { parameters = function.signature.parameterClause.parameters }
            else if let initializer = node.as(InitializerDeclSyntax.self) { parameters = initializer.signature.parameterClause.parameters }
            else { parameters = nil }
            if let parameter = parameters?.first(where: { ($0.secondName ?? $0.firstName).text == name }) {
                return (true, specType(parameter.type).map { SpecTarget(name: $0, scope: scope, file: file.path) })
            }
            if let closure = node.as(ClosureExprSyntax.self), let clause = closure.signature?.parameterClause {
                if let parameters = clause.as(ClosureShorthandParameterListSyntax.self),
                   parameters.contains(where: { $0.name.text == name }) { return (true, nil) }
                if let parameters = clause.as(ClosureParameterClauseSyntax.self),
                   let parameter = parameters.parameters.first(where: { ($0.secondName ?? $0.firstName).text == name }) {
                    return (true, parameter.type.flatMap(specType).map {
                        SpecTarget(name: $0, scope: scope, file: file.path)
                    })
                }
            }
            ancestor = node.parent
        }
        return (false, nil)
    }
}

private let specNames: Set<String> = [
    "ViewModelSpec", "ViewModelSpecWithArg", "ViewModelSpecWithArg2",
    "ViewModelSpecWithArg3", "ViewModelSpecWithArg4"
]

func isSpec(_ name: String) -> Bool {
    specNames.contains(name) || (name.hasPrefix("AppleViewModel.") && specNames.contains(String(name.dropFirst(15))))
}

private func specType(_ type: TypeSyntax) -> String? {
    if let optional = type.as(OptionalTypeSyntax.self) { return specType(optional.wrappedType) }
    if let optional = type.as(ImplicitlyUnwrappedOptionalTypeSyntax.self) { return specType(optional.wrappedType) }
    guard let name = typeName(type), isSpec(name) else { return nil }
    let arguments = type.as(IdentifierTypeSyntax.self)?.genericArgumentClause
        ?? type.as(MemberTypeSyntax.self)?.genericArgumentClause
    return arguments?.arguments.first.flatMap { typeName($0.argument) }
}

func specConstruction(_ expression: ExprSyntax) -> String? {
    guard let call = expression.as(FunctionCallExprSyntax.self) else { return nil }
    var callee = call.calledExpression
    if let member = callee.as(MemberAccessExprSyntax.self), member.declName.baseName.text == "init",
       let base = member.base { callee = base }
    guard let name = expressionName(callee), isSpec(name) else { return nil }
    if let generic = callee.as(GenericSpecializationExprSyntax.self) {
        return generic.genericArgumentClause.arguments.first.flatMap { typeName($0.argument) }
    }
    // Only infer the obvious single-constructor builder. Never execute a builder
    // or guess the return type of an arbitrary factory function.
    let builderArgument = call.arguments.first(where: {
        $0.label?.text == "builder" || $0.label?.text == "throwingBuilder"
    })
    // With an explicit builder argument, a trailing closure belongs to another
    // parameter (key/tag/aliveForever), not to the ViewModel factory.
    let builder: ClosureExprSyntax?
    if let builderArgument {
        builder = builderArgument.expression.as(ClosureExprSyntax.self)
    } else {
        builder = call.trailingClosure
    }
    guard let constructor = builder.flatMap({ onlyExpression($0.statements) })?.as(FunctionCallExprSyntax.self) else {
        return nil
    }
    return expressionName(constructor.calledExpression)
}

func typeName(_ type: some SyntaxProtocol) -> String? {
    if let identifier = type.as(IdentifierTypeSyntax.self) { return identifier.name.text }
    if let member = type.as(MemberTypeSyntax.self), let base = typeName(member.baseType) {
        return qualified(base, member.name.text)
    }
    return nil
}

func expressionName(_ expression: ExprSyntax) -> String? {
    if let identifier = expression.as(DeclReferenceExprSyntax.self) { return identifier.baseName.text }
    if let generic = expression.as(GenericSpecializationExprSyntax.self) { return expressionName(generic.expression) }
    if let member = expression.as(MemberAccessExprSyntax.self), let base = member.base.flatMap(expressionName) {
        return qualified(base, member.declName.baseName.text)
    }
    // `self?.child` names the same property as `self.child`.
    if let optional = expression.as(OptionalChainingExprSyntax.self) { return expressionName(optional.expression) }
    if let unwrapped = expression.as(ForceUnwrapExprSyntax.self) { return expressionName(unwrapped.expression) }
    return nil
}

/// The name of a type without `?`, `!`, `some`, `any` or parentheses.
func nominalTypeName(_ type: TypeSyntax) -> String? {
    if let optional = type.as(OptionalTypeSyntax.self) { return nominalTypeName(optional.wrappedType) }
    if let optional = type.as(ImplicitlyUnwrappedOptionalTypeSyntax.self) { return nominalTypeName(optional.wrappedType) }
    if let opaque = type.as(SomeOrAnyTypeSyntax.self) { return nominalTypeName(opaque.constraint) }
    // `(any P)?` cannot be written without them.
    if let tuple = type.as(TupleTypeSyntax.self), tuple.elements.count == 1, let element = tuple.elements.first {
        return nominalTypeName(element.type)
    }
    return typeName(type)
}

/// The value of a getter or closure body that is a single expression.
func onlyExpression(_ statements: CodeBlockItemListSyntax) -> ExprSyntax? {
    guard statements.count == 1, let item = statements.first?.item else { return nil }
    return item.as(ExprSyntax.self) ?? item.as(ReturnStmtSyntax.self)?.expression
}

private func returnedExpression(_ block: AccessorBlockSyntax) -> ExprSyntax? {
    switch block.accessors {
    case .getter(let statements): return onlyExpression(statements)
    case .accessors(let accessors):
        return accessors.first { $0.accessorSpecifier.text == "get" }?.body.flatMap { onlyExpression($0.statements) }
    }
}

func scope(of node: some SyntaxProtocol) -> String {
    var names: [String] = []
    var ancestor = Syntax(node).parent
    while let parent = ancestor {
        if let name = scopeName(parent) { names.append(name) }
        ancestor = parent.parent
    }
    return names.reversed().joined(separator: ".")
}

func scopeName(_ node: Syntax) -> String? {
    if let value = node.as(ClassDeclSyntax.self) { return value.name.text }
    if let value = node.as(StructDeclSyntax.self) { return value.name.text }
    if let value = node.as(EnumDeclSyntax.self) { return value.name.text }
    if let value = node.as(ActorDeclSyntax.self) { return value.name.text }
    if let value = node.as(ProtocolDeclSyntax.self) { return value.name.text }
    if let value = node.as(ExtensionDeclSyntax.self) { return typeName(value.extendedType) }
    return nil
}

func localStatements(in node: Syntax) -> CodeBlockItemListSyntax? {
    if let block = node.as(CodeBlockSyntax.self) { return block.statements }
    if let closure = node.as(ClosureExprSyntax.self) { return closure.statements }
    // Implicit getter statements belong directly to AccessorBlockSyntax,
    // without an enclosing CodeBlockSyntax.
    if let block = node.as(AccessorBlockSyntax.self), case .getter(let statements) = block.accessors {
        return statements
    }
    return nil
}

func isLocal(_ node: some SyntaxProtocol) -> Bool {
    var ancestor = Syntax(node).parent
    while let parent = ancestor {
        if localStatements(in: parent) != nil { return true }
        ancestor = parent.parent
    }
    return false
}

func isInstanceContext(_ node: some SyntaxProtocol) -> Bool {
    var ancestor = Syntax(node).parent
    while let parent = ancestor {
        if scopeName(parent) != nil { return true }
        let modifiers = parent.as(VariableDeclSyntax.self)?.modifiers ?? parent.as(FunctionDeclSyntax.self)?.modifiers
        if modifiers?.contains(where: { ["static", "class"].contains($0.name.text) }) == true { return false }
        ancestor = parent.parent
    }
    return false
}

func qualified(_ scope: String, _ name: String) -> String {
    scope.isEmpty ? name : scope + "." + name
}

func parentScope(_ scope: String) -> String {
    scope.split(separator: ".").dropLast().joined(separator: ".")
}

private func candidates(_ name: String, scope: String) -> [String] {
    if name == "Self" { return [scope] }
    if name.hasPrefix("Self.") || name.hasPrefix("self.") {
        return [qualified(scope, String(name.dropFirst(5)))]
    }
    var result: [String] = []
    var context = scope
    while !context.isEmpty {
        result.append(qualified(context, name))
        context = parentScope(context)
    }
    return result + [name]
}
