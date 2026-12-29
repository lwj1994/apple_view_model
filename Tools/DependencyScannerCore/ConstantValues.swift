import SwiftSyntax

/// Finds expressions that have an equal value whenever they are evaluated, as far
/// as the sources show it: literals, constants and what these consist of. The value
/// of a variable, a function call or an unknown name can differ every time.
struct ConstantValues {
    let index: DeclarationIndex
    let file: String
    /// The types of the closure arguments that the expression can use. They are constant for one spec.
    private var arguments: [String: String] = [:]
    /// The getters around the expression, so that one which uses itself does not go on forever.
    private var getters: Set<String> = []

    init(index: DeclarationIndex, file: String) {
        self.index = index
        self.file = file
    }

    func isConstant(_ expression: ExprSyntax) -> Bool { type(of: expression) != nil }

    /// The type of `expression` if that is constant, and nil if not. An unknown type
    /// is empty. `expected` is the type that `.member` stands for.
    private func type(of expression: ExprSyntax, expected: String? = nil) -> String? {
        switch expression.as(ExprSyntaxEnum.self) {
        case .booleanLiteralExpr, .floatLiteralExpr, .integerLiteralExpr, .nilLiteralExpr, .typeExpr, .unresolvedAsExpr:
            return ""
        case .stringLiteralExpr(let string):
            let values = string.segments.compactMap { $0.as(ExpressionSegmentSyntax.self)?.expressions }.joined()
            return values.allSatisfy { isConstant($0.expression) } ? "String" : nil
        case .arrayExpr(let array):
            return array.elements.allSatisfy { isConstant($0.expression) } ? "" : nil
        case .tupleExpr(let tuple) where tuple.elements.count == 1:
            return type(of: tuple.elements.first!.expression, expected: expected)
        case .forceUnwrapExpr(let unwrapped):
            return type(of: unwrapped.expression, expected: expected)
        case .optionalChainingExpr(let optional):
            return type(of: optional.expression)
        case .prefixOperatorExpr(let prefixed):
            return type(of: prefixed.expression)
        case .sequenceExpr(let sequence):
            return sequence.elements.allSatisfy { type(of: $0, expected: expected) != nil } ? "" : nil
        case .unresolvedTernaryExpr(let choice):
            return type(of: choice.thenExpression, expected: expected)
        case .binaryOperatorExpr:
            return isAssignment(expression) ? nil : ""
        case .declReferenceExpr(let reference):
            return arguments[reference.baseName.text] ?? property(expression).flatMap(type(of:))
        case .memberAccessExpr(let access):
            if let owner = access.base.map(namedType) ?? expected, isCase(access, of: owner) { return owner }
            if let property = property(expression, expected: expected) { return type(of: property) }
            // What Swift and Foundation have for a value of these types follows from the value.
            guard let owner = access.base.flatMap({ type(of: $0) }) else { return nil }
            let isRawValue = access.declName.baseName.text == "rawValue" && index.types[owner]?.first?.kind == .enum
            return isRawValue || keyTypes.contains(owner) && index.types[owner] == nil ? "" : nil
        case .functionCallExpr(let call):
            return type(ofCall: call, expected: expected)
        default:
            return nil
        }
    }

    /// `String(id)` and `Route.item(id)` have the value of their arguments.
    private func type(ofCall call: FunctionCallExprSyntax, expected: String?) -> String? {
        guard !call.arguments.isEmpty, call.trailingClosure == nil,
              call.arguments.allSatisfy({ isConstant($0.expression) }) else { return nil }
        if let access = call.calledExpression.as(MemberAccessExprSyntax.self),
           let owner = access.base.map(namedType) ?? expected, isCase(access, of: owner) { return owner }
        guard let name = expressionName(call.calledExpression), keyTypes.contains(name) || name == "AnyHashable",
              index.typeName(name, in: scope(of: call)) == nil else { return nil }
        return name
    }

    private func isCase(_ access: MemberAccessExprSyntax, of type: String) -> Bool {
        index.cases[type]?.contains(unescaped(access.declName.baseName.text)) == true
    }

    /// The type that `expression` is the name of, or an empty name.
    private func namedType(_ expression: ExprSyntax) -> String {
        expressionName(expression).flatMap { index.typeName($0, in: scope(of: expression)) } ?? ""
    }

    /// The declared property that `expression` names, on its own, on `self`, a type or a constant.
    func property(_ expression: ExprSyntax, expected: String? = nil) -> PropertyDeclaration? {
        let place = scope(of: expression)
        if let reference = expression.as(DeclReferenceExprSyntax.self) {
            return index.property(unescaped(reference.baseName.text), in: place, file: file)
        }
        guard let access = expression.as(MemberAccessExprSyntax.self) else { return nil }
        let name = unescaped(access.declName.baseName.text)
        guard let base = access.base else { return expected.flatMap { index.member(name, of: $0, file: file) } }
        if expressionName(base) == "self" { return index.member(name, of: place, file: file) }
        let named = namedType(base)
        guard named.isEmpty else { return index.member(name, of: named, file: file) }
        return type(of: base).flatMap { index.member(name, of: $0, file: file) }
    }

    /// A stored constant or a getter that returns one. A variable of a struct is
    /// constant too, because only one of a constant struct is ever looked at.
    private func type(of property: PropertyDeclaration) -> String? {
        let type = index.type(of: property) ?? ""
        guard !canBeWrapped(property.declaration) else { return nil }
        if property.isStored {
            let kinds = index.types[property.scope]?.map(\.kind) ?? []
            let isInValue = !property.isStatic && !kinds.isEmpty && kinds.allSatisfy { $0 == .struct }
            return property.isConstant || isInValue ? type : nil
        }
        return inside(property) { values, getter in values.isConstant(getter) } ? type : nil
    }

