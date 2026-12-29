import SwiftSyntax

/// What a fix has to know about the whole package. A scan without fixes needs none of it.
final class PackageContext {
    let index: DeclarationIndex
    private let files: [ParsedFile]
    private(set) lazy var uses = PropertyUses(files: files, index: index)
    private(set) lazy var keys = KeyNames(files: files, index: index)

    init(files: [ParsedFile], index: DeclarationIndex) {
        self.files = files
        self.index = index
    }
}

extension UsageVisitor {
    /// `lazy var child = binding.read(spec)` becomes `var child: Child { binding.read(spec) }`.
    /// Needs a type from the annotation or the spec's explicit generic argument.
    /// Before, the property got its value on the first access and kept it. So every
    /// access has to find the same instance, and there can be none after disposal.
    func cachedFix(_ call: FunctionCallExprSyntax) -> ViewModelLintEdit? {
        guard let package,
              let initializer = call.parent?.as(InitializerClauseSyntax.self),
              let binding = initializer.parent?.as(PatternBindingSyntax.self), binding.accessorBlock == nil,
              let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier,
              let declaration = binding.parent?.parent?.as(VariableDeclSyntax.self), declaration.bindings.count == 1,
              canBeComputed(declaration), findsOneInstance(call, package),
              let property = package.index.properties[qualified(scope(of: declaration), unescaped(name.text))]?
                  .first(where: { $0.declaration.id == declaration.id }),
              canBeResolvedAnytime(property, with: call, package) else { return nil }
        var changes: [Change] = []
        for modifier in declaration.modifiers where modifier.name.text == "lazy" || modifier.detail != nil {
            let spaces = modifier.trailingTrivia.pieces.prefix(while: \.isSpaceOrTab).reduce(0) { $0 + $1.sourceLength.utf8Length }
            changes.append(Change(start: modifier.positionAfterSkippingLeadingTrivia.utf8Offset,
                                  end: modifier.endPositionBeforeTrailingTrivia.utf8Offset + spaces, text: ""))
        }
        changes.append(Change(replacing: declaration.bindingSpecifier, with: "var"))
        if let type = binding.typeAnnotation?.type {
            guard isReference(type, package) else { return nil }
        } else {
            guard let type = resolvedType(call, package) else { return nil }
            changes.append(Change(after: name, inserting: ": \(type)"))
        }
        changes.append(Change(replacing: initializer.equal, with: "{"))
        changes.append(Change(after: initializer.value, inserting: " }"))
        return edit(declaration, changes)
    }

    /// Whether a getter can replace `declaration`. A property that is not lazy gets
    /// its value together with its object, and a struct with one has it as a part of
    /// its value. A property wrapper needs storage, and other attributes are unknown.
    private func canBeComputed(_ declaration: VariableDeclSyntax) -> Bool {
        var owner = Syntax(declaration)
        while let parent = owner.parent, scopeName(owner) == nil { owner = parent }
        let names = declaration.modifiers.filter { $0.detail == nil }.map(\.name.text)
        guard scopeName(owner) == nil || names.contains("static") || names.contains("class")
                || names.contains("lazy") && owner.is(ClassDeclSyntax.self) else { return false }
        let modifiers = ["lazy", "static", "class", "final", "override", "dynamic",
                         "private", "fileprivate", "internal", "package", "public", "open"]
        return !canBeWrapped(declaration) && declaration.modifiers.allSatisfy { modifier in
            // A getter has no setter whose access `private(set)` could limit.
            modifiers.contains(modifier.name.text) && ["set", nil].contains(modifier.detail?.detail.text)
        }
    }

    private func findsOneInstance(_ call: FunctionCallExprSyntax, _ package: PackageContext) -> Bool {
        guard resolvingBinding(call) != nil, call.arguments.count == 1, let spec = call.arguments.first?.expression else { return false }
        return ConstantValues(index: package.index, file: file.path).isConstantSpec(spec)
    }

    /// Whether `property` can be resolved with `call` whenever something uses it, and nothing sets it.
    private func canBeResolvedAnytime(_ property: PropertyDeclaration, with call: FunctionCallExprSyntax,
                                      _ package: PackageContext) -> Bool {
        let receiver = call.calledExpression.as(MemberAccessExprSyntax.self)!.base!
        var isOwnedByViewModel = false
        if let binding = ConstantValues(index: package.index, file: file.path).property(receiver) {
            guard binding.isStored, !canBeWrapped(binding.declaration), !package.index.isOverridden(binding),
                  !package.uses.has(.set, binding), !package.uses.has(.dispose, binding) else { return false }
        } else {
            guard ["viewModelBinding", "self.viewModelBinding"].contains(resolvingBinding(call)) else { return false }
            isOwnedByViewModel = package.index.canBeViewModel(property.scope)
        }
        return !package.uses.has(.set, property)
            && (property.isStatic || property.scope.isEmpty || !package.uses.isUsedLate(property, inViewModel: isOwnedByViewModel))
    }

