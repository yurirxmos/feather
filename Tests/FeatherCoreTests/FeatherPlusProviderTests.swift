import XCTest
@testable import FeatherCore

final class FeatherPlusProviderTests: XCTestCase {
    private func request(model: String = "fast", image: Data? = Data([0xFF, 0xD8])) -> GenerationRequest {
        GenerationRequest(
            system: "sys",
            turns: [Turn(role: .user, text: "hi")],
            imageJPEG: image,
            model: model,
            maxTokens: 100,
            sessionID: "session-123",
            reasoning: .providerDefault
        )
    }

    func testRequestTargetsPlusWithToken() throws {
        let provider = FeatherPlusProvider(token: "fth_x", baseURL: "https://plus.example.com/")
        let urlRequest = try provider.makeURLRequest(for: request())
        XCTAssertEqual(urlRequest.url?.absoluteString, "https://plus.example.com/v1/chat/completions")
        XCTAssertEqual(urlRequest.value(forHTTPHeaderField: "Authorization"), "Bearer fth_x")
        XCTAssertNil(urlRequest.value(forHTTPHeaderField: "x-opencode-session"))
        // /admin counts which system each account asks from.
        XCTAssertEqual(urlRequest.value(forHTTPHeaderField: "X-Feather-Platform"), "macOS")

        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(urlRequest.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "equilibrado")
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertNil(body["reasoning_effort"])
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.map { $0["role"] as? String }, ["system", "user"])
        XCTAssertNotNil(messages[1]["content"] as? [[String: Any]], "the screenshot is attached")
    }

    func testSendsDirectChannelAndNormalizedVersionToPlus() throws {
        var provider = FeatherPlusProvider(token: "fth_x")
        provider.version = "1.2.3.0"
        let urlRequest = try provider.makeURLRequest(for: request())
        XCTAssertEqual(urlRequest.value(forHTTPHeaderField: "X-Feather-Channel"), "direct")
        XCTAssertEqual(urlRequest.value(forHTTPHeaderField: "X-Feather-Version"), "1.2.3")
        XCTAssertEqual(FeatherPlusProvider.channel, "direct")

        for (raw, expected) in [
            ("1.0.17", "1.0.17"),
            ("v1.2.3", "1.2.3"),
            (" 1.2.3 ", "1.2.3"),
            ("1.2.3.0", "1.2.3"),
            ("1.2.3-beta.1", "1.2.3"),
            ("1.2.3+build", "1.2.3"),
            ("01.02.03", "1.2.3"),
            ("65535.0.65535", "65535.0.65535"),
        ] {
            XCTAssertEqual(FeatherPlusProvider.normalizedVersion(raw), expected, raw)
        }
        for bad in ["", "1.2", "1.2.3.4", "1.2.3.1", "1.2.3-", "1.2.3+", "x.y.z", "1.2.3;evil", "65536.0.0", "1..2", "1.2.3.0.0"] {
            XCTAssertNil(FeatherPlusProvider.normalizedVersion(bad), bad)
        }

        provider.version = "not a version"
        XCTAssertNil(try provider.makeURLRequest(for: request()).value(forHTTPHeaderField: "X-Feather-Version"))
    }

    func testModesSendCanonicalIdsAndLegacyPlaceholdersBecomeEquilibrado() throws {
        let provider = FeatherPlusProvider(token: "fth_x")
        let cases: [(String, String)] = [
            ("rapido", "rapido"),
            ("equilibrado", "equilibrado"),
            ("high", "high"),
            ("fast", "equilibrado"),
            ("premium", "equilibrado"),
            ("something-else", "equilibrado"),
        ]
        for (asked, expected) in cases {
            let urlRequest = try provider.makeURLRequest(for: request(model: asked))
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(urlRequest.httpBody)) as? [String: Any])
            XCTAssertEqual(body["model"] as? String, expected, "asked \(asked)")
        }
        XCTAssertEqual(FeatherPlusProvider.modes, ["rapido", "equilibrado", "high"])
        XCTAssertEqual(FeatherPlusProvider.defaultModel, "equilibrado")
    }

    func testModeSummaryMappingFallsBackToBalanced() {
        for (asked, expected) in [
            ("rapido", "rapido"),
            ("equilibrado", "equilibrado"),
            ("high", "high"),
            ("fast", "equilibrado"),
            ("premium", "equilibrado"),
            ("", "equilibrado"),
            ("   ", "equilibrado"),
            ("unknown", "equilibrado"),
            (" HIGH ", "high"),
        ] {
            XCTAssertEqual(FeatherPlusProvider.mode(for: asked), expected, asked)
        }
    }

    func testModeSummaryTranslationsExistInEnglishAndPortuguese() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Sources/Feather/Localizable.xcstrings"))
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])
        let expected = [
            "Fast — instant answers": "Rápido — respostas na hora",
            "Balanced — everyday writing": "Equilibrado — o dia a dia",
            "High — more care for long or complex text": "High — mais raciocínio em textos longos",
        ]
        for (key, value) in expected {
            let entry = try XCTUnwrap(strings[key] as? [String: Any], key)
            let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any], key)
            let portuguese = try XCTUnwrap(localizations["pt-BR"] as? [String: Any], key)
            let unit = try XCTUnwrap(portuguese["stringUnit"] as? [String: Any], key)
            XCTAssertEqual(unit["value"] as? String, value, key)
        }
    }

    func testStoredPlusModeIsKeptAndLegacyPlaceholderBecomesEquilibrado() throws {
        let name = "FeatherPlusProviderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(ConnectionKind.featherPlus.rawValue, forKey: SettingsKey.connection)
        defaults.set("rapido", forKey: SettingsKey.model)
        XCTAssertEqual(Settings.current(defaults).model, "rapido")
        defaults.set("high", forKey: SettingsKey.model)
        XCTAssertEqual(Settings.current(defaults).model, "high")
        defaults.set("fast", forKey: SettingsKey.model)
        XCTAssertEqual(Settings.current(defaults).model, "equilibrado")
        defaults.set("premium", forKey: SettingsKey.model)
        XCTAssertEqual(Settings.current(defaults).model, "equilibrado")
    }

    func testDebugModeAsksTheProxyForMetadataOnlyWhenEnabled() throws {
        let provider = FeatherPlusProvider(token: "t")
        XCTAssertNil(try provider.makeURLRequest(for: request()).value(forHTTPHeaderField: "X-Feather-Debug"))

        var metadata = request()
        metadata.debug = .metadata
        XCTAssertEqual(try provider.makeURLRequest(for: metadata).value(forHTTPHeaderField: "X-Feather-Debug"), "1")

        var describe = request()
        describe.debug = .describe
        XCTAssertEqual(try provider.makeURLRequest(for: describe).value(forHTTPHeaderField: "X-Feather-Debug"), "describe")
    }

    func testLeavesReasoningToTheServer() {
        XCTAssertFalse(FeatherPlusProvider(token: "t").controlsReasoning)
    }

    func testRequiresTokenAndModel() {
        XCTAssertThrowsError(try FeatherPlusProvider(token: "").makeURLRequest(for: request())) {
            XCTAssertEqual($0 as? LLMError, .missingAPIKey)
        }
        XCTAssertThrowsError(try FeatherPlusProvider(token: "t").makeURLRequest(for: request(model: ""))) {
            XCTAssertEqual($0 as? LLMError, .missingModel)
        }
    }

    func testPreconnectsToHealth() {
        XCTAssertEqual(FeatherPlusProvider(token: "", baseURL: "https://plus.example.com").preconnectURL?.absoluteString, "https://plus.example.com/health")
    }

    func testParsesOpenAICompatibleStream() throws {
        let provider = FeatherPlusProvider(token: "t")
        XCTAssertEqual(try provider.parse(SSEEvent(event: nil, data: #"{"choices":[{"delta":{"content":"Hi"}}]}"#)), .text("Hi"))
        XCTAssertEqual(try provider.parse(SSEEvent(event: nil, data: "[DONE]")), .done)
    }

    func testSettingsBuildPlusProviderFromStoredToken() {
        let store = MemoryCredentialStore()
        let settings = Settings(connection: .featherPlus, model: "fast", hotkey: .optionSpace, includeScreenshot: true, plusBaseURL: "https://plus.example.com")
        XCTAssertFalse(settings.hasCredentials(using: store))
        XCTAssertTrue(store.setPlusToken("fth_x"))
        XCTAssertTrue(settings.hasCredentials(using: store))
        let provider = settings.makeProvider(plusToken: store.plusToken())
        XCTAssertEqual((provider as? FeatherPlusProvider)?.token, "fth_x")
        XCTAssertEqual((provider as? FeatherPlusProvider)?.baseURL, "https://plus.example.com")
    }

    func testStoredPlusConnectionIsKeptNowThatPlusLaunched() throws {
        let name = "FeatherPlusProviderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(ConnectionKind.featherPlus.rawValue, forKey: SettingsKey.connection)
        defaults.set("premium", forKey: SettingsKey.model)

        XCTAssertTrue(FeatherPlus.providerLaunched)
        XCTAssertTrue(FeatherPlus.isProviderEnabled(defaults))
        XCTAssertEqual(Settings.current(defaults).connection, .featherPlus)
        XCTAssertEqual(Settings.current(defaults).model, FeatherPlusProvider.defaultModel, "Plus always uses its own model")
    }

    func testModelSwitchesNeverCarryPlusModels() {
        XCTAssertEqual(Settings.model(afterChangingTo: .featherPlus, preserving: OpenCodeGoProvider.defaultModel), "equilibrado")
        XCTAssertEqual(Settings.model(afterChangingTo: .featherPlus, preserving: "custom-model"), "equilibrado")
        XCTAssertEqual(Settings.model(afterChangingTo: .featherPlus, preserving: "premium"), "equilibrado")
        XCTAssertEqual(Settings.model(afterChangingTo: .featherPlus, preserving: "high"), "equilibrado")
        XCTAssertEqual(Settings.model(afterChangingTo: .openCodeGo, preserving: "premium"), OpenCodeGoProvider.defaultModel)
        XCTAssertEqual(Settings.model(afterChangingTo: .openAI, preserving: "fast"), OpenAIProvider.defaultModel)
        XCTAssertEqual(Settings.model(afterChangingTo: .openAI, preserving: "rapido"), OpenAIProvider.defaultModel)
    }
}
