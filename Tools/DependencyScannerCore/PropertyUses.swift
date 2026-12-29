import SwiftSyntax

/// How the package uses the properties that could become getters, and the bindings
/// that they resolve with. A name counts for the types that an object with it can
/// have. Where its type is unknown, that is any of them.
final class PropertyUses: SyntaxVisitor {
    enum Kind {
        /// Something sets the property, or gives others a way to.
        case set
        /// `property.dispose()` is called while its owner can still be in use.
        case dispose
        /// Code that runs when something is disposed uses the property.
        case cleanUp
    }

    private struct Code {
        let node: Syntax
        /// Where the part of `node` starts that counts.
        let start: AbsolutePosition
        let file: String
    }

    private let index: DeclarationIndex
    private var names: Set<String> = []
    private var types: Set<String> = [""]
    private var uses: [Kind: [String: [Owner: Set<String>]]] = [:]
    /// The code of functions and properties, by the type and the name that they have.
    private var bodies: [String: [String: [Code]]] = [:]
    private var file = ""

    init(files: [ParsedFile], index: DeclarationIndex) {
        self.index = index
        super.init(viewMode: .sourceAccurate)
        for property in index.properties.values.joined() where property.isStored {
            guard let call = property.initializer?.as(FunctionCallExprSyntax.self), let binding = resolvingBinding(call) else { continue }
            names.formUnion([property.name, unescaped(String(binding.split(separator: ".").last!))])
            types.formUnion(index.family(of: property.scope))
        }
        for source in files {
            file = source.path
            walk(source.tree)
        }
    }

    func has(_ kind: Kind, _ property: PropertyDeclaration) -> Bool {
        let owners = property.scope.isEmpty ? [.type("")] : index.family(of: property.scope).map(Owner.type)
        let files = (owners + [.unknown]).compactMap { uses[kind]?[property.name]?[$0] }
        return property.isPrivate ? files.contains { $0.contains(property.file) } : !files.isEmpty
    }

    /// Whether code uses `property` that can run when its owner is already disposed,
    /// also in the functions which that code calls. After an `await` and in a task or
    /// closure that keeps `self`, this goes for a ViewModel, which others dispose.
    func isUsedLate(_ property: PropertyDeclaration, inViewModel: Bool) -> Bool {
        let family = index.family(of: property.scope)
        var next = cleanup + (inViewModel ? [late] : [])
        var seen: Set<String> = []
        while let name = next.popLast() {
            guard seen.insert(name).inserted else { continue }
            for code in (family + [""]).compactMap({ bodies[$0]?[name] }).joined() {
                let visitor = ReferenceVisitor(from: code.start)
                visitor.walk(code.node)
                for reference in visitor.found where !isSet(Syntax(reference)) {
                    let name = unescaped(reference.baseName.text)
                    guard name == property.name || (family + [""]).contains(where: { bodies[$0]?[name] != nil }) else { continue }
                    switch index.owner(of: reference, file: code.file) {
                    case .local: continue
                    case .type(let type) where !type.isEmpty && !family.contains(type): continue
                    default: break
                    }
                    if name == property.name { return true }
                    next.append(name)
                }
            }
        }
        return has(.cleanUp, property)
    }

