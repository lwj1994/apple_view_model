import SwiftSyntax

/// Where a name is declared.
enum Owner: Hashable {
    case local
    /// The name of a type, which is empty for a global declaration.
    case type(String)
    case unknown
}

/// The types that values have, as far as the sources write them down.
extension DeclarationIndex {
    /// The type of `expression`, or nil if it is unknown. The name of a type stands for that type.
    func type(of expression: ExprSyntax, file: String, depth: Int = 0) -> String? {
        let expression = content(of: expression)
        let place = scope(of: expression)
        switch expression.as(ExprSyntaxEnum.self) {
        case .superExpr:
            return place
        case .sequenceExpr(let sequence):
            // `cell as! Cell`
            let elements = Array(sequence.elements)
            guard elements.count == 3, elements[1].is(UnresolvedAsExprSyntax.self) else { return nil }
            return elements[2].as(TypeExprSyntax.self).flatMap { typeName(of: $0.type, in: place) }
        case .functionCallExpr(let call):
            // `Host()` and `Host.init()`
            var callee = call.calledExpression
            if let member = callee.as(MemberAccessExprSyntax.self), member.declName.baseName.text == "init",
               let base = member.base { callee = base }
            return expressionName(callee).flatMap { typeName(written: $0, in: place) }
        case .declReferenceExpr(let reference):
            return type(named: reference.baseName.text, at: reference, file: file, depth: depth)
        case .memberAccessExpr(let access):
            if let type = expressionName(expression).flatMap({ typeName($0, in: place) }) { return type }
            guard let base = access.base, let owner = type(of: base, file: file, depth: depth) else { return nil }
            let name = unescaped(access.declName.baseName.text)
            // `Host.self` and `Tab.home`
            if name == "self" || cases[owner]?.contains(name) == true { return owner }
            return member(name, of: owner, file: file).flatMap { type(of: $0, depth: depth) }
        default:
            return nil
        }
    }

    func type(of property: PropertyDeclaration, depth: Int = 0) -> String? {
        if let type = property.type { return typeName(of: type, in: property.scope) }
        return property.initializer.flatMap { type(of: $0, file: property.file, depth: depth + 1) }
    }

    private func type(named name: String, at node: some SyntaxProtocol, file: String, depth: Int) -> String? {
        let place = scope(of: node)
        // Code that does not compile can go round in circles.
        guard depth < 8, name != "self", name != "Self" else { return depth < 8 ? place : nil }
        switch localDeclarations(of: name, at: node).first {
        case .value(let value):
            if let type = value.type { return typeName(of: type, in: place) }
            return value.initializer.flatMap { type(of: $0, file: file, depth: depth + 1) }
        case .unwrapped(let condition):
            if let type = condition.typeAnnotation?.type { return typeName(of: type, in: place) }
            guard let value = condition.initializer?.value else {
                return type(named: name, at: condition, file: file, depth: depth + 1)
            }
            return type(of: value, file: file, depth: depth + 1)
        case .element: return nil
        case nil: break
        }
        // `$host` projects `host`.
        let name = String(unescaped(name).drop { $0 == "$" })
        guard let property = property(name, in: place, file: file) else { return typeName(written: name, in: place) }
        return type(of: property, depth: depth)
    }

    /// The type that `name` means in an expression, where it could also be a function.
    private func typeName(written name: String, in scope: String) -> String? {
        if let declared = typeName(name, in: scope) { return declared }
        return name.split(separator: ".").last?.first?.isUppercase == true && !isPlaceholder(name) ? name : nil
    }

    /// An imported type has the name that is written there.
    func typeName(of type: TypeSyntax, in scope: String) -> String? {
        guard let name = nominalTypeName(type), !isPlaceholder(name) else { return nil }
        return typeName(name, in: scope) ?? name
    }

    /// Whether `name` can stand for another type, depending on where it is used.
    func isPlaceholder(_ name: String) -> Bool { name.split(separator: ".").contains { placeholders.contains(String($0)) } }

    func owner(of reference: DeclReferenceExprSyntax, file: String) -> Owner {
        if let component = reference.parent?.as(KeyPathPropertyComponentSyntax.self) {
            // `\Host.child`. What follows the first component is not looked up.
            let place = component.parent
            guard let path = place?.parent?.parent?.as(KeyPathExprSyntax.self), let root = path.root,
                  path.components.first.map({ Syntax($0) }) == place,
                  let type = typeName(of: root, in: scope(of: path)) else { return .unknown }
            return .type(type)
        }
        if let access = reference.parent?.as(MemberAccessExprSyntax.self), access.declName.id == reference.id {
            return access.base.flatMap { type(of: $0, file: file) }.map(Owner.type) ?? .unknown
        }
        let name = reference.baseName.text
        return isLocalName(name, at: reference) ? .local : .type(owner(of: unescaped(name), in: scope(of: reference)))
    }
}

/// `expression` without `try`, `await`, `!`, `?` and parentheses.
func content(of expression: ExprSyntax) -> ExprSyntax {
    switch expression.as(ExprSyntaxEnum.self) {
    case .awaitExpr(let node): return content(of: node.expression)
    case .forceUnwrapExpr(let node): return content(of: node.expression)
    case .optionalChainingExpr(let node): return content(of: node.expression)
    case .tryExpr(let node): return content(of: node.expression)
    case .tupleExpr(let node) where node.elements.count == 1: return content(of: node.elements.first!.expression)
    default: return expression
    }
}

/// `name` without the backticks that it needs in some places but not in others.
func unescaped(_ name: String) -> String { name.filter { $0 != "`" } }