    /// Whether `type` works the same for a getter. It has to be complete, because
    /// only an initial value completes `Page` to `Page<Item>`. And a value of a
    /// protocol that structs can adopt might be changed in place.
    private func isReference(_ type: TypeSyntax, _ package: PackageContext) -> Bool {
        guard let name = nominalTypeName(type) else { return false }
        guard let declared = package.index.resolveType(name, scope: scope(of: type), file: file.path) else {
            return !type.tokens(viewMode: .sourceAccurate).contains { ["any", "some"].contains($0.text) }
        }
        guard declared.kind == .protocol else { return !declared.isGeneric || type.trimmedDescription.contains("<") }
        return package.index.isClassBound(declared.name)
            || package.index.lineage(of: declared.name).allSatisfy { !package.index.mutable.contains($0) }
    }

    /// The explicit ViewModel type of the spec that `call` reads, if it has the same
    /// meaning at the property.
    private func resolvedType(_ call: FunctionCallExprSyntax, _ package: PackageContext) -> String? {
        guard let argument = call.arguments.first?.expression else { return nil }
        if let inline = genericArguments(ofSpec: argument)?.first { return inline }
        let reference = argument.as(FunctionCallExprSyntax.self)?.calledExpression ?? argument
        // The type of `Specs<Home>.spec` can depend on `Home`.
        guard let name = expressionName(reference), !reference.trimmedDescription.contains("<"),
              let spec = index.resolveValue(name, scope: scope(of: call), file: file.path),
              let type = spec.specArguments?.first else { return nil }
        return nameable(type, from: spec, at: call, package)
    }

    /// How to write `type`, as it stands at `spec`, at `node`.
    private func nameable(_ type: String, from spec: PropertyDeclaration, at node: some SyntaxProtocol,
                          _ package: PackageContext) -> String? {
        let place = scope(of: node)
        if spec.scope == place { return type }
        if let declared = index.resolveType(type, scope: spec.scope, file: spec.file) {
            return [type, declared.name].first {
                !package.index.isPlaceholder($0) && index.resolveType($0, scope: place, file: file.path)?.id == declared.id
            }
        }
        // An imported type, or one with generic arguments. Its names mean the same
        // here if they are visible everywhere and nothing in between has them too.
        let names = type.split { !$0.isLetter && !$0.isNumber && !"_.".contains($0) }.map(String.init)
        return spec.scope.isEmpty && names.allSatisfy { name in
            !package.index.isPlaceholder(name) && index.resolveType(name, scope: place, file: file.path)?.id
                == index.resolveType(name, scope: "", file: spec.file)?.id
        } ? type : nil
    }

    // MARK: - Keys

    /// Adds a key named after the spec's variable, or replaces a literal nil key.
    /// With an equal key, two specs of one type would share an instance, so each
    /// gets a name of its own. The key of an argument spec holds its arguments.
    func keyFix(_ call: FunctionCallExprSyntax) -> ViewModelLintEdit? {
        // Both follow the key in every initializer.
        let next = call.arguments.first { ["tag", "aliveForever"].contains($0.label?.text) }
        let existing = argument("key", of: call)
        guard let package, existing != nil || next != nil, !usesItsScope(call, package),
              let key = newKey(call, package) else { return nil }
        if let existing { return edit(existing, [Change(replacing: existing, with: key)]) }
        return next.map { insertion(of: "key: \(key)", before: $0) }
    }

    private func newKey(_ call: FunctionCallExprSyntax, _ package: PackageContext) -> String? {
        guard let spec = specName(call) else { return nil }
        let arity = spec.hasSuffix("Spec") ? 0 : spec.last?.wholeNumberValue ?? 1
        let types = specArguments(of: call)?.dropFirst() ?? []
        guard arity == 0 || types.count == arity, types.allSatisfy({ type in
            keyTypes.contains(type) && index.resolveType(type, scope: scope(of: call), file: file.path) == nil
        }) else { return nil }
        let name = package.keys.unique(keyBase(call), type: viewModelName(call, package.index), hasArgument: arity == 1)
        switch arity {
        case 0: return "\"\(name)\""
        case 1: return "{ \"\(name)-\\($0)\" }"
        default:
            // A joined string could not tell ("a-b", "c") and ("a", "b-c") apart.
            let arguments = (0..<arity).map { "$\($0)" }.joined(separator: ", ")
            return "{ [\"\(name)\", \(arguments)] as [AnyHashable] }"
        }
    }

