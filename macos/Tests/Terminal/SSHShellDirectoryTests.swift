import Foundation
import Testing
@testable import Ghostty

@Suite
struct SSHShellDirectoryTests {
    private let sessionID = "0123456789abcdef0123456789abcdef"

    @Test func directoryReportsAreScopedToTheSession() {
        #expect(PaneSSHSession.directory(from: sessionID + "/folder with spaces", sessionID: sessionID)
                == "/folder with spaces")
        #expect(PaneSSHSession.directory(from: "1123456789abcdef0123456789abcdef/other", sessionID: sessionID) == nil)
        #expect(PaneSSHSession.directory(from: sessionID + "/control\u{1b}", sessionID: sessionID) == nil)
        #expect(PaneSSHSession.directory(from: sessionID + "../relative", sessionID: sessionID) == nil)
    }

    @Test func automaticShellReportsAreScopedToTheSession() {
        #expect(PaneSSHSession.shellPID(from: sessionID + "@12345", sessionID: sessionID) == 12345)
        #expect(PaneSSHSession.shellPID(from: sessionID + "@1", sessionID: sessionID) == nil)
        #expect(PaneSSHSession.shellPID(from: sessionID + "@123/dir", sessionID: sessionID) == nil)
        #expect(PaneSSHSession.shellPID(from: "1123456789abcdef0123456789abcdef@12345", sessionID: sessionID) == nil)
    }

    @Test func zshReportsBeforeTheNextPrompt() throws {
        let script = SSHShellDirectoryHook.zsh.command(sessionID: sessionID) + "; cd /private/tmp && true"
        let output = try run(shell: "/bin/zsh", arguments: ["-f", "-c", script])
        #expect(output.contains("\u{1b}]7;ghostty-ssh-cwd://\(sessionID)/private/tmp\u{7}"))
    }

    @Test func bashPreservesAnExistingPromptCommand() throws {
        let command = SSHShellDirectoryHook.bash.command(sessionID: sessionID)
        let script = "PROMPT_COMMAND='echo original-prompt'; \(command); cd /private/tmp; eval \"$PROMPT_COMMAND\""
        let output = try run(shell: "/bin/bash", arguments: ["--noprofile", "--norc", "-c", script])
        #expect(output.contains("\u{1b}]7;ghostty-ssh-cwd://\(sessionID)/private/tmp\u{7}"))
        #expect(output.contains("original-prompt"))
    }

    private func run(shell: String, arguments: [String]) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = arguments
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return try #require(String(data: data, encoding: .utf8))
    }
}
