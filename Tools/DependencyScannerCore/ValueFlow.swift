import SwiftSyntax

/// The outermost expression that can have the value of `node`, such as the
/// whole of `flag ? a : b` for `a`. A comparison, a member or the result of a
/// function is another value.
func outcome(of node: some SyntaxProtocol) -> Syntax {
    var value = Syntax(node)
    while let next = expression(withValueOf: value) { value = next }
    return value
}

/// The left side of the assignment that stores `value`.
func assignee(of value: Syntax) -> ExprSyntax? {
    guard let elements = value.parent?.as(ExprListSyntax.self).map(Array.init),
          elements.count > 2, elements[1].is(AssignmentExprSyntax.self),
          isResult(value, of: elements.dropFirst(2)) else { return nil }
    return elements[0]
}

private func expression(withValueOf child: Syntax) -> Syntax? {
    guard let parent = child.parent else { return nil }
    switch parent.as(SyntaxEnum.self) {
    case .awaitExpr, .expressionStmt, .forceUnwrapExpr, .ifExpr, .tryExpr, .unresolvedTernaryExpr:
        // Directly in an `if` there is only the one that follows its `else`.
        return parent
    case .labeledExpr(let element):
        // Parentheses are a tuple with one element.
        let tuple = element.parent?.parent?.as(TupleExprSyntax.self)
        return tuple?.elements.count == 1 ? tuple.map { Syntax($0) } : nil
    case .exprList(let list):
        guard !list.contains(where: { $0.is(AssignmentExprSyntax.self) }) else { return nil }
        return isResult(child, of: Array(list).dropFirst(0)) ? list.parent : nil
    case .codeBlockItem:
        // Only a branch with a single expression has a value.
        guard let items = parent.parent?.as(CodeBlockItemListSyntax.self), items.count == 1,
              let branch = items.parent else { return nil }
        if branch.is(ClosureExprSyntax.self) { return result(of: branch) }
        let choice = branch.is(SwitchCaseSyntax.self) ? branch.parent?.parent : branch.parent
        if choice?.is(SwitchExprSyntax.self) == true { return choice }
        return choice?.as(IfExprSyntax.self).flatMap { hasElse($0) ? Syntax($0) : nil }
    case .returnStmt:
        // It leaves the innermost closure, function or getter around it.
        var body = parent.parent
        while let node = body, !node.is(ClosureExprSyntax.self), !node.is(FunctionDeclSyntax.self),
              !node.is(AccessorBlockSyntax.self) { body = node.parent }
        return body.flatMap(result(of:))
    default:
        return nil
    }
}

/// Without a last `else`, `if` is a statement.
private func hasElse(_ choice: IfExprSyntax) -> Bool {
    guard case .ifExpr(let next) = choice.elseBody else { return choice.elseBody != nil }
    return hasElse(next)
}

/// The call that runs `closure` where it stands, as in `{ value }()`.
private func result(of closure: Syntax) -> Syntax? {
    guard let call = closure.parent?.as(FunctionCallExprSyntax.self),
          Syntax(call.calledExpression) == closure else { return nil }
    return Syntax(call)
}

/// Whether a sequence without assignments can have the value of `child`, one of
/// its elements: an alternative of `?:`, an operand of `??` or what `as` casts.
/// The parser leaves operators unfolded, in source order.
private func isResult(_ child: Syntax, of elements: ArraySlice<ExprSyntax>) -> Bool {
    guard let index = elements.firstIndex(where: { Syntax($0) == child }) else { return false }
    let isTernary = { (element: ExprSyntax) in element.is(UnresolvedTernaryExprSyntax.self) }
    if isTernary(elements[index]) { return true }
    // Operators before the last `?` and its `:` belong to a condition.
    let start = elements[..<index].lastIndex(where: isTernary).map { $0 + 1 } ?? elements.startIndex
    return elements[start...].allSatisfy { element in
        if let binary = element.as(BinaryOperatorExprSyntax.self) { return binary.operator.text == "??" }
        return !element.is(UnresolvedIsExprSyntax.self)
    }
}