    /// Keeps one argument per line when the call is laid out that way, and the
    /// comments above `next` with it.
    private func insertion(of argument: String, before next: LabeledExprSyntax) -> ViewModelLintEdit {
        let trivia = next.leadingTrivia.pieces
        guard let newline = trivia.firstIndex(where: \.isNewline) else {
            return ViewModelLintEdit(offset: next.positionAfterSkippingLeadingTrivia.utf8Offset, length: 0,
                                     replacement: argument + ", ")
        }
        let line = trivia[newline...].prefix(while: \.isWhitespace)
        let indent = line.suffix(from: line.lastIndex(where: \.isNewline)! + 1)
        let offset = trivia[..<line.endIndex].reduce(next.position.utf8Offset) { $0 + $1.sourceLength.utf8Length }
        // A line break is one character, also on Windows.
        let lineBreak = Trivia(pieces: [trivia[newline]]).description.prefix(1)
        return ViewModelLintEdit(offset: offset, length: 0,
                                 replacement: argument + "," + lineBreak + Trivia(pieces: indent).description)
    }

    private func keyBase(_ call: FunctionCallExprSyntax) -> String {
        let binding = call.parent?.as(InitializerClauseSyntax.self)?.parent?.as(PatternBindingSyntax.self)
        if let name = binding?.pattern.as(IdentifierPatternSyntax.self)?.identifier.text {
            // Without the backticks of an escaped name and a leading underscore.
            let plain = name.filter { $0.isLetter || $0.isNumber || $0 == "_" }.drop { $0 == "_" }
            let trimmed = plain.hasSuffix("Spec") ? plain.dropLast(4) : plain
            if !trimmed.isEmpty { return String(trimmed) }
        }
        guard let type = specArguments(of: call)?.first, let first = type.first else { return "viewModel" }
        return first.lowercased() + type.dropFirst().prefix { $0.isLetter || $0.isNumber }
    }

    /// The name of the ViewModel type that `call` specifies, without its scope.
    fileprivate func viewModelName(_ call: FunctionCallExprSyntax, _ index: DeclarationIndex) -> String? {
        let type = specArguments(of: call)?.first ?? specConstruction(ExprSyntax(call))
        guard let name = type?.prefix(while: { $0 != "<" }).split(separator: ".").last.map(String.init) else { return nil }
        // Neither a function that a builder calls nor an alias is the name of a type.
        return name.first?.isUppercase == true && !index.isPlaceholder(name) ? name : nil
    }

    /// Whether `spec` uses a local value, a parameter, an instance member or a
    /// generic type. One key could not tell apart what it takes from there, so all
    /// of its values would share the first instance. An unknown name counts as one
    /// of those, and so does one that a closure in `spec` declares again. A subclass,
    /// an adopting type or another generic argument can also change a static member.
    private func usesItsScope(_ spec: FunctionCallExprSyntax, _ package: PackageContext) -> Bool {
        let isInstance = isInstanceContext(spec)
        guard isInstance || isLocal(spec) else { return false }
        let place = scope(of: spec)
        let isShared = package.index.isShared(place)
        var member = Syntax(spec)
        while let parent = member.parent, !parent.is(MemberBlockItemSyntax.self) { member = parent }
        let around = NameVisitor(skipping: spec.id)
        around.walk(member)
        let inside = NameVisitor()
        inside.walk(spec.calledExpression)
        inside.walk(spec.arguments)
        for closure in [spec.trailingClosure].compactMap({ $0 }) { inside.walk(closure) }
        inside.walk(spec.additionalTrailingClosures)
        return inside.used.contains { name in
            if around.declared.contains(name) { return true }
            if name.first?.isUppercase == true { return name == "Self" || package.index.isPlaceholder(name) }
            guard let value = package.index.property(unescaped(name), in: place, file: file.path) else {
                return !inside.declared.contains(name)
            }
            return !value.scope.isEmpty && (isInstance || isShared || value.has("class"))
        }
    }

    /// The generic arguments of the spec that `call` makes, as written there or
    /// in the annotation of its variable.
    private func specArguments(of call: FunctionCallExprSyntax) -> [String]? {
        if let arguments = genericArguments(ofSpec: ExprSyntax(call)), !arguments.isEmpty { return arguments }
        let binding = call.parent?.as(InitializerClauseSyntax.self)?.parent?.as(PatternBindingSyntax.self)
        return binding?.typeAnnotation.flatMap { genericArguments(ofSpec: $0.type) }
    }

