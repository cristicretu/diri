@testable import DiriPhone
import XCTest

/// Models are named as the Mac's picker names them. The names are those of
/// `test_model_line_names_and_order` in `diri-odin/src/model_line_tests.odin`.
final class ModelTitleTests: XCTestCase {
    func testNamesAreTheMacs() {
        let cases: [(provider: String, id: String, label: String, want: String)] = [
            ("claude", "claude-opus-5-5", "Claude Opus 5.5", "Opus 5.5"),
            ("claude", "claude-opus-5-5", "Claude Opus", "Opus 5.5"),
            ("claude", "claude-haiku-4-5-20251001", "Claude Haiku", "Haiku 4.5"),
            ("claude", "claude-opus-4-1", "claude-opus-4-1", "claude-opus-4-1"),
            ("codex", "gpt-6.3-astra", "GPT-6.3-Astra", "Astra 6.3"),
            ("codex", "gpt-6.1-terra", "GPT-6.1 Terra", "Terra 6.1"),
            ("codex", "gpt-5.3-codex-spark", "GPT-5.3-Codex-Spark", "Codex Spark 5.3"),
            ("codex", "gpt-5.4", "GPT-5.4", "GPT-5.4"),
            ("gemini", "gemini-4-neon-high", "Gemini Neon", "Neon 4"),
            ("gemini", "gemini-helium-high", "Gemini Helium", "Helium"),
            ("gemini", "gemini-4-hydrogen-high", "Gemini 4 Hydrogen (High)", "Hydrogen 4 (High)"),
            ("gemini", "gemini-pro-orchestrator", "Orchestrator (Carbon)", "Orchestrator (Carbon)"),
            ("codex", "codex-default", "Codex (default)", "Codex default"),
            ("grok", "grok-4.5", "Grok 4.5", "Grok 4.5"),
        ]
        for item in cases {
            XCTAssertEqual(ModelTitle(item.label, id: item.id, provider: item.provider).text, item.want, item.label)
        }
    }

    /// The composer draws the version quieter than the name.
    func testTheVersionStandsAlone() {
        let neon = ModelTitle("Gemini Neon", id: "gemini-4-neon-high", provider: "gemini")
        XCTAssertEqual(neon, ModelTitle(name: "Neon", version: "4"))
        XCTAssertEqual(ModelTitle("Claude Opus 5.5", id: "", provider: "claude-code").text, "Opus 5.5", "a session's kind says whose it is too")
    }
}