    /// What `check` says about the getter of `property`, where that is declared.
    private func inside(_ property: PropertyDeclaration, _ check: (ConstantValues, ExprSyntax) -> Bool) -> Bool {
        guard let getter = property.getter, !index.isOverridden(property) else { return false }
        var values = ConstantValues(index: index, file: property.file)
        values.getters = getters
        guard values.getters.insert(qualified(property.scope, property.name)).inserted else { return false }
        return check(values, getter)
    }

    // MARK: - Specs

    /// Whether `expression` is a spec that finds the same instance whenever it is evaluated.
    func isConstantSpec(_ expression: ExprSyntax) -> Bool {
        if let call = expression.as(FunctionCallExprSyntax.self) {
            // The builder of a new spec does not matter, but its key does.
            guard let types = genericArguments(ofSpec: expression) else { return isConstantSpec(applying: call) }
            return types.count < 2 && argument("key", of: call).map(isConstant) != false
        }
        guard let name = expressionName(expression) else { return false }
        guard let spec = property(expression) else {
            // One of another package is taken for a constant.
            return !index.declares(name, in: scope(of: expression))
        }
        guard !canBeWrapped(spec.declaration) else { return false }
        return spec.isStored ? spec.isConstant : inside(spec) { values, getter in values.isConstantSpec(getter) }
    }

    /// Whether `itemSpec(id)` has constant arguments and a key that follows from them.
    private func isConstantSpec(applying call: FunctionCallExprSyntax) -> Bool {
        guard let spec = property(call.calledExpression), !canBeWrapped(spec.declaration),
              !spec.isStored || spec.isConstant, !index.isOverridden(spec),
              let made = (spec.initializer ?? spec.getter)?.as(FunctionCallExprSyntax.self), let types = spec.specArguments,
              call.trailingClosure == nil else { return false }
        let known = types.dropFirst().map { index.typeName($0, in: spec.scope) ?? $0 }
        let arguments = Array(call.arguments.map(\.expression))
        // Without explicit generic arguments, the types are unknown.
        let argumentTypes = known + Array(repeating: "", count: max(0, arguments.count - known.count))
        guard zip(arguments, argumentTypes).allSatisfy({ type(of: $0, expected: $1) != nil }) else { return false }
        guard let key = argument("key", of: made), !key.is(NilLiteralExprSyntax.self) else { return true }
        guard let closure = key.as(ClosureExprSyntax.self), let value = onlyExpression(closure.statements) else { return false }
        var values = ConstantValues(index: index, file: spec.file)
        for (position, type) in argumentTypes.enumerated() { values.arguments["$\(position)"] = type }
        for (parameter, type) in zip(parameters(of: closure), argumentTypes) { values.arguments[parameter.name] = type }
        return values.isConstant(value)
    }
}

/// Types of which a key can tell all values apart.
let keyTypes: Set<String> = [
    "String", "Substring", "Character", "Bool", "Double", "Float", "Int", "Int8", "Int16", "Int32", "Int64",
    "UInt", "UInt8", "UInt16", "UInt32", "UInt64", "UUID", "URL"
]

/// Whether `declaration` has an attribute that can be a property wrapper or a
/// macro, and with it a value that is not only its own.
func canBeWrapped(_ declaration: VariableDeclSyntax) -> Bool {
    !declaration.attributes.allSatisfy { element in
        let name = element.as(AttributeSyntax.self).flatMap { typeName($0.attributeName) }
        return ["MainActor", "objc", "nonobjc", "available"].contains(name)
    }
}

/// The generic arguments of the spec that `value` makes, as written there. They are
/// empty if they are left out, and nil if `value` makes no spec.
func genericArguments(ofSpec value: ExprSyntax) -> [String]? {
    guard let call = value.as(FunctionCallExprSyntax.self) else { return nil }
    var callee = call.calledExpression
    if let member = callee.as(MemberAccessExprSyntax.self), member.declName.baseName.text == "init",
       let base = member.base { callee = base }
    guard let name = expressionName(callee), isSpec(name) else { return nil }
    return callee.as(GenericSpecializationExprSyntax.self)?.genericArgumentClause.arguments.map(\.argument.trimmedDescription) ?? []
}

extension PropertyDeclaration {
    /// The generic arguments of a spec, and nil for another property.
    var specArguments: [String]? {
        let written = (initializer ?? getter).flatMap { genericArguments(ofSpec: $0) }
        return written?.isEmpty == false ? written : type.flatMap { genericArguments(ofSpec: $0) } ?? written
    }
}

func genericArguments(ofSpec type: TypeSyntax) -> [String]? {
    if let optional = type.as(OptionalTypeSyntax.self) { return genericArguments(ofSpec: optional.wrappedType) }
    if let optional = type.as(ImplicitlyUnwrappedOptionalTypeSyntax.self) { return genericArguments(ofSpec: optional.wrappedType) }
    guard let name = typeName(type), isSpec(name) else { return nil }
    let clause = type.as(IdentifierTypeSyntax.self)?.genericArgumentClause
        ?? type.as(MemberTypeSyntax.self)?.genericArgumentClause
    return clause?.arguments.map(\.argument.trimmedDescription)
}