    /// One edit of `node` that makes all of `changes`, which are in source order.
    private func edit(_ node: some SyntaxProtocol, _ changes: [Change]) -> ViewModelLintEdit {
        let source = Array(node.description.utf8)
        let origin = node.position.utf8Offset
        var text: [UInt8] = []
        var position = changes[0].start
        for change in changes {
            text += source[(position - origin)..<(change.start - origin)]
            text += Array(change.text.utf8)
            position = change.end
        }
        return ViewModelLintEdit(offset: changes[0].start, length: position - changes[0].start,
                                 replacement: String(decoding: text, as: UTF8.self))
    }
}

private struct Change {
    let start: Int
    let end: Int
    let text: String

    init(start: Int, end: Int, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }

    init(replacing node: some SyntaxProtocol, with text: String) {
        self.init(start: node.positionAfterSkippingLeadingTrivia.utf8Offset,
                  end: node.endPositionBeforeTrailingTrivia.utf8Offset, text: text)
    }

    init(after node: some SyntaxProtocol, inserting text: String) {
        let end = node.endPositionBeforeTrailingTrivia.utf8Offset
        self.init(start: end, end: end, text: text)
    }
}

/// The names that a key can already have, with the types of the ViewModels that it is a key of.
final class KeyNames {
    private var types: [String: [String?]]

    init(files: [ParsedFile], index: DeclarationIndex) {
        // `enum Keys: String { case auth }` has a string without quotes, and `"\(Tab.auth)"` is one as well.
        let cases = index.cases.filter { type, _ in index.types[type]?.contains { $0.bases.contains("CodingKey") } != true }
        types = Dictionary(uniqueKeysWithValues: Set(cases.values.joined()).map { ($0, [nil]) })
        for file in files {
            let visitor = KeyVisitor(usage: UsageVisitor(file: file, index: index, configuration: .init()))
            visitor.walk(file.tree)
            for (type, name) in visitor.names { types[name, default: []].append(type) }
        }
    }

    /// `base`, or with a number the first name after it that no other key of
    /// `type` has. A type that is not known can be any type. With an argument,
    /// `user` gives `user-1`, so no other key may start like that either.
    func unique(_ base: String, type: String?, hasArgument: Bool) -> String {
        let isTaken = { (types: [String?]) in type == nil || types.contains(nil) || types.contains(type) }
        var name = base
        var number = 2
        while types[name].map(isTaken) == true
                || hasArgument && types.contains(where: { $0.key.hasPrefix(name + "-") && isTaken($0.value) }) {
            name = "\(base)\(number)"
            number += 1
        }
        types[name, default: []].append(type)
        return name
    }
}

/// Any string can be a key, for example the constant that a spec uses or one that
/// a factory returns. Only in the key of a spec its type is known.
private final class KeyVisitor: SyntaxVisitor {
    let usage: UsageVisitor
    var names: [(type: String?, name: String)] = []

    init(usage: UsageVisitor) {
        self.usage = usage
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: StringSegmentSyntax) -> SyntaxVisitorContinueKind {
        let text = node.content.text
        // The name of `"user-\(id)"` is `user`.
        names.append((viewModelName(around: node), text.hasSuffix("-") ? String(text.dropLast()) : text))
        return .skipChildren
    }

    /// `#function` is the name of the property around it.
    override func visit(_ node: MacroExpansionExprSyntax) -> SyntaxVisitorContinueKind {
        for parent in ancestors(of: Syntax(node)) where node.macroName.text == "function" {
            guard let property = parent.as(PatternBindingSyntax.self)?.pattern.as(IdentifierPatternSyntax.self) else { continue }
            names.append((nil, unescaped(property.identifier.text)))
        }
        return .visitChildren
    }

    /// The ViewModel type of the spec that has `string` in its key.
    private func viewModelName(around string: StringSegmentSyntax) -> String? {
        var ancestor = string.parent
        while let node = ancestor {
            let label = node.as(LabeledExprSyntax.self)?.label ?? node.as(MultipleTrailingClosureElementSyntax.self)?.label
            if label?.text == "key", let call = node.parent?.parent?.as(FunctionCallExprSyntax.self),
               usage.specName(call) != nil { return usage.viewModelName(call, usage.index) }
            ancestor = node.parent
        }
        return nil
    }
}
