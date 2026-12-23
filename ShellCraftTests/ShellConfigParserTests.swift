import AppKit
import XCTest
@testable import ShellCraft

private actor SweepSearchFixture {
    private var pending: [String: CheckedContinuation<[HomebrewPackage], Error>] = [:]
    private var waiting: [String: CheckedContinuation<Void, Never>] = [:]

    func run(_ query: String) async throws -> [HomebrewPackage] {
        try await withCheckedThrowingContinuation { continuation in
            pending[query] = continuation
            waiting.removeValue(forKey: query)?.resume()
        }
    }

    func waitForRequest(_ query: String) async {
        if pending[query] != nil { return }
        await withCheckedContinuation { waiting[query] = $0 }
    }

    func finish(_ query: String) {
        pending.removeValue(forKey: query)?.resume(returning: [HomebrewPackage(name: query)])
    }
}

final class ShellConfigParserTests: XCTestCase {

    @MainActor func testFunctionDelimiterLineCommandsSurviveRenameExportAndImport() throws {
        let content = "sample() { printf '%s' first;\n  printf '%s' second; } # ignored }\n"
        let expectedBody = " printf '%s' first;\n  printf '%s' second; "
        let url = try fixture(content)
        let model = ShellFunctionsViewModel(files: [url.path])
        model.load()
        var function = try XCTUnwrap(model.functions.first)
        XCTAssertEqual(function.body, expectedBody)
        function.name = "renamed"
        model.update(function)
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.functions.first?.body, expectedBody)
        let exported = model.exportData()
        let imported = ShellFunctionsViewModel(files: [url.path])
        imported.applyImport(exported)
        XCTAssertEqual(imported.functions.first?.body, expectedBody)
        let script = try fixture(exported + "\nrenamed\n")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", script.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(String(data: data, encoding: .utf8), "firstsecond")
    }

    func testLiteralBracketParameterDefaultDoesNotHideFollowingDefinitions() throws {
        let url = try fixture("sample() {\n  print -r -- ${missing:-[}\n}\nexport OUTSIDE=sample\nalias outside='echo outside'\nfollowing() { echo following; }\n")
        let config = try ShellConfigParser.parseSingleFile(url.path)
        XCTAssertEqual(config.functions.map(\.name), ["sample", "following"])
        XCTAssertEqual(config.aliases.map(\.name), ["outside"])
        XCTAssertEqual(config.environmentVariables.map(\.key), ["OUTSIDE"])
    }

    @MainActor func testImportPreviewUsesEffectiveUnsavedAssignments() throws {
        let url = try fixture()
        let model = EnvVarsViewModel(files: [url.path])
        model.add(key: "SAMPLE", value: "value")
        XCTAssertEqual(model.previewImport(model.exportData()).unchangedCount, 1)
        XCTAssertTrue(model.previewImport(model.exportData()).updatedItems.isEmpty)
        var variable = try XCTUnwrap(model.variables.first)
        variable.value = "edited"
        model.update(variable)
        XCTAssertEqual(model.previewImport(model.exportData()).unchangedCount, 1)
        model.applyImport("export SAMPLE='$HOME'")
        XCTAssertEqual(model.previewImport("export SAMPLE=\"$HOME\"").updatedItems, ["SAMPLE"])
    }

    func testKeychainServiceEditDeclinesUnparsedLookupWithoutReplacingAccount() throws {
        let original = "$(security find-generic-password -a 'demo-account' -w)"
        XCTAssertThrowsError(try ShellConfigWriter.editedKeychainLookup(service: "demo/new", originalService: "demo/old", originalLookup: original))
        XCTAssertEqual(try ShellConfigWriter.editedKeychainLookup(service: "demo/old", originalService: "demo/old", originalLookup: original), original)
    }

    @MainActor func testEnvironmentEditorDraftPreviewMatchesRetainedAndEditedSave() throws {
        let url = try fixture("export SAMPLE='$HOME'\n")
        let model = EnvVarsViewModel(files: [url.path])
        model.load()
        let original = try XCTUnwrap(model.variables.first)
        var draft = original.updating(key: "RENAMED", value: original.value, isKeychainDerived: false)
        XCTAssertEqual(draft.serializedLine, "export RENAMED='$HOME'")
        model.update(draft)
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains(draft.serializedLine))
        draft = try XCTUnwrap(model.variables.first).updating(key: "RENAMED", value: "prefix $HOME", isKeychainDerived: false)
        XCTAssertEqual(draft.serializedLine, "export RENAMED=\"prefix $HOME\"")
        model.update(draft)
        model.save()
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains(draft.serializedLine))
    }

    @MainActor func testEnvironmentEditsPreserveExistingShellExpressions() throws {
        let original = "export CACHE=~/cache/$(printf host)\nexport OTHER='old'\n"
        let url = try fixture(original)
        let model = EnvVarsViewModel(files: [url.path])
        model.load()
        var other = model.variables[1]
        other.value = "new"
        model.update(other)
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).hasPrefix("export CACHE=~/cache/$(printf host)\n"))
        var cache = try XCTUnwrap(model.variables.first)
        cache.key = "RENAMED"
        model.update(cache)
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("export RENAMED=~/cache/$(printf host)\n"))
        XCTAssertTrue(model.exportData().contains("export RENAMED=~/cache/$(printf host)\n"))
        cache = try XCTUnwrap(model.variables.first)
        cache.value = " $(printf value) "
        model.update(cache)
        model.save()
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("export RENAMED=\" $(printf value) \""))
    }

    func testDollarQuotedStringDoesNotHideFollowingFunction() throws {
        let content = ["sample() {", #"  print $'can\'t'"#, "}", "following() { echo following; }"].joined(separator: "\n")
        let url = try fixture(content)
        XCTAssertEqual(try ShellConfigParser.parseSingleFile(url.path).functions.map(\.name), ["sample", "following"])
    }

    func testRejectedFunctionBodyIsNotTopLevelConfiguration() throws {
        let root = try fixture()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let sourced = root.appendingPathComponent("sourced")
        try "alias hidden='echo hidden'".write(to: sourced, atomically: true, encoding: .utf8)
        let configURL = root.appendingPathComponent("config")
        let content = "broken() {\nif true; then\nexport INSIDE=sample\nalias internal='echo internal'\nsource '\(sourced.path)'\n}\nexport OUTSIDE=sample\nfollowing() { echo following; }\n"
        try content.write(to: configURL, atomically: true, encoding: .utf8)
        let config = try ShellConfigParser.parseSingleFile(configURL.path)
        XCTAssertEqual(config.environmentVariables.map(\.key), ["OUTSIDE"])
        XCTAssertTrue(config.aliases.isEmpty)
        XCTAssertNil(config.rawLines[sourced.path])
        XCTAssertEqual(config.functions.map(\.name), ["following"])
    }

    @MainActor func testAliasCategoryOnlyChangeRoundTripsThroughViewModels() throws {
        let sourceURL = try fixture("alias sample='echo sample'\n")
        let source = ShellAliasesViewModel(files: [sourceURL.path])
        source.load()
        var alias = try XCTUnwrap(source.aliases.first)
        alias.category = .network
        source.update(alias)
        let exported = source.exportData()
        XCTAssertTrue(exported.contains("# shellcraft-category: Network"))
        let targetURL = try fixture("alias sample='echo sample'\n")
        let target = ShellAliasesViewModel(files: [targetURL.path])
        target.load()
        let preview = target.previewImport(exported)
        XCTAssertEqual(preview.updatedItems, ["sample"])
        XCTAssertEqual(preview.unchangedCount, 0)
        target.applyImport(exported)
        XCTAssertEqual(target.aliases.first?.category, .network)
        target.save()
        XCTAssertNil(target.errorMessage)
        let reloaded = ShellAliasesViewModel(files: [targetURL.path])
        reloaded.load()
        XCTAssertEqual(reloaded.aliases.first?.category, .network)
    }

    @MainActor func testExplicitGeneralCategoryIsDistinctFromAutomaticInference() throws {
        XCTAssertEqual(AliasCategory.resolved(selection: nil, name: "sample", expansion: "git status"), .git)
        let selected = AliasCategory.resolved(selection: .general, name: "sample", expansion: "git status")
        XCTAssertEqual(selected, .general)
        let url = try fixture()
        let model = ShellAliasesViewModel(files: [url.path])
        model.add(name: "sample", expansion: "git status", category: selected)
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.aliases.first?.category, .general)
        XCTAssertTrue(model.exportData().contains("# shellcraft-category: General"))
    }

    @MainActor func testFunctionDescriptionPlanPreservesHeadingsAndHandlesClear() throws {
        let url = try fixture("## heading\nfirst() { echo first; }\nsecond() { echo second; }\n")
        let model = ShellFunctionsViewModel(files: [url.path])
        model.load()
        var second = model.functions[1]
        second.description = "Second description"
        second.body = "echo changed\necho again"
        model.update(second)
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).hasPrefix("## heading\nfirst() { echo first; }"))
        XCTAssertEqual(model.functions.last?.description, "Second description")
        second = try XCTUnwrap(model.functions.last)
        second.description = ""
        model.update(second)
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("# Second description"))
        XCTAssertEqual(model.functions.last?.body, "echo changed\necho again")
    }

    @MainActor func testEnvironmentImportRetainsQuotedAndUnquotedExpressionSyntax() throws {
        let url = try fixture()
        let model = EnvVarsViewModel(files: [url.path])
        let input = "export EXPANDED=~/cache/$(printf host)\nexport LITERAL='~/cache/$(printf host)'\n"
        model.applyImport(input)
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.exportData().contains(input))
        XCTAssertEqual(model.previewImport(input).unchangedCount, 2)
        let changedQuote = "export EXPANDED='~/cache/$(printf host)'"
        XCTAssertEqual(model.previewImport(changedQuote).updatedItems, ["EXPANDED"])
    }

    @MainActor func testKeychainRenameExportMatchesSave() throws {
        let expression = "$(security find-generic-password -s 'demo/service' -a 'demo-account' -w)"
        let url = try fixture("export FIRST=\(expression)\n")
        let model = EnvVarsViewModel(files: [url.path])
        model.load()
        var variable = try XCTUnwrap(model.variables.first)
        variable.key = "SECOND"
        model.update(variable)
        let expected = "export SECOND=\(expression)"
        XCTAssertTrue(model.exportData().contains(expected))
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains(expected))
    }

    func testKeychainServiceIsEncodedAsOneShellArgument() {
        let line = ShellConfigWriter.generateKeychainExportLine(key: "SAMPLE", keychainService: "sample's service")
        XCTAssertTrue(line.contains("-s " + "sample's service".singleQuoted + " -a"))
    }

    @MainActor func testEditedKeychainLookupExportsExactlyWhatSaveWrites() throws {
        let url = try fixture("export SAMPLE=$(security find-generic-password -s 'demo/old' -a 'demo-account' -w)\n")
        let model = EnvVarsViewModel(files: [url.path])
        model.load()
        var variable = try XCTUnwrap(model.variables.first)
        let edited = "$(security find-generic-password -s 'demo/new' -a 'demo-account' -w)"
        variable.value = edited
        model.update(variable)
        let expected = "export SAMPLE=\(edited)"
        XCTAssertTrue(model.exportData().contains(expected))
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains(expected))
    }

    @MainActor func testFunctionDescriptionCannotOverwriteDisabledAlias() throws {
        let disabled = "# alias preserved='echo preserved'"
        let url = try fixture(disabled + "\nsample() { echo sample; }\n")
        let model = ShellFunctionsViewModel(files: [url.path])
        model.load()
        var function = try XCTUnwrap(model.functions.first)
        XCTAssertEqual(function.description, "")
        function.description = "Updated description"
        model.update(function)
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).hasPrefix(disabled + "\n# Updated description\n"))
        function = try XCTUnwrap(model.functions.first)
        function.description = ""
        model.update(function)
        model.save()
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).hasPrefix(disabled + "\n"))
        XCTAssertEqual(try ShellConfigParser.parseSingleFile(url.path).aliases.first?.name, "preserved")
    }

    func testArraySubscriptShiftDoesNotHideTopLevelDefinitions() throws {
        for expression in ["${items[1<<1]}", "${=items[1<<1]}", "${(s.:.)items[1<<1]}"] {
            let content = "sample() {\n  print \(expression)\n}\nexport OUTSIDE=sample\nalias outside='echo outside'\nfollowing() { echo following; }\n"
            let url = try fixture(content)
            let config = try ShellConfigParser.parseSingleFile(url.path)
            XCTAssertEqual(config.functions.map(\.name), ["sample", "following"], expression)
            XCTAssertEqual(config.aliases.map(\.name), ["outside"], expression)
            XCTAssertEqual(config.environmentVariables.map(\.key), ["OUTSIDE"], expression)
        }
    }

    @MainActor func testMultilineQuotedBodyRetainsLiteralIndentationOnRenameAndExport() throws {
        let body = "  printf '%s' 'first\n  second'"
        let block = ShellConfigWriter.generateFunctionBlock(name: "sample", body: body)
        let url = try fixture(block)
        let model = ShellFunctionsViewModel(files: [url.path])
        model.load()
        var function = try XCTUnwrap(model.functions.first)
        XCTAssertEqual(function.body, body)
        function.name = "renamed"
        model.update(function)
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.functions.first?.body, body)
        XCTAssertTrue(model.exportData().contains(body))
        let imported = ShellFunctionsViewModel(files: [url.path])
        imported.applyImport(model.exportData())
        XCTAssertEqual(imported.functions.first?.body, body)
        let script = try fixture(model.exportData() + "\nrenamed\n")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", script.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let result = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(String(data: result, encoding: .utf8), "first\n  second")
    }

    @MainActor func testUnmarkedAliasKeepsAutomaticInferenceWhenEdited() throws {
        let url = try fixture("alias sample='echo sample'\n")
        let model = ShellAliasesViewModel(files: [url.path])
        model.load()
        var alias = try XCTUnwrap(model.aliases.first)
        XCTAssertNil(alias.categoryOverride)
        alias.expansion = "git status"
        model.update(alias)
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.aliases.first?.categoryOverride)
        XCTAssertEqual(model.aliases.first?.category, .git)
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("shellcraft-category"))
    }

    @MainActor func testExplicitCategoryMatchingInferenceStaysExplicit() throws {
        let url = try fixture()
        let model = ShellAliasesViewModel(files: [url.path])
        model.add(name: "sample", expansion: "git status", category: .git)
        model.save()
        XCTAssertNil(model.errorMessage)
        var alias = try XCTUnwrap(model.aliases.first)
        XCTAssertEqual(alias.categoryOverride, .git)
        alias.expansion = "echo sample"
        model.update(alias)
        model.save()
        XCTAssertEqual(model.aliases.first?.category, .git)
        XCTAssertEqual(model.aliases.first?.categoryOverride, .git)
    }

    func testKeychainEditorPreservesAccountAndSafelyReplacesService() throws {
        let original = "$(security find-generic-password -a 'demo-account' -s 'demo/old' -w)"
        XCTAssertEqual(ShellLineParser.keychainServiceArgument(in: original)?.name, "demo/old")
        XCTAssertEqual(try ShellConfigWriter.editedKeychainLookup(service: "demo/old", originalService: "demo/old", originalLookup: original), original)
        let edited = try ShellConfigWriter.editedKeychainLookup(service: " sample's service ", originalService: "demo/old", originalLookup: original)
        XCTAssertTrue(edited.contains("-a 'demo-account'"))
        XCTAssertEqual(ShellLineParser.keychainServiceArgument(in: edited)?.name, " sample's service ")
        let script = try fixture("export SAMPLE=\(edited)\n")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", "-n", script.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func fixture(_ content: String? = nil) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("shellcraft-test-" + UUID().uuidString)
        if let content { try content.write(to: url, atomically: true, encoding: .utf8) }
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(atPath: BackupService.backupRoot + "/" + url.lastPathComponent)
        }
        return url
    }

    @MainActor func testAliasSaveCreatesMissingFileAndDeletesLastEntry() throws {
        let url = try fixture()
        let model = ShellAliasesViewModel(files: [url.path])
        model.load()
        model.add(name: "sample", expansion: "echo sample", category: .network, isEnabled: false)
        XCTAssertEqual(model.aliases[0].sourceFile, url.path)
        guard model.aliases[0].sourceFile == url.path else { return }
        XCTAssertEqual(model.aliases[0].category, .network)
        XCTAssertFalse(model.aliases[0].isEnabled)
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.aliases.first?.category, .network)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("# alias sample="))
        XCTAssertFalse(model.hasUnsavedChanges)
        model.delete(try XCTUnwrap(model.aliases.first))
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("alias sample="))
    }

    @MainActor func testFunctionSaveCreatesMissingFileAndDeletesLastEntry() throws {
        let url = try fixture()
        let model = ShellFunctionsViewModel(files: [url.path])
        model.load()
        model.add(name: "sample", body: "echo sample")
        XCTAssertEqual(model.functions[0].sourceFile, url.path)
        guard model.functions[0].sourceFile == url.path else { return }
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.functions.first?.body, "echo sample")
        XCTAssertFalse(model.hasUnsavedChanges)
        model.delete(try XCTUnwrap(model.functions.first))
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("sample()"))
    }

    @MainActor func testEnvSaveCreatesMissingFileAndDeletesLastEntry() throws {
        let url = try fixture()
        let model = EnvVarsViewModel(files: [url.path])
        model.load()
        model.add(key: "SAMPLE", value: " sample ")
        XCTAssertEqual(model.variables[0].sourceFile, url.path)
        guard model.variables[0].sourceFile == url.path else { return }
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.variables.first?.value, " sample ")
        XCTAssertFalse(model.hasUnsavedChanges)
        model.delete(try XCTUnwrap(model.variables.first))
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("SAMPLE="))
    }

    @MainActor func testFailedSavesRetainDirtyState() throws {
        let directory = try fixture()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let alias = ShellAliasesViewModel(files: [directory.path])
        alias.add(name: "sample", expansion: "echo sample")
        XCTAssertEqual(alias.aliases[0].sourceFile, directory.path)
        guard alias.aliases[0].sourceFile == directory.path else { return }
        alias.save()
        XCTAssertNotNil(alias.errorMessage)
        XCTAssertTrue(alias.hasUnsavedChanges)
        let function = ShellFunctionsViewModel(files: [directory.path])
        function.add(name: "sample", body: "echo sample")
        XCTAssertEqual(function.functions[0].sourceFile, directory.path)
        guard function.functions[0].sourceFile == directory.path else { return }
        function.save()
        XCTAssertNotNil(function.errorMessage)
        XCTAssertTrue(function.hasUnsavedChanges)
        let env = EnvVarsViewModel(files: [directory.path])
        env.add(key: "SAMPLE", value: "sample")
        XCTAssertEqual(env.variables[0].sourceFile, directory.path)
        guard env.variables[0].sourceFile == directory.path else { return }
        env.save()
        XCTAssertNotNil(env.errorMessage)
        XCTAssertTrue(env.hasUnsavedChanges)
    }

    @MainActor func testFunctionDeleteAndEditUseOriginalRanges() throws {
        let url = try fixture("# before\nfirst() {\n  echo first\n}\n# between\nsecond() {\n  echo second\n}\nalias after='echo after'\n")
        let model = ShellFunctionsViewModel(files: [url.path])
        model.load()
        var second = model.functions[1]
        second.body = "echo changed"
        model.update(second)
        model.delete(try XCTUnwrap(model.functions.first))
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.functions.map(\.body), ["echo changed"])
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "# before\n# between\nsecond() {\necho changed\n}\nalias after='echo after'\n")
    }

    @MainActor func testImportsUseConfiguredDestination() throws {
        let aliasesURL = try fixture()
        let aliases = ShellAliasesViewModel(files: [aliasesURL.path])
        aliases.applyImport("alias imported='echo imported'")
        XCTAssertEqual(aliases.aliases.first?.sourceFile, aliasesURL.path)
        // Never save until ownership is positively verified, including on old code.
        guard aliases.aliases.first?.sourceFile == aliasesURL.path else { return }
        aliases.save()
        XCTAssertNil(aliases.errorMessage)
        XCTAssertEqual(aliases.aliases.first?.name, "imported")

        let functionsURL = try fixture()
        let functions = ShellFunctionsViewModel(files: [functionsURL.path])
        functions.applyImport("imported() { echo imported; }")
        XCTAssertEqual(functions.functions.first?.sourceFile, functionsURL.path)
        guard functions.functions.first?.sourceFile == functionsURL.path else { return }
        functions.save()
        XCTAssertNil(functions.errorMessage)
        XCTAssertEqual(functions.functions.first?.name, "imported")

        let envURL = try fixture()
        let env = EnvVarsViewModel(files: [envURL.path])
        env.applyImport("export IMPORTED=sample")
        XCTAssertEqual(env.variables.first?.sourceFile, envURL.path)
        guard env.variables.first?.sourceFile == envURL.path else { return }
        env.save()
        XCTAssertNil(env.errorMessage)
        XCTAssertEqual(env.variables.first?.value, "sample")
    }

    func testInvalidFunctionDoesNotOwnFollowingConfiguration() throws {
        let url = try fixture("broken() {\n  if true; then\n    echo missing_fi\n}\nalias retained='echo retained'\nvalid() { echo valid; }\n")
        let config = try ShellConfigParser.parseSingleFile(url.path)
        XCTAssertEqual(config.functions.map(\.name), ["valid"])
        XCTAssertEqual(config.aliases.map(\.name), ["retained"])
        XCTAssertEqual(config.functions.first?.lineRange, 6...6)
    }

    @MainActor func testSavingEditedHeredocPreservesDelimiterAndOtherFunctions() throws {
        let original = "sample() {\ncat <<'END'\noriginal\nEND\n}\nuntouched() { echo untouched; }\n"
        let url = try fixture(original)
        let model = ShellFunctionsViewModel(files: [url.path])
        model.load()
        var edited = try XCTUnwrap(model.functions.first)
        edited.body = "cat <<'END'\nchanged\nEND"
        model.update(edited)
        model.save()
        XCTAssertNil(model.errorMessage)
        let saved = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(saved.contains("\nEND\n}"))
        XCTAssertTrue(saved.contains("untouched() { echo untouched; }"))
        XCTAssertEqual(model.functions.map(\.name), ["sample", "untouched"])
        XCTAssertEqual(model.functions.first?.body, edited.body)
    }

    @MainActor func testUnchangedHeredocRangeIsNotRegenerated() throws {
        let block = "## heading\nsample() {\n  cat <<'END'\n  literal indentation\nEND\n}\n"
        let url = try fixture(block + "other() { echo other; }\n")
        let model = ShellFunctionsViewModel(files: [url.path])
        model.load()
        var other = try XCTUnwrap(model.functions.last)
        other.body = "echo changed"
        model.update(other)
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).hasPrefix(block))
        XCTAssertEqual(model.functions.count, 2)
    }

    func testAliasCategoryMetadataDoesNotConsumeLiteralComments() {
        for category in AliasCategory.allCases {
            let line = ShellConfigWriter.generateAliasLine(name: "sample", expansion: "echo sample", enabled: false, category: category)
            let parsed = ShellLineParser.parseAlias(from: line)
            XCTAssertEqual(parsed?.category ?? .general, category)
            XCTAssertEqual(parsed?.expansion, "echo sample")
            XCTAssertEqual(parsed?.enabled, false)
        }
        let expansion = "echo # shellcraft-category: Network"
        let line = ShellConfigWriter.generateAliasLine(name: "sample", expansion: expansion)
        XCTAssertEqual(ShellLineParser.parseAlias(from: line)?.expansion, expansion)
        XCTAssertNil(ShellLineParser.parseAlias(from: line)?.category)
    }

    func testFixtureBackupsUseOwnedRootAndRejectDirectories() throws {
        let url = try fixture("sample")
        let root = BackupService.root(forTestFixture: url.path)
        XCTAssertEqual(root, url.path + ".backups")
        guard root == url.path + ".backups" else { return }
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileIOService.writeFile(at: url.path, content: "updated", backupRoot: root)
        let backups = URL(fileURLWithPath: root).appendingPathComponent(url.lastPathComponent)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: backups.path).count, 1)
        let directory = try fixture()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        XCTAssertThrowsError(try FileIOService.writeFile(at: directory.path, content: "must fail", backupRoot: root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/" + directory.lastPathComponent))
    }

    func testArithmeticShiftsDoNotHideFollowingFunctions() throws {
        let url = try fixture("shifted() {\n  echo $((1 << 2))\n  (( value = 8 >> 1 ))\n}\nfollowing() { echo following; }\n")
        let config = try ShellConfigParser.parseSingleFile(url.path)
        XCTAssertEqual(config.functions.map(\.name), ["shifted", "following"])
        XCTAssertEqual(config.functions.first?.lineRange, 1...4)
    }

    func testLegacyArithmeticShiftDoesNotHideFollowingFunctions() throws {
        let url = try fixture("shifted() {\n  echo $[1 << 2]\n}\nfollowing() { echo following; }\n")
        XCTAssertEqual(try ShellConfigParser.parseSingleFile(url.path).functions.map(\.name), ["shifted", "following"])
    }

    @MainActor func testTabbedHeredocKeepsLiteralWhitespaceInParseAndImport() throws {
        let body = "  cat <<-END\n  literal indentation\n\tEND"
        let block = ShellConfigWriter.generateFunctionBlock(name: "sample", body: body)
        let url = try fixture(block)
        XCTAssertEqual(try ShellConfigParser.parseSingleFile(url.path).functions.first?.body, body)
        let model = ShellFunctionsViewModel(files: [url.path])
        model.applyImport(block)
        XCTAssertEqual(model.functions.first?.body, body)
    }

    func testSourceExpansionRespectsQuotingAndEscapes() {
        XCTAssertEqual(ShellLineParser.parseSource(from: #"source \$HOME/config"#), "$HOME/config")
        XCTAssertEqual(ShellLineParser.parseSource(from: #"source '$HOME/config'"#), "$HOME/config")
        XCTAssertEqual(ShellLineParser.parseSource(from: #"source "\$HOME/config""#), "$HOME/config")
        XCTAssertEqual(ShellLineParser.parseSource(from: #"source '~/config'"#), "~/config")
        XCTAssertEqual(ShellLineParser.parseSource(from: #"source \~/config"#), "~/config")
        XCTAssertEqual(ShellLineParser.parseSource(from: #"source "$HOME/config""#), NSHomeDirectory() + "/config")
        XCTAssertEqual(ShellLineParser.parseSource(from: "source ~/config"), NSHomeDirectory() + "/config")
    }

    func testFollowingQuotedTildeDoesNotApplyFileIOTildeExpansion() throws {
        let root = try fixture()
        let literalHome = root.appendingPathComponent("~")
        try FileManager.default.createDirectory(at: literalHome, withIntermediateDirectories: true)
        let selected = literalHome.appendingPathComponent("selected")
        try "alias literal='echo literal'".write(to: selected, atomically: true, encoding: .utf8)
        let configURL = root.appendingPathComponent("config")
        try "source '~/selected'".write(to: configURL, atomically: true, encoding: .utf8)
        let previousDirectory = FileManager.default.currentDirectoryPath
        guard FileManager.default.changeCurrentDirectoryPath(root.path) else { return XCTFail("Could not enter synthetic fixture directory") }
        defer { _ = FileManager.default.changeCurrentDirectoryPath(previousDirectory) }
        let config = try ShellConfigParser.parseSingleFile(configURL.path)
        XCTAssertEqual(config.aliases.map(\.name), ["literal"])
        let source = try XCTUnwrap(config.aliases.first?.sourceFile)
        XCTAssertEqual(URL(fileURLWithPath: source).resolvingSymlinksInPath(), selected.resolvingSymlinksInPath())
    }

    func testExportSubstitutionRetainsWhitespaceInsideAssignment() throws {
        XCTAssertEqual(ShellConfigWriter.generateExportLine(key: "SAMPLE", value: " $(pwd) "), "export SAMPLE=\" $(pwd) \"")
        XCTAssertEqual(ShellConfigWriter.generateExportLine(key: "SAMPLE", value: " `pwd` "), "export SAMPLE=\" `pwd` \"")
        for value in [" $(printf value) ", " `printf value` "] {
            let script = try fixture(ShellConfigWriter.generateExportLine(key: "SAMPLE", value: value) + "\nprintf '%s' \"$SAMPLE\"\n")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-f", script.path]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let result = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertEqual(String(data: result, encoding: .utf8), " value ")
        }
    }

    func testFunctionCandidatesAreValidatedInOneBatch() {
        let lines = (0..<1000).map { "sample\($0)() { echo ${VALUE}; }" }
        var batches = 0
        let ranges = ShellLineParser.functionRanges(in: lines) { blocks in
            batches += 1
            XCTAssertEqual(blocks.count, 1000)
            return Set(blocks.keys)
        }
        XCTAssertEqual(batches, 1)
        XCTAssertEqual(ranges.count, 1000)
        XCTAssertEqual(ranges[999], 999)
    }

    func testFunctionBoundariesRespectHereDocumentsAndQuotedBraces() throws {
        let url = try fixture("sample() {\n  cat <<'END'\n}\nEND\n  echo '}'\n}\nalias retained='echo retained'\n")
        let config = try ShellConfigParser.parseSingleFile(url.path)
        XCTAssertEqual(config.functions.first?.lineRange, 1...6)
        XCTAssertEqual(config.functions.first?.body, "  cat <<'END'\n}\nEND\n  echo '}'")
        XCTAssertEqual(config.aliases.first?.name, "retained")
    }

    func testRapidBackupsAndRestoreOldestAtRetentionLimit() throws {
        let url = try fixture("original")
        let root = try fixture()
        for index in 0..<20 {
            try "version \(index)".write(to: url, atomically: true, encoding: .utf8)
            try BackupService.backup(file: url.path, root: root.path)
        }
        let directory = root.appendingPathComponent(url.lastPathComponent)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        XCTAssertEqual(names.count, 20)
        let oldest = directory.appendingPathComponent(try XCTUnwrap(names.first))
        let expected = try String(contentsOf: oldest, encoding: .utf8)
        try BackupService.restore(backup: BackupInfo(path: oldest.path, filename: oldest.lastPathComponent, date: Date(), size: 0), to: url.path, root: root.path)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), expected)
    }

    @MainActor func testFileWatcherSurvivesAtomicReplacementAndRecreation() async throws {
        let url = try fixture("first")
        let watcher = FileWatcher()
        defer { watcher.stopAll() }
        watcher.watch(path: url.path)
        let replaced = expectation(description: "atomic replacement")
        replaced.assertForOverFulfill = false
        watcher.onFileChanged = { _ in replaced.fulfill() }
        try "replacement".write(to: url, atomically: true, encoding: .utf8)
        await fulfillment(of: [replaced], timeout: 3)
        let edited = expectation(description: "edit replacement inode")
        edited.assertForOverFulfill = false
        watcher.onFileChanged = { _ in edited.fulfill() }
        try await Task.sleep(for: .milliseconds(100))
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Data(" edit".utf8))
        try handle.close()
        await fulfillment(of: [edited], timeout: 3)
        try FileManager.default.removeItem(at: url)
        try await Task.sleep(for: .milliseconds(100))
        let recreated = expectation(description: "recreated file")
        recreated.assertForOverFulfill = false
        watcher.onFileChanged = { _ in recreated.fulfill() }
        try "recreated".write(to: url, atomically: true, encoding: .utf8)
        await fulfillment(of: [recreated], timeout: 3)
    }

    func testSourceParsesOnlyFirstShellWord() {
        XCTAssertEqual(ShellLineParser.parseSource(from: #"source "/tmp/a\b""#), #"/tmp/a\b"#)
        XCTAssertEqual(ShellLineParser.parseSource(from: #"source "/tmp/a\\b""#), #"/tmp/a\b"#)
        XCTAssertEqual(ShellLineParser.parseSource(from: #"source /tmp/a\ b"#), "/tmp/a b")
        XCTAssertEqual(ShellLineParser.parseSource(from: "source '/tmp/config # one' arg # comment"), "/tmp/config # one")
        XCTAssertEqual(ShellLineParser.parseSource(from: ". /tmp/config\\ two; echo done"), "/tmp/config two")
        XCTAssertEqual(ShellLineParser.parseSource(from: "[ -f /tmp/config ] && source /tmp/config # comment"), "/tmp/config")
        XCTAssertEqual(ShellLineParser.parseSource(from: "source $HOME_CACHE/config"), "$HOME_CACHE/config")
        XCTAssertNil(ShellLineParser.parseSource(from: "source 'unfinished"))
    }

    @MainActor func testHomebrewSearchRejectsSupersededAndClearedQueries() async throws {
        let search = SweepSearchFixture()
        let model = HomebrewViewModel(searchPackages: { try await search.run($0) })
        model.searchText = "old"
        model.search()
        await search.waitForRequest("old")
        model.searchText = "new"
        model.search()
        await search.waitForRequest("new")
        await search.finish("new")
        for _ in 0..<100 where model.isSearching { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.searchResults.map(\.name), ["new"])
        await search.finish("old")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.searchResults.map(\.name), ["new"])
        model.searchText = "cleared"
        model.search()
        await search.waitForRequest("cleared")
        model.searchText = ""
        XCTAssertFalse(model.isSearching, "Clearing without Return must stop the spinner")
        await search.finish("cleared")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(model.searchResults.isEmpty)
        XCTAssertFalse(model.isSearching)
    }

    @MainActor func testEditingQueryWithoutSubmittingInvalidatesSearch() async throws {
        let search = SweepSearchFixture()
        let model = HomebrewViewModel(searchPackages: { try await search.run($0) })
        model.searchText = "old"
        model.search()
        await search.waitForRequest("old")
        model.searchText = "edited"
        XCTAssertFalse(model.isSearching)
        await search.finish("old")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(model.searchResults.isEmpty)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor func testCustomToolInstallationIsSerialized() async throws {
        let fixture = SweepSearchFixture()
        let model = CustomToolsViewModel(installPackage: { name in
            _ = try await fixture.run(name)
            return ProcessService.Result(output: "", error: "synthetic failure", exitCode: 1)
        })
        model.install(CustomTool(name: "first", brewName: "first"))
        await fixture.waitForRequest("first")
        model.install(CustomTool(name: "second", brewName: "second"))
        XCTAssertEqual(model.operationInProgress, "first")
        await fixture.finish("first")
        for _ in 0..<100 where model.operationInProgress != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.operationInProgress)
    }

    func testInsertionsRetainOrderAndOriginalAnchor() {
        XCTAssertEqual(ShellConfigWriter.apply(modifications: [.insertAfter(0, "a"), .insertAfter(0, "b"), .updateLine(0, "updated"), .appendLine("end")], to: ["anchor", "tail"]), ["updated", "a", "b", "tail", "end"])
        XCTAssertEqual(ShellConfigWriter.apply(modifications: [.deleteLine(0), .insertAfter(0, "a"), .insertAfter(0, "b")], to: ["anchor", "tail"]), ["a", "b", "tail"])
    }

    func testGitScalarUsesLastCaseInsensitiveMatch() {
        var config = GitConfigService.parse(content: "[Core]\nEditor = first\n[core]\neditor = last\n[remote \"Upstream\"]\nurl = upper\n[remote \"upstream\"]\nurl = lower\n")
        XCTAssertEqual(config.value(section: "CORE", key: "EDITOR"), "last")
        config.setValue(section: "CORE", key: "EDITOR", value: "changed")
        XCTAssertEqual(config.sections.flatMap(\.entries).filter { $0.key.lowercased() == "editor" }.map(\.value), ["first", "changed"])
        XCTAssertEqual(config.value(section: "REMOTE", subsection: "Upstream", key: "URL"), "upper")
    }

    func testGitBareKeyRemainsImplicitTrue() {
        let input = "[core]\nignorecase\nempty =\n"
        let serialized = GitConfigService.serialize(config: GitConfigService.parse(content: input))
        XCTAssertTrue(serialized.contains("\tignorecase\n"))
        XCTAssertTrue(serialized.contains("\tempty = \n"))
    }

    @MainActor func testUnknownHookEventSurvivesKnownEdits() {
        var settings = ClaudeSettings()
        settings.hooks = ["FutureEvent": [ClaudeHook(command: "echo future")]]
        let model = ClaudeHooksViewModel()
        model.load(from: settings)
        model.add(event: .stop, hook: ClaudeHook(command: "echo stop"))
        XCTAssertEqual(model.toSettings()?["FutureEvent"]?.first?.command, "echo future")
        model.removeAll(for: .stop)
        XCTAssertEqual(model.toSettings()?["FutureEvent"]?.first?.command, "echo future")
    }

    @MainActor func testFunctionImportPreservesQuotedBracesAndNestedGroup() {
        let body = "echo '}'\n{\n  echo nested\n}\necho after"
        let model = ShellFunctionsViewModel()
        model.applyImport(ShellConfigWriter.generateFunctionBlock(name: "sample", body: body))
        XCTAssertEqual(model.functions.first?.body, body)
    }

    @MainActor func testIncompleteFunctionImportDoesNotApply() {
        let model = ShellFunctionsViewModel()
        model.applyImport("sample() {\n echo unfinished")
        XCTAssertTrue(model.functions.isEmpty)
        XCTAssertNotNil(model.errorMessage)
    }

    // MARK: - Alias Parsing

    func testParseSimpleAlias() {
        let result = ShellLineParser.parseAlias(from: "alias ll='ls -la'")
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.name, "ll")
        XCTAssertEqual(result?.expansion, "ls -la")
        XCTAssertTrue(result?.enabled ?? false)
    }

    func testParseDoubleQuotedAlias() {
        let result = ShellLineParser.parseAlias(from: "alias gs=\"git status\"")
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.name, "gs")
        XCTAssertEqual(result?.expansion, "git status")
        XCTAssertTrue(result?.enabled ?? false)
    }

    func testParseSingleQuotedAlias() {
        let result = ShellLineParser.parseAlias(from: "alias grep='grep --color=auto'")
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.name, "grep")
        XCTAssertEqual(result?.expansion, "grep --color=auto")
        XCTAssertTrue(result?.enabled ?? false)
    }

    func testParseAliasWithSpacesInExpansion() {
        let result = ShellLineParser.parseAlias(from: "alias cdp='cd ~/Projects/my project'")
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.name, "cdp")
        XCTAssertEqual(result?.expansion, "cd ~/Projects/my project")
    }

    func testParseCommentedAlias() {
        let result = ShellLineParser.parseAlias(from: "# alias old='some old command'")
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.name, "old")
        XCTAssertEqual(result?.expansion, "some old command")
        XCTAssertFalse(result?.enabled ?? true)
    }

    func testParseNonAliasLineReturnsNil() {
        XCTAssertNil(ShellLineParser.parseAlias(from: "export PATH=/usr/bin"))
        XCTAssertNil(ShellLineParser.parseAlias(from: "echo hello"))
        XCTAssertNil(ShellLineParser.parseAlias(from: ""))
    }

    // MARK: - Function Parsing

    func testParseFunctionStart() {
        let name = ShellLineParser.parseFunctionStart(from: "my_func() {")
        XCTAssertEqual(name, "my_func")
    }

    func testParseFunctionKeywordStart() {
        let name = ShellLineParser.parseFunctionStart(from: "function my_func {")
        XCTAssertEqual(name, "my_func")
    }

    func testParseFunctionKeywordWithParens() {
        let name = ShellLineParser.parseFunctionStart(from: "function helper() {")
        XCTAssertEqual(name, "helper")
    }

    func testParseFunctionStartNonFunction() {
        XCTAssertNil(ShellLineParser.parseFunctionStart(from: "alias gs='git status'"))
        XCTAssertNil(ShellLineParser.parseFunctionStart(from: "export PATH=/usr/bin"))
        XCTAssertNil(ShellLineParser.parseFunctionStart(from: "echo hello"))
    }

    func testParseFunctionWithHyphen() {
        let name = ShellLineParser.parseFunctionStart(from: "my-func() {")
        XCTAssertEqual(name, "my-func")
    }

    func testParseMultiLineFunctionFromConfig() throws {
        let lines = [
            "# Greet the user",
            "greet() {",
            "  echo \"Hello, $1!\"",
            "  echo \"Welcome back.\"",
            "}",
        ]

        let tempDir = NSTemporaryDirectory()
        let tempFile = tempDir + "test_functions_\(UUID().uuidString)"
        let content = lines.joined(separator: "\n")
        try content.write(toFile: tempFile, atomically: true, encoding: .utf8)

        defer {
            try? FileManager.default.removeItem(atPath: tempFile)
        }

        let config = try ShellConfigParser.parseSingleFile(tempFile)
        XCTAssertEqual(config.functions.count, 1)

        let fn = config.functions[0]
        XCTAssertEqual(fn.name, "greet")
        XCTAssertTrue(fn.body.contains("echo"))
        XCTAssertEqual(fn.description, "Greet the user")
    }

    func testParseSingleLineFunctionFromConfig() throws {
        let content = "quick() { echo done; }"
        let tempDir = NSTemporaryDirectory()
        let tempFile = tempDir + "test_single_fn_\(UUID().uuidString)"
        try content.write(toFile: tempFile, atomically: true, encoding: .utf8)

        defer {
            try? FileManager.default.removeItem(atPath: tempFile)
        }

        let config = try ShellConfigParser.parseSingleFile(tempFile)
        XCTAssertEqual(config.functions.count, 1)
        XCTAssertEqual(config.functions[0].name, "quick")
    }

    func testParseNestedBracesFunction() throws {
        let lines = [
            "check() {",
            "  {",
            "    echo nested",
            "  }",
            "  echo after",
            "}",
        ]

        let tempDir = NSTemporaryDirectory()
        let tempFile = tempDir + "test_nested_\(UUID().uuidString)"
        let content = lines.joined(separator: "\n")
        try content.write(toFile: tempFile, atomically: true, encoding: .utf8)

        defer {
            try? FileManager.default.removeItem(atPath: tempFile)
        }

        let config = try ShellConfigParser.parseSingleFile(tempFile)
        XCTAssertEqual(config.functions.count, 1)
        XCTAssertEqual(config.functions[0].name, "check")
        XCTAssertEqual(config.functions[0].body, "  {\n    echo nested\n  }\n  echo after")
    }

    // MARK: - PATH Parsing

    func testParseSimplePathExport() throws {
        let content = "export PATH=\"/usr/local/bin:/usr/bin\""
        let tempDir = NSTemporaryDirectory()
        let tempFile = tempDir + "test_path_\(UUID().uuidString)"
        try content.write(toFile: tempFile, atomically: true, encoding: .utf8)

        defer {
            try? FileManager.default.removeItem(atPath: tempFile)
        }

        let config = try ShellConfigParser.parseSingleFile(tempFile)
        XCTAssertEqual(config.pathEntries.count, 2)
        XCTAssertEqual(config.pathEntries[0].path, "/usr/local/bin")
        XCTAssertEqual(config.pathEntries[1].path, "/usr/bin")
    }

    func testParsePathPrepend() throws {
        let content = "PATH=\"/opt/homebrew/bin:$PATH\""
        let tempDir = NSTemporaryDirectory()
        let tempFile = tempDir + "test_path_prepend_\(UUID().uuidString)"
        try content.write(toFile: tempFile, atomically: true, encoding: .utf8)

        defer {
            try? FileManager.default.removeItem(atPath: tempFile)
        }

        let config = try ShellConfigParser.parseSingleFile(tempFile)
        XCTAssertEqual(config.pathEntries.count, 1)
        XCTAssertEqual(config.pathEntries[0].path, "/opt/homebrew/bin")
    }

    func testParsePathWithDollarPATHFiltered() throws {
        let content = "export PATH=\"/usr/local/bin:$PATH\""
        let tempDir = NSTemporaryDirectory()
        let tempFile = tempDir + "test_path_dollar_\(UUID().uuidString)"
        try content.write(toFile: tempFile, atomically: true, encoding: .utf8)

        defer {
            try? FileManager.default.removeItem(atPath: tempFile)
        }

        let config = try ShellConfigParser.parseSingleFile(tempFile)
        // $PATH should be filtered out, leaving only the actual paths
        for entry in config.pathEntries {
            XCTAssertNotEqual(entry.path, "$PATH")
            XCTAssertNotEqual(entry.path, "${PATH}")
        }
    }

    func testParseMultiplePathEntries() throws {
        let content = "export PATH=\"/opt/homebrew/bin:/usr/local/go/bin:$HOME/.cargo/bin:$PATH\""
        let tempDir = NSTemporaryDirectory()
        let tempFile = tempDir + "test_multi_path_\(UUID().uuidString)"
        try content.write(toFile: tempFile, atomically: true, encoding: .utf8)

        defer {
            try? FileManager.default.removeItem(atPath: tempFile)
        }

        let config = try ShellConfigParser.parseSingleFile(tempFile)
        XCTAssertEqual(config.pathEntries.count, 3)
    }

    // MARK: - Export Parsing

    func testParseSimpleExport() {
        let result = ShellLineParser.parseExport(from: "export EDITOR=\"vim\"")
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.key, "EDITOR")
        XCTAssertEqual(result?.value, "vim")
    }

    func testParseSingleQuotedExport() {
        let result = ShellLineParser.parseExport(from: "export API_KEY='abc123'")
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.key, "API_KEY")
        XCTAssertEqual(result?.value, "abc123")
    }

    func testParseExportWithVariableReference() {
        let result = ShellLineParser.parseExport(from: "export GOPATH=$HOME/go")
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.key, "GOPATH")
        XCTAssertEqual(result?.value, "$HOME/go")
    }

    func testParseNonExportReturnsNil() {
        XCTAssertNil(ShellLineParser.parseExport(from: "alias gs='git status'"))
        XCTAssertNil(ShellLineParser.parseExport(from: "echo hello"))
    }

    // MARK: - Round Trip (Parse then Write)

    func testRoundTripAliases() throws {
        let lines = [
            "alias gs='git status'",
            "alias ll='ls -la'",
            "# alias old='disabled'",
        ]

        let tempDir = NSTemporaryDirectory()
        let tempFile = tempDir + "test_roundtrip_\(UUID().uuidString)"
        let content = lines.joined(separator: "\n")
        try content.write(toFile: tempFile, atomically: true, encoding: .utf8)

        defer {
            try? FileManager.default.removeItem(atPath: tempFile)
        }

        // Parse
        let config = try ShellConfigParser.parseSingleFile(tempFile)
        XCTAssertEqual(config.aliases.count, 3)

        // Generate alias lines back
        for alias in config.aliases {
            let generated = ShellConfigWriter.generateAliasLine(
                name: alias.name,
                expansion: alias.expansion,
                enabled: alias.isEnabled
            )
            // Verify the generated line can be parsed back to the same values
            let reparsed = ShellLineParser.parseAlias(from: generated)
            XCTAssertNotNil(reparsed)
            XCTAssertEqual(reparsed?.name, alias.name)
            XCTAssertEqual(reparsed?.expansion, alias.expansion)
            XCTAssertEqual(reparsed?.enabled, alias.isEnabled)
        }
    }

    func testRoundTripFunction() throws {
        let name = "greet"
        let body = "echo \"Hello, $1!\"\necho \"Welcome back.\""

        let generated = ShellConfigWriter.generateFunctionBlock(name: name, body: body)
        let generatedLines = generated.components(separatedBy: "\n")

        // First line should be parseable as function start
        let parsedName = ShellLineParser.parseFunctionStart(from: generatedLines[0])
        XCTAssertEqual(parsedName, name)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try generated.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(try ShellConfigParser.parseSingleFile(url.path).functions.first?.body, body)
    }

    // MARK: - Comment and Blank Line Handling

    func testCommentDetection() {
        XCTAssertTrue(ShellLineParser.isComment("# This is a comment"))
        XCTAssertTrue(ShellLineParser.isComment("  # Indented comment"))
        XCTAssertFalse(ShellLineParser.isComment("echo hello # inline comment"))
        XCTAssertFalse(ShellLineParser.isComment("alias gs='git status'"))
    }

    func testBlankLineDetection() {
        XCTAssertTrue(ShellLineParser.isBlank(""))
        XCTAssertTrue(ShellLineParser.isBlank("   "))
        XCTAssertTrue(ShellLineParser.isBlank("\t"))
        XCTAssertFalse(ShellLineParser.isBlank("hello"))
        XCTAssertFalse(ShellLineParser.isBlank("  x"))
    }

    func testCommentPreservation() throws {
        let lines = [
            "# My aliases",
            "alias gs='git status'",
            "",
            "# Navigation",
            "alias ..='cd ..'",
        ]

        let tempDir = NSTemporaryDirectory()
        let tempFile = tempDir + "test_comments_\(UUID().uuidString)"
        let content = lines.joined(separator: "\n")
        try content.write(toFile: tempFile, atomically: true, encoding: .utf8)

        defer {
            try? FileManager.default.removeItem(atPath: tempFile)
        }

        let config = try ShellConfigParser.parseSingleFile(tempFile)

        // Raw lines should contain the comments and blank lines
        let rawLines = config.rawLines[tempFile]
        XCTAssertNotNil(rawLines)
        XCTAssertEqual(rawLines?.count, lines.count)
        XCTAssertEqual(rawLines?[0], "# My aliases")
        XCTAssertEqual(rawLines?[2], "")
        XCTAssertEqual(rawLines?[3], "# Navigation")
    }

    // MARK: - Mixed Content Parsing

    func testMixedConfigFileParsing() throws {
        let lines = [
            "# Shell config",
            "export EDITOR=\"vim\"",
            "export PATH=\"/opt/homebrew/bin:$PATH\"",
            "",
            "alias gs='git status'",
            "",
            "greet() {",
            "  echo hello",
            "}",
        ]

        let tempDir = NSTemporaryDirectory()
        let tempFile = tempDir + "test_mixed_\(UUID().uuidString)"
        let content = lines.joined(separator: "\n")
        try content.write(toFile: tempFile, atomically: true, encoding: .utf8)

        defer {
            try? FileManager.default.removeItem(atPath: tempFile)
        }

        let config = try ShellConfigParser.parseSingleFile(tempFile)

        XCTAssertEqual(config.environmentVariables.count, 1) // EDITOR only (PATH is handled separately)
        XCTAssertEqual(config.environmentVariables[0].key, "EDITOR")
        XCTAssertEqual(config.pathEntries.count, 1)
        XCTAssertEqual(config.pathEntries[0].path, "/opt/homebrew/bin")
        XCTAssertEqual(config.aliases.count, 1)
        XCTAssertEqual(config.aliases[0].name, "gs")
        XCTAssertEqual(config.functions.count, 1)
        XCTAssertEqual(config.functions[0].name, "greet")
    }

    // MARK: - Unquote Utility

    func testUnquoteSingleQuotes() {
        XCTAssertEqual(ShellLineParser.unquote("'hello world'"), "hello world")
    }

    func testUnquoteDoubleQuotes() {
        XCTAssertEqual(ShellLineParser.unquote("\"hello world\""), "hello world")
    }

    func testUnquoteNoQuotes() {
        XCTAssertEqual(ShellLineParser.unquote("hello"), "hello")
    }

    func testUnquoteTrimsWhitespace() {
        XCTAssertEqual(ShellLineParser.unquote("  'hello'  "), "hello")
    }

    // MARK: - Keychain Detection

    func testIsKeychainDerived() {
        let keychainValue = "$(security find-generic-password -s 'env/API_KEY' -a \"$USER\" -w)"
        XCTAssertTrue(ShellLineParser.isKeychainDerived(keychainValue))
    }

    func testIsNotKeychainDerived() {
        XCTAssertFalse(ShellLineParser.isKeychainDerived("plain_value"))
        XCTAssertFalse(ShellLineParser.isKeychainDerived("/usr/local/bin"))
    }
}


final class CodeEditorRulerTests: XCTestCase {
    @MainActor func testGutterFollowsVisibleTextAndSkipsWrappedFragments() {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 120, height: 80))
        let editor = NSTextView(usingTextLayoutManager: false)
        editor.frame = NSRect(x: 0, y: 0, width: 120, height: 900)
        editor.textContainer?.containerSize = NSSize(width: 120, height: 900)
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        editor.string = String(repeating: "long line ", count: 20) + "\nsecond\nthird\n"
        scroll.documentView = editor

        let ruler = CodeEditorRuler(scrollView: scroll, orientation: .verticalRuler)
        ruler.updateLineStarts(editor.string)
        let labels = ruler.labels(in: editor.bounds, editor: editor)
        XCTAssertEqual(labels.map(\.number), [1, 2, 3, 4])
        guard labels.count == 4 else { return }
        XCTAssertGreaterThan(labels[1].frame.minY - labels[0].frame.minY, labels[0].frame.height * 2)
        let scrolledViewport = NSRect(x: 0, y: labels[1].frame.minY, width: editor.bounds.width,
                                      height: labels[2].frame.minY - labels[1].frame.minY)
        XCTAssertEqual(ruler.labels(in: scrolledViewport, editor: editor).map(\.number), [2])
    }

    @MainActor func testLogicalLinesUseUTF16OffsetsAndKeepTrailingEmptyLine() {
        XCTAssertEqual(CodeEditorRuler.logicalLineStarts(in: ""), [0])
        XCTAssertEqual(CodeEditorRuler.logicalLineStarts(in: "🍎\r\nnext\n"), [0, 4, 9])
    }
}

final class PathEditorTests: XCTestCase {
    @MainActor func testReorderingAndRemovingPathsSavesTheirOriginalFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let primary = root.appendingPathComponent("primary.zsh")
        let sourced = root.appendingPathComponent("extra.zsh")
        let source = "source '\(sourced.path)'"
        let primaryText = "# header\nexport PATH=\"$PATH:/a:/b\" # keep first\n\(source)\nPATH=\"/e:$PATH\"\n"
        try primaryText.write(to: primary, atomically: true, encoding: .utf8)
        try ("export PATH=\"/c:/d:$PATH\" # keep second\n" +
             "function sample() {\n    export PATH=\"/inside:$PATH\"\n}\n")
            .write(to: sourced, atomically: true, encoding: .utf8)

        let model = PathManagerViewModel(configFiles: [primary.path], backupRoot: root.appendingPathComponent("backups").path)
        model.load()
        XCTAssertEqual(model.entries.map(\.path), ["/a", "/b", "/c", "/d", "/e"])
        model.move(from: IndexSet(integer: 2), to: 0)
        XCTAssertFalse(model.hasUnsavedChanges)
        model.move(from: IndexSet(integer: 4), to: 0)
        XCTAssertEqual(model.entries.map(\.path), ["/e", "/a", "/c", "/d", "/b"])
        model.remove(model.entries[2])
        model.remove(model.entries[2])
        model.save()

        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.hasUnsavedChanges)
        XCTAssertEqual(model.entries.map(\.path), ["/e", "/a", "/b"])
        XCTAssertEqual(try String(contentsOf: primary, encoding: .utf8),
                       "# header\nexport PATH=\"$PATH:/e:/a\" # keep first\n\(source)\nPATH=\"/b:$PATH\"\n")
        XCTAssertEqual(try String(contentsOf: sourced, encoding: .utf8),
                       "# keep second\nfunction sample() {\n    export PATH=\"/inside:$PATH\"\n}\n")
    }

    @MainActor func testAddingDirectoryKeepsDisplayedAndEffectivePATHOrder() async throws {
        for original in ["export PATH=\"/a:$PATH\" # note &&\n", "PATH=\"/a:$PATH\"\n"] {
            try await withPATHFixture(original) { file, model in
                await model.add(path: "/b")
                XCTAssertEqual(model.entries.map(\.path), ["/a", "/b"])
                model.save()
                XCTAssertNil(model.errorMessage)
                XCTAssertEqual(model.entries.map(\.path), ["/a", "/b"])
                XCTAssertEqual(try effectivePATH(of: file), "/a:/b:/system")
            }
        }
    }

    @MainActor func testRemovingDirectoryKeepsSurvivorsOnTheirSideOfInheritedPATH() async throws {
        try await withPATHFixture("export PATH=\"/a:$PATH:/b\"\n") { file, model in
            model.remove(try XCTUnwrap(model.entries.first))
            model.save()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(model.entries.map(\.path), ["/b"])
            XCTAssertEqual(try effectivePATH(of: file), "/system:/b")
        }
    }

    @MainActor func testRemovingDirectoryPreservesMixedQuoting() async throws {
        try await withPATHFixture("export PATH='/literal/$USER':/unused:$PATH\n") { file, model in
            model.remove(try XCTUnwrap(model.entries.first(where: { $0.path == "/unused" })))
            model.save()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(try effectivePATH(of: file), "/literal/$USER:/system")
        }
    }

    @MainActor func testAddedAndImportedVariablesKeepTheirShellMeaning() async throws {
        try await withPATHFixture("export PATH=\"/a:$PATH\"\n") { file, model in
            await model.add(path: "$GOPATH/bin")
            await model.add(path: #"/literal/\$USER"#)
            await model.applyImport("export PATH=\"${TOOLS:-/opt/tools}/bin:$PATH\":'/literal/$HOME'")
            model.save()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(try effectivePATH(of: file), "/a:/go/bin:/literal/$USER:/opt/tools/bin:/literal/$HOME:/system")
        }
    }

    @MainActor func testParameterExpansionStaysInOneFieldWhenEditingNeighbor() async throws {
        try await withPATHFixture("export PATH=\"${TOOLS:-${FALLBACK:-/opt/tools}}/bin:/remove:$PATH\"\n") { file, model in
            XCTAssertEqual(model.entries.map(\.path), ["${TOOLS:-${FALLBACK:-/opt/tools}}/bin", "/remove"])
            model.remove(try XCTUnwrap(model.entries.last))
            model.save()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(try effectivePATH(of: file), "/opt/tools/bin:/system")
            XCTAssertEqual(try effectivePATH(of: file, extraEnvironment: ["TOOLS": "/custom"]), "/custom/bin:/system")
        }
    }

    @MainActor func testComplexAssignmentsAreVisibleAndStayUntouched() async throws {
        let complex = [
            #"export PATH="$(printf /tools)/bin:$PATH""#,
            #"export PATH="/semi:$PATH"; :"#,
            #"export PATH="/pipe:$PATH" | :"#,
            #"export PATH="/amp:$PATH" &"#,
            #"export PATH="/out:$PATH" >/dev/null"#,
            #"export PATH="/in:$PATH" </dev/null"#,
        ]
        let original = (complex + [#"export PATH="/remove:$PATH""#, ""]).joined(separator: "\n")
        try await withPATHFixture(original) { file, model in
            let rows = model.entries.filter(\.isReadOnly)
            XCTAssertEqual(rows.count, complex.count)
            XCTAssertTrue(rows.first?.path.contains("$(printf /tools)") == true)
            model.remove(try XCTUnwrap(rows.first))
            model.move(from: IndexSet(integer: 0), to: model.entries.count)
            XCTAssertFalse(model.hasUnsavedChanges)

            model.remove(try XCTUnwrap(model.entries.last))
            model.save()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), complex.joined(separator: "\n") + "\n")
        }
    }

    @MainActor func testExportPreservesLiteralDollarAndEmbeddedQuote() async throws {
        try await withPATHFixture(#"export PATH="/a\$USER:/a\"b:\$PATH:$PATH""# + "\n") { file, model in
            try model.exportData().write(to: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(try effectivePATH(of: file), "/a$USER:/a\"b:$PATH:/system")
        }
    }

    @MainActor func testRemovingFinalDirectoryKeepsMeaningfulEmptyComponent() async throws {
        try await withPATHFixture("export PATH=\"/a::$PATH\"\n") { file, model in
            model.remove(try XCTUnwrap(model.entries.first))
            model.save()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(try effectivePATH(of: file), ":/system")
        }
    }

    @MainActor func testAddedTildePathExpandsVariablesAndKeepsEscapedDollarsLiteral() async throws {
        try await withPATHFixture("export PATH=\"/a:$PATH\"\n") { file, model in
            await model.add(path: #"~/tools/$VERSION/\$USER/bin"#)
            model.save()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(try effectivePATH(of: file, extraEnvironment: ["VERSION": "7"]),
                           "/a:/example/tools/7/$USER/bin:/system")
        }
    }

    @MainActor func testExportIncludesComplexAssignmentsVerbatim() async throws {
        let complex = #"  export PATH="$(printf /complex):$PATH"; : # preserve spacing"#
        try await withPATHFixture("export PATH=\"/a:$PATH\"\n" + complex + "\n") { file, model in
            let exported = model.exportData()
            XCTAssertTrue(exported.components(separatedBy: "\n").contains(complex))
            try exported.write(to: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(try effectivePATH(of: file), "/complex:/a:/system")
        }
    }

    @MainActor func testAdditionUsesLastTopLevelAssignmentBeforeNestedAssignments() async throws {
        let original = """
        export PATH="/earlier:$PATH"
        export PATH="/unconditional:$PATH"
        if false; then
            export PATH="/conditional:$PATH"
        fi
        for item in one; do
            if false; then
                export PATH="/nested:$PATH"
            fi
        done

        """
        try await withPATHFixture(original) { file, model in
            await model.add(path: "/new")
            model.save()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(try effectivePATH(of: file), "/unconditional:/new:/earlier:/system")
            let saved = try String(contentsOf: file, encoding: .utf8)
            XCTAssertEqual(saved, original.replacingOccurrences(of: "/unconditional:$PATH", with: "/unconditional:/new:$PATH"))
        }
    }

    @MainActor func testAdditionAppendsTopLevelWhenAllAssignmentsAreInBlocks() async throws {
        let original = "if false; then\n    export PATH=\"/conditional:$PATH\"\nfi\n"
        try await withPATHFixture(original) { file, model in
            await model.add(path: "/new")
            model.save()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(try effectivePATH(of: file), "/new:/system")
            let saved = try String(contentsOf: file, encoding: .utf8)
            XCTAssertTrue(saved.hasSuffix("fi\n\nexport PATH=\"/new:$PATH\""))
        }
    }

    @MainActor func testRemovingLastEditablePathPreservesRepeatedInheritance() async throws {
        try await withPATHFixture(#"PATH="$PATH:/tools:${PATH}" # keep"# + "\n") { file, model in
            model.remove(try XCTUnwrap(model.entries.first))
            model.save()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(try effectivePATH(of: file), "/system:/system")
            XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("# keep"))
        }
    }

    @MainActor func testImportPreviewMatchesDuplicateMerge() async throws {
        try await withPATHFixture("") { file, model in
            let input = #"PATH=/a:"/a":/a"#
            let preview = model.previewImport(input)
            XCTAssertEqual(preview.newItems, ["/a"])
            XCTAssertEqual(preview.unchangedCount, 2)
            await model.applyImport(input)
            XCTAssertEqual(model.entries.map(\.path), preview.newItems)
            model.save()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(try effectivePATH(of: file), "/a:/system")
        }
    }

    @MainActor func testImportDistinguishesLiteralAndExpandingPaths() async throws {
        try await withPATHFixture("") { file, model in
            let input = #"PATH='$HOME/bin':"$HOME/bin":"\$HOME/bin""#
            let preview = model.previewImport(input)
            XCTAssertEqual(preview.newItems, ["$HOME/bin", "$HOME/bin"])
            XCTAssertEqual(preview.unchangedCount, 1)
            await model.applyImport(input)
            XCTAssertEqual(model.entries.map(\.path), preview.newItems)
            model.save()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(try effectivePATH(of: file), "$HOME/bin:/example/bin:/system")
        }
    }

    @MainActor func testAddingAfterEmptyAssignmentKeepsNewPathEffective() async throws {
        try await withPATHFixture("PATH=/old\nPATH=\n") { file, model in
            await model.add(path: "/new")
            model.save()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(try effectivePATH(of: file), "/new")
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "PATH=/old\nPATH=\"/new\"\n")
        }
    }

    @MainActor func testContinuedAndListDoesNotAcceptNewPath() async throws {
        let original = "false && # guard\n\n  PATH=/conditional\n:\n"
        try await withPATHFixture(original) { file, model in
            await model.add(path: "/new")
            model.save()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(try effectivePATH(of: file), "/new:/system")
            XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).hasPrefix(original))
        }
    }

    @MainActor func testAdditionRefusesUnfinishedShellCommand() async throws {
        let original = "false && # incomplete\n"
        try await withPATHFixture(original) { file, model in
            await model.add(path: "/new")
            XCTAssertNotNil(model.errorMessage)
            XCTAssertFalse(model.hasUnsavedChanges)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), original)
        }
    }

    @MainActor func testImportDeduplicatesEquivalentExpansionsAcrossQuotes() async throws {
        try await withPATHFixture(#"PATH=$HOME/bin:$PATH"# + "\n") { file, model in
            await model.add(path: "~/tools")
            let input = #"PATH="$HOME/bin":${HOME}/bin:~/tools:~/"tools":'$HOME/bin'"#
            let preview = model.previewImport(input)
            XCTAssertEqual(preview.newItems, ["$HOME/bin"])
            XCTAssertEqual(preview.unchangedCount, 4)
            await model.applyImport(input)
            XCTAssertEqual(model.entries.map(\.path), ["$HOME/bin", "~/tools", "$HOME/bin"])
            model.save()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(try effectivePATH(of: file), "/example/bin:/example/tools:$HOME/bin:/system")
        }
    }

    @MainActor func testGlobFlagDoesNotHideContinuedAndList() async throws {
        let original = """
        setopt EXTENDED_GLOB
        [[ -n "$FIXTURE_ROOT"/missing(#qN) ]] &&
            PATH=/conditional
        :

        """
        try await withPATHFixture(original) { file, model in
            await model.add(path: "/new")
            model.save()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(try effectivePATH(of: file, extraEnvironment: [
                "FIXTURE_ROOT": file.deletingLastPathComponent().path
            ]), "/new:/system")
            XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).hasPrefix(original))
        }
    }

    @MainActor func testQuotedHashAllowsAdditionAndImport() async throws {
        let original = #"export X="a | # b""# + "\n"
        try await withPATHFixture(original) { file, model in
            await model.add(path: "/new")
            await model.applyImport("PATH=/imported")
            model.save()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(try effectivePATH(of: file), "/new:/imported:/system")
            XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).hasPrefix(original))
        }
    }

    @MainActor func testSaveWaitsForPendingInsertion() async throws {
        let original = #"PATH="/keep:/remove:$PATH""# + "\n"
        let started = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        try await withPATHFixture(original, findInsertionPoint: { lines in
            started.continuation.yield(())
            for await _ in resume.stream { break }
            return ShellLineParser.pathInsertionPoint(in: lines)
        }) { file, model in
            defer { resume.continuation.finish() }
            model.remove(try XCTUnwrap(model.entries.last))
            let addition = Task { await model.add(path: "/new") }
            for await _ in started.stream { break }
            XCTAssertTrue(model.isInsertionPending)
            model.save()
            XCTAssertNotNil(model.errorMessage)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), original)

            resume.continuation.finish()
            let added = await addition.value
            XCTAssertTrue(added)
            XCTAssertFalse(model.isInsertionPending)
            model.save()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(try effectivePATH(of: file), "/keep:/new:/system")
        }
    }

    @MainActor func testBackslashBeforeBlankOrCommentAllowsNextAssignment() async throws {
        for separator in ["\n", "# comment\n"] {
            let original = "PATH=/old\n: \\\n" + separator + "PATH=/last\n"
            try await withPATHFixture(original) { file, model in
                await model.add(path: "/new")
                model.save()
                XCTAssertNil(model.errorMessage)
                XCTAssertEqual(try effectivePATH(of: file), "/last:/new")
            }
        }
    }

    @MainActor func testBackslashBeforeBlankOrCommentAllowsAppendingAtEnd() async throws {
        for separator in ["\n", "# comment\n"] {
            let original = ": \\\n" + separator
            try await withPATHFixture(original) { file, model in
                let added = await model.add(path: "/new")
                XCTAssertTrue(added)
                model.save()
                XCTAssertEqual(try effectivePATH(of: file), "/new:/system")
            }
        }
    }

    @MainActor func testFailedAdditionLeavesUnfinishedBackslashUnchanged() async throws {
        let original = ": \\\n"
        try await withPATHFixture(original) { file, model in
            let added = await model.add(path: "/new")
            XCTAssertFalse(added)
            XCTAssertNotNil(model.errorMessage)
            XCTAssertFalse(model.hasUnsavedChanges)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), original)
        }
    }

    @MainActor func testPipeWithStandardErrorDoesNotAcceptNewPath() async throws {
        let original = ": |&\n  PATH=/piped\n:\n"
        try await withPATHFixture(original) { file, model in
            await model.add(path: "/new")
            model.save()
            XCTAssertNil(model.errorMessage)
            XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).hasPrefix(original))
            XCTAssertEqual(try effectivePATH(of: file), "/new:/piped")
        }
    }

    @MainActor func testImportDeduplicatesQuotedBracedDefaults() async throws {
        try await withPATHFixture(#"PATH="${TOOLS:-/opt}/bin:$PATH""# + "\n") { file, model in
            let input = #"PATH=${TOOLS:-/opt}/bin"#
            let preview = model.previewImport(input)
            XCTAssertTrue(preview.newItems.isEmpty)
            XCTAssertEqual(preview.unchangedCount, 1)
            await model.applyImport(input)
            XCTAssertFalse(model.hasUnsavedChanges)
            XCTAssertEqual(model.entries.count, 1)
            XCTAssertEqual(try effectivePATH(of: file), "/opt/bin:/system")
        }
    }

    @MainActor func testDiscardCancelsPendingInsertion() async throws {
        let started = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let original = "PATH=/keep\n"
        try await withPATHFixture(original, findInsertionPoint: { lines in
            started.continuation.yield(())
            for await _ in resume.stream { break }
            return ShellLineParser.pathInsertionPoint(in: lines)
        }) { file, model in
            defer { resume.continuation.finish() }
            model.remove(try XCTUnwrap(model.entries.last))
            let addition = Task { await model.add(path: "/new") }
            for await _ in started.stream { break }
            XCTAssertTrue(model.isInsertionPending)
            model.discard()

            resume.continuation.finish()
            let added = await addition.value
            XCTAssertFalse(added)
            XCTAssertFalse(model.hasUnsavedChanges)
            XCTAssertEqual(model.entries.map(\.path), ["/keep"])
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), original)
        }
    }

    @MainActor private func withPATHFixture(
        _ original: String,
        findInsertionPoint: @escaping @Sendable ([String]) async -> Int? = { ShellLineParser.pathInsertionPoint(in: $0) },
        run: (URL, PathManagerViewModel) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("zshrc")
        try original.write(to: file, atomically: true, encoding: .utf8)
        let model = PathManagerViewModel(
            configFiles: [file.path],
            backupRoot: root.appendingPathComponent("backups").path,
            findInsertionPoint: findInsertionPoint
        )
        model.load()
        try await run(file, model)
    }

    private func effectivePATH(of file: URL, extraEnvironment: [String: String] = [:]) throws -> String {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-fc", "source \"$1\" && printf '%s' \"$PATH\"", "zsh", file.path]
        shell.environment = ["PATH": "/system", "USER": "example", "GOPATH": "/go", "HOME": "/example"]
            .merging(extraEnvironment) { _, supplied in supplied }
        let output = Pipe()
        shell.standardOutput = output
        try shell.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        shell.waitUntilExit()
        XCTAssertEqual(shell.terminationStatus, 0)
        return String(decoding: data, as: UTF8.self)
    }

    @MainActor func testSaveRollsBackEarlierFilesWhenLaterWriteFails() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        let original = "export PATH=\"/sample:$PATH\""
        try original.write(to: first, atomically: true, encoding: .utf8)
        try original.write(to: second, atomically: true, encoding: .utf8)

        let backups = root.appendingPathComponent("backups")
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: false)
        let blocker = backups.appendingPathComponent(second.lastPathComponent)
        try "block backup creation".write(to: blocker, atomically: true, encoding: .utf8)

        let model = PathManagerViewModel(configFiles: [first.path, second.path], backupRoot: backups.path)
        model.load()
        for entry in model.entries { model.remove(entry) }
        model.save()

        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(model.hasUnsavedChanges)
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), original)
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), original)

        try FileManager.default.removeItem(at: blocker)
        model.save()
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.hasUnsavedChanges)
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "")
    }
}
