import XCTest
@testable import DuoHarness

final class DuoGameMenuTests: XCTestCase {
    func testMenuLabelsAcceptLaunchAndEnvFilePayloads() {
        let words = ["Plus de réglages", "Disposition de la manette", "Tactile", "Défini dans env.txt", "Prendre une capture", "Commandes tactiles", "Modifier les commandes tactiles", "Quitter le jeu", "Codes de triche"]
        for separator in ["\n", "\\n"] {
            let payload = words.joined(separator: separator)
            XCTAssertEqual(GameMenuText.allCases.map { GameMenuText.line($0, in: payload) }, words)
        }
        // Older front ends sending four or five lines keep their translations and fall back to English for newer entries.
        let five = Array(words.prefix(5))
        for separator in ["\n", "\\n"] {
            let payload = five.joined(separator: separator)
            XCTAssertEqual(GameMenuText.allCases.map { GameMenuText.line($0, in: payload) }, five + ["Touch controls", "Edit Touch Controls", "Quit Game", "Cheats"])
        }
        let four = Array(words.prefix(4))
        for separator in ["\n", "\\n"] {
            let payload = four.joined(separator: separator)
            XCTAssertEqual(GameMenuText.allCases.map { GameMenuText.line($0, in: payload) }, four + ["Take Screenshot", "Touch controls", "Edit Touch Controls", "Quit Game", "Cheats"])
        }
    }

    func testMissingMenuLabelsKeepTheirEnglishFallbacks() {
        let defaults = ["More settings on the start screen", "Controller layout", "Tap", "Set in env.txt", "Take Screenshot", "Touch controls", "Edit Touch Controls", "Quit Game", "Cheats"]
        XCTAssertEqual(GameMenuText.allCases.map { GameMenuText.line($0, in: nil) }, defaults)
        let partial = "Plus de réglages\n \t\nTactile"
        XCTAssertEqual(GameMenuText.allCases.map { GameMenuText.line($0, in: partial) },
                       ["Plus de réglages", "Controller layout", "Tactile", "Set in env.txt", "Take Screenshot", "Touch controls", "Edit Touch Controls", "Quit Game", "Cheats"])
        let legacy = "Plus de réglages\\nDisposition de la manette"
        XCTAssertEqual(GameMenuText.allCases.map { GameMenuText.line($0, in: legacy) },
                       ["Plus de réglages", "Disposition de la manette", "Tap", "Set in env.txt", "Take Screenshot", "Touch controls", "Edit Touch Controls", "Quit Game", "Cheats"])
    }
}
