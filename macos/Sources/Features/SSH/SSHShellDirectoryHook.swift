import Foundation

enum SSHShellDirectoryHook: String, CaseIterable {
    case zsh, bash, fish

    /// The ID is validated by PaneSSHSession before creating an upload target.
    /// Copy a one-line command so the user can enable it at a remote prompt.
    func command(sessionID: String) -> String {
        let shellReport = """
        [[ $PWD != *[[:cntrl:]]* ]] && builtin printf '\\033]7;ghostty-ssh-cwd://%s%s\\007' "$__ghostty_ssh_id" "$PWD";
        """
        switch self {
        case .zsh:
            return [
                "typeset -g __ghostty_ssh_id=\(sessionID);",
                "__ghostty_ssh_pwd() { \(shellReport) return 0; };",
                "autoload -Uz add-zsh-hook;",
                "add-zsh-hook chpwd __ghostty_ssh_pwd; add-zsh-hook precmd __ghostty_ssh_pwd;",
                "__ghostty_ssh_pwd",
            ].joined(separator: " ")
        case .bash:
            return [
                "__ghostty_ssh_pwd() { local __ghostty_status=$?; \(shellReport) return \"$__ghostty_status\"; };",
                "if [[ -z ${__ghostty_ssh_id-} ]]; then",
                "case $(declare -p PROMPT_COMMAND 2>/dev/null) in",
                "'declare -a '*) PROMPT_COMMAND=(__ghostty_ssh_pwd \"${PROMPT_COMMAND[@]}\");;",
                "*) PROMPT_COMMAND=\"__ghostty_ssh_pwd;${PROMPT_COMMAND-}\";; esac; fi;",
                "__ghostty_ssh_id=\(sessionID); __ghostty_ssh_pwd",
            ].joined(separator: " ")
        case .fish:
            return [
                "set -g __ghostty_ssh_id \(sessionID);",
                "function __ghostty_ssh_pwd --on-variable PWD --on-event fish_prompt;",
                "if not string match -rq '[[:cntrl:]]' -- \"$PWD\";",
                "printf '\\033]7;ghostty-ssh-cwd://%s%s\\007' \"$__ghostty_ssh_id\" \"$PWD\";",
                "end; end; __ghostty_ssh_pwd",
            ].joined(separator: " ")
        }
    }
}
