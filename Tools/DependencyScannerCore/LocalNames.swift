import SwiftSyntax

/// What declares a name in the code around a node.
enum LocalDeclaration {
    /// A variable or a parameter.
    case value(LocalValue)
    /// The name that `if let` or the like gives a value. Without an initializer, it had that name before.
    case unwrapped(OptionalBindingConditionSyntax)
    /// A part of another pattern, as in `for`, `case` and a tuple.
    case element
}

struct LocalValue {
    let type: TypeSyntax?
    let initializer: ExprSyntax?
}

/// Whether `name` is a local value at `node`: a variable, a parameter, or what a
/// pattern binds, as in `if let`, `for` and `case`.
func isLocalName(_ name: String, at node: some SyntaxProtocol) -> Bool {
    !localDeclarations(of: name, at: node).isEmpty
}

func localValue(named name: String, at node: some SyntaxProtocol) -> LocalValue? {
    for case .value(let value) in localDeclarations(of: name, at: node) { return value }
    return nil
}

/// The local declarations of `name` that `node` can see, from the inside out.
func localDeclarations(of name: String, at node: some SyntaxProtocol) -> [LocalDeclaration] {
    var result: [LocalDeclaration] = []
    var child = Syntax(node)
    while let parent = child.parent, scopeName(parent) == nil {
        result += localDeclarations(of: name, in: parent, around: child)
        child = parent
    }
    return result
}

/// The declarations directly in `node` that `child`, which is in it as well, can see.
private func localDeclarations(of name: String, in node: Syntax, around child: Syntax) -> [LocalDeclaration] {
    switch node.as(SyntaxEnum.self) {
    case .codeBlockItemList(let items) where isLocal(items):
        return items.prefix { $0.position < child.position }.reversed().flatMap { item in
            if let condition = item.item.as(GuardStmtSyntax.self) { return declarations(of: name, in: condition.conditions) }
            return item.item.as(VariableDeclSyntax.self)?.bindings.flatMap { binding -> [LocalDeclaration] in
                guard binding.pattern.is(IdentifierPatternSyntax.self) else { return element(name, in: binding.pattern) }
                let value = LocalValue(type: binding.typeAnnotation?.type, initializer: binding.initializer?.value)
                return element(name, in: binding.pattern).map { _ in .value(value) }
            } ?? []
        }
    case .ifExpr(let choice): return choice.body.id == child.id ? declarations(of: name, in: choice.conditions) : []
    case .whileStmt(let loop): return loop.body.id == child.id ? declarations(of: name, in: loop.conditions) : []
    case .forStmt(let loop): return loop.body.id == child.id ? element(name, in: loop.pattern) : []
    case .switchCase(let choice): return element(name, in: choice.label)
    case .catchClause(let clause): return element(name, in: clause.catchItems)
    case .functionDecl(let function): return parameter(name, of: function.signature.parameterClause)
    case .initializerDecl(let initializer): return parameter(name, of: initializer.signature.parameterClause)
    case .subscriptDecl(let subscripting): return parameter(name, of: subscripting.parameterClause)
    case .closureExpr(let closure):
        return parameters(of: closure).filter { $0.name == name }.map { .value(LocalValue(type: $0.type, initializer: nil)) }
    default: return []
    }
}

private func declarations(of name: String, in conditions: ConditionElementListSyntax) -> [LocalDeclaration] {
    conditions.reversed().flatMap { part -> [LocalDeclaration] in
        switch part.condition {
        case .matchingPattern(let condition): return element(name, in: condition.pattern)
        case .optionalBinding(let condition): return element(name, in: condition.pattern).map { _ in .unwrapped(condition) }
        default: return []
        }
    }
}

private func element(_ name: String, in pattern: (some SyntaxProtocol)?) -> [LocalDeclaration] {
    guard let pattern else { return [] }
    let names = NameVisitor()
    names.walk(pattern)
    return names.declared.contains(name) ? [.element] : []
}

private func parameter(_ name: String, of clause: FunctionParameterClauseSyntax) -> [LocalDeclaration] {
    clause.parameters.filter { ($0.secondName ?? $0.firstName).text == name }
        .map { .value(LocalValue(type: $0.type, initializer: nil)) }
}

/// The parameters that `closure` names, with the types that are written there.
func parameters(of closure: ClosureExprSyntax) -> [(name: String, type: TypeSyntax?)] {
    let clause = closure.signature?.parameterClause
    if let names = clause?.as(ClosureShorthandParameterListSyntax.self) { return names.map { ($0.name.text, nil) } }
    return clause?.as(ClosureParameterClauseSyntax.self)?.parameters.map { (($0.secondName ?? $0.firstName).text, $0.type) } ?? []
}

/// Collects the names that code declares, in patterns and as parameters, and the
/// names that it uses from around it, without the members after a dot.
final class NameVisitor: SyntaxVisitor {
    private(set) var declared: Set<String> = []
    private(set) var used: Set<String> = []
    private let skipped: SyntaxIdentifier?
    private var closures = 0

    init(skipping skipped: SyntaxIdentifier? = nil) {
        self.skipped = skipped
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: IdentifierPatternSyntax) -> SyntaxVisitorContinueKind {
        declared.insert(node.identifier.text)
        return .skipChildren
    }

    override func visit(_ node: FunctionParameterSyntax) -> SyntaxVisitorContinueKind {
        declared.insert((node.secondName ?? node.firstName).text)
        return .visitChildren
    }

    override func visit(_ node: ClosureShorthandParameterSyntax) -> SyntaxVisitorContinueKind {
        declared.insert(node.name.text)
        return .skipChildren
    }

    override func visit(_ node: ClosureParameterSyntax) -> SyntaxVisitorContinueKind {
        declared.insert((node.secondName ?? node.firstName).text)
        return .visitChildren
    }

    /// `[id]` and `[id = $0]` read the value outside the closure.
    override func visit(_ node: ClosureCaptureSyntax) -> SyntaxVisitorContinueKind {
        for token in node.tokens(viewMode: .sourceAccurate) {
            switch token.tokenKind {
            case .identifier, .dollarIdentifier, .keyword(.self): used.insert(token.text)
            default: break
            }
        }
        return .skipChildren
    }

    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind {
        closures += 1
        return .visitChildren
    }

    override func visitPost(_ node: ClosureExprSyntax) { closures -= 1 }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        node.id == skipped ? .skipChildren : .visitChildren
    }

    override func visit(_ node: IdentifierTypeSyntax) -> SyntaxVisitorContinueKind {
        used.insert(node.name.text)
        return .visitChildren
    }

    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
        // `$0` is the argument of the closure around it.
        if case .dollarIdentifier = node.baseName.tokenKind, closures > 0 { return .skipChildren }
        used.insert(node.baseName.text)
        return .skipChildren
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        if let base = node.base { walk(base) }
        return .skipChildren
    }
}