    // MARK: - Uses

    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
        let name = unescaped(node.baseName.text)
        guard names.contains(name) else { return .visitChildren }
        let use = Syntax(node)
        if isSet(use) { add(.set, node) }
        if isDisposed(use) { add(.dispose, node) }
        if isInCleanup(use) { add(.cleanUp, node) }
        return .visitChildren
    }

    private func add(_ kind: Kind, _ reference: DeclReferenceExprSyntax) {
        add(kind, unescaped(reference.baseName.text), index.owner(of: reference, file: file))
    }

    private func add(_ kind: Kind, _ name: String, _ owner: Owner) {
        uses[kind, default: [:]][name, default: [:]][owner, default: []].insert(file)
    }

    /// Observes or sets the property that is around it, or in a protocol lets others do so.
    override func visit(_ node: AccessorDeclSyntax) -> SyntaxVisitorContinueKind {
        let property = node.parent?.parent?.parent?.as(PatternBindingSyntax.self)
        if ["set", "willSet", "didSet"].contains(node.accessorSpecifier.text),
           let name = property?.pattern.as(IdentifierPatternSyntax.self)?.identifier.text {
            add(.set, unescaped(name), .type(scope(of: node)))
        }
        return .visitChildren
    }

    /// Whether `node` is what an assignment, `&`, a key path or a projection such as `$host.child` can set.
    private func isSet(_ node: Syntax) -> Bool {
        if let component = node.parent?.as(KeyPathPropertyComponentSyntax.self) { return isSet(component) }
        var target = access(node)
        if let base = target.as(MemberAccessExprSyntax.self)?.base, isProjected(base) { return true }
        let isPartOfTarget: Set<SyntaxKind> = [.awaitExpr, .forceUnwrapExpr, .labeledExpr, .labeledExprList,
                                               .optionalChainingExpr, .tryExpr, .tupleExpr]
        while let parent = target.parent, isPartOfTarget.contains(parent.kind) { target = parent }
        if target.parent?.is(InOutExprSyntax.self) == true { return true }
        let elements = target.parent?.as(ExprListSyntax.self).map(Array.init) ?? []
        return elements.count > 1 && Syntax(elements[0]) == target && isAssignment(elements[1])
    }

    /// `assign(to: \.child, on: self)` sets the property. Another function can do
    /// so too, but not `map(\.child)` or `ForEach(children, id: \.id)`.
    private func isSet(_ component: KeyPathPropertyComponentSyntax) -> Bool {
        let path = component.parent?.parent?.parent?.as(KeyPathExprSyntax.self)
        guard path?.components.last.map({ Syntax($0) }) == component.parent else { return false }
        let argument = path?.parent?.as(LabeledExprSyntax.self)
        let function = argument?.parent?.parent?.as(FunctionCallExprSyntax.self)?.calledExpression.as(MemberAccessExprSyntax.self)
        return argument?.label?.text != "id"
            && !["map", "compactMap", "flatMap", "filter"].contains(function?.declName.baseName.text)
    }

    /// Whether `expression` starts with a projected value, as `$host.route` does. `$0` is none.
    private func isProjected(_ expression: ExprSyntax) -> Bool {
        let expression = content(of: expression)
        if let member = expression.as(MemberAccessExprSyntax.self) { return member.base.map(isProjected) == true }
        guard case .identifier(let name) = expression.as(DeclReferenceExprSyntax.self)?.baseName.tokenKind else { return false }
        return name.hasPrefix("$")
    }

    /// `binding.dispose()`, unless its owner goes away right then.
    private func isDisposed(_ node: Syntax) -> Bool {
        var target = access(node)
        while let parent = target.parent, parent.is(ForceUnwrapExprSyntax.self) || parent.is(OptionalChainingExprSyntax.self) {
            target = parent
        }
        guard let method = target.parent?.as(MemberAccessExprSyntax.self), method.declName.baseName.text == "dispose",
              method.parent?.is(FunctionCallExprSyntax.self) == true else { return false }
        return !ancestors(of: node).contains { $0.is(DeinitializerDeclSyntax.self) }
    }

    private func isInCleanup(_ node: Syntax) -> Bool {
        ancestors(of: node).contains { parent in
            if let function = parent.as(FunctionDeclSyntax.self) { return cleanup.contains(function.name.text) }
            return parent.is(DeinitializerDeclSyntax.self) || parent.as(FunctionCallExprSyntax.self).map(addsCleanup) == true
        }
    }

    // MARK: - Code

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        add(node, as: node.name.text)
        if let body = node.body { addWhatWaits(body.statements) }
        return .visitChildren
    }

    override func visit(_ node: DeinitializerDeclSyntax) -> SyntaxVisitorContinueKind {
        add(node, as: "deinit")
        return .visitChildren
    }

    override func visit(_ node: PatternBindingSyntax) -> SyntaxVisitorContinueKind {
        if let name = node.pattern.as(IdentifierPatternSyntax.self)?.identifier.text, !isLocal(node) { add(node, as: name) }
        return .visitChildren
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if addsCleanup(node) { add(node, as: "deinit") }
        return .visitChildren
    }

    /// `onStop = { child.stop() }` is the code of `onStop`.
    override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
        let elements = Array(node.elements)
        if elements.count > 2, isAssignment(elements[1]), elements[2...].contains(where: { $0.is(ClosureExprSyntax.self) }),
           let name = expressionName(content(of: elements[0]))?.split(separator: ".").last { add(node, as: String(name)) }
        return .visitChildren
    }

    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind {
        guard types.contains(scope(of: node)) else { return .visitChildren }
        let argument = node.parent?.as(LabeledExprSyntax.self)?.parent?.parent
        let function = (argument ?? node.parent)?.as(FunctionCallExprSyntax.self)?.calledExpression
        let isTask = ["Task", "Task.init", "Task.detached"].contains(function.flatMap(expressionName))
        if isTask || keepsSelf(node) { add(node, as: late) } else { addWhatWaits(node.statements) }
        // `cleanups.append { child.stop() }` is code of `cleanups`.
        if let method = function?.as(MemberAccessExprSyntax.self), ["append", "insert"].contains(method.declName.baseName.text),
           let list = method.base.flatMap(expressionName)?.split(separator: ".").last { add(node, as: String(list)) }
        return .visitChildren
    }

    private func add(_ node: some SyntaxProtocol, as name: String, from start: AbsolutePosition? = nil) {
        let type = scope(of: node)
        guard types.contains(type) else { return }
        bodies[type, default: [:]][unescaped(name), default: []]
            .append(Code(node: Syntax(node), start: start ?? node.position, file: file))
    }

    /// Adds what follows an `await`, and all of a loop that has one.
    private func addWhatWaits(_ statements: CodeBlockItemListSyntax) {
        guard types.contains(scope(of: statements)) else { return }
        let visitor = SuspensionVisitor()
        visitor.walk(statements)
        if let start = visitor.start { add(statements, as: late, from: start) }
    }

    /// Whether `closure` names `self` without capturing it weakly.
    private func keepsSelf(_ closure: ClosureExprSyntax) -> Bool {
        for capture in closure.signature?.capture?.items ?? [] {
            let tokens = capture.tokens(viewMode: .sourceAccurate).map(\.text)
            if tokens.contains("self") { return !tokens.contains("weak") && !tokens.contains("unowned") }
        }
        let names = NameVisitor()
        names.walk(closure.statements)
        return names.used.contains("self")
    }
}

/// Functions that run when an object or a binding is disposed.
private let cleanup = ["deinit", "dispose", "onDispose"]
/// A name for all code of a type that runs after waiting for something.
private let late = "await"

private func addsCleanup(_ call: FunctionCallExprSyntax) -> Bool {
    let method = call.calledExpression.as(MemberAccessExprSyntax.self)?.declName
    return (method ?? call.calledExpression.as(DeclReferenceExprSyntax.self))?.baseName.text == "addDispose"
}

/// The whole of `host.child` for the name `child`.
private func access(_ node: Syntax) -> Syntax {
    let member = node.parent?.as(MemberAccessExprSyntax.self)
    return member.map { Syntax($0.declName) == node ? Syntax($0) : node } ?? node
}

/// What is around `node`, up to its type.
func ancestors(of node: Syntax) -> some Sequence<Syntax> {
    sequence(first: node) { $0.parent.flatMap { scopeName($0) == nil ? $0 : nil } }.dropFirst()
}

/// The binding that `call` resolves a ViewModel with, unless it only looks it up.
func resolvingBinding(_ call: FunctionCallExprSyntax) -> String? {
    guard let member = call.calledExpression.as(MemberAccessExprSyntax.self),
          ["read", "watch"].contains(member.declName.baseName.text) else { return nil }
    return member.base.flatMap(expressionName)
}

/// Whether `element` of a sequence is `=` or an operator like `+=`.
func isAssignment(_ element: ExprSyntax) -> Bool {
    guard let text = element.as(BinaryOperatorExprSyntax.self)?.operator.text else { return element.is(AssignmentExprSyntax.self) }
    return text.hasSuffix("=") && !["==", "!=", "===", "!==", "<=", ">=", "~="].contains(text)
}

private final class ReferenceVisitor: SyntaxVisitor {
    private(set) var found: [DeclReferenceExprSyntax] = []
    private let start: AbsolutePosition

    init(from start: AbsolutePosition) {
        self.start = start
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
        if node.position >= start { found.append(node) }
        return .visitChildren
    }
}

/// Finds where code can have waited for the first time: after an `await`, or at
/// the start of a loop that has one. What closures do in between is their own.
private final class SuspensionVisitor: SyntaxVisitor {
    private(set) var start: AbsolutePosition?

    init() { super.init(viewMode: .sourceAccurate) }

    override func visit(_ node: AwaitExprSyntax) -> SyntaxVisitorContinueKind { wait(until: node.endPosition) }
    override func visit(_ node: ForStmtSyntax) -> SyntaxVisitorContinueKind { visit(loop: node) }
    override func visit(_ node: RepeatStmtSyntax) -> SyntaxVisitorContinueKind { visit(loop: node) }
    override func visit(_ node: WhileStmtSyntax) -> SyntaxVisitorContinueKind { visit(loop: node) }
    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }

    private func visit(loop: some SyntaxProtocol) -> SyntaxVisitorContinueKind {
        let waits = loop.tokens(viewMode: .sourceAccurate).contains { $0.tokenKind == .keyword(.await) }
        return waits ? wait(until: loop.position) : .visitChildren
    }

    private func wait(until position: AbsolutePosition) -> SyntaxVisitorContinueKind {
        start = min(start ?? position, position)
        return .visitChildren
    }
}
