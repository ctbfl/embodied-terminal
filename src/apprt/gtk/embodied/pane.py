"""Linux desktop features attached to a GTK terminal surface."""

import subprocess
from threading import Thread

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Gdk", "4.0")
from gi.repository import Gdk, Gio, GLib, Gtk

from .session import Session, Target, Unconfirmed

ERRORS = (OSError, ValueError, subprocess.SubprocessError, Unconfirmed, GLib.Error)


def background(work, done, failed):
    """Run blocking file and SSH operations outside the GTK main thread."""
    def run():
        try:
            result = work()
        except ERRORS as exc:
            GLib.idle_add(failed, exc)
        else:
            GLib.idle_add(done, result)
    Thread(target=run, daemon=True).start()


def tracking_command(shell, session):
    report = r"""[[ $PWD != *[[:cntrl:]]* ]] && builtin printf '\033]7;ghostty-ssh-cwd://%s%s\007' "$__embodied_id" "$PWD";"""
    if shell == "bash":
        return ('__embodied_pwd() { local s=$?; ' + report + ' return "$s"; }; '
                'if [[ -z ${__embodied_id-} ]]; then case $(declare -p PROMPT_COMMAND 2>/dev/null) in '
                '\'declare -a \'*) PROMPT_COMMAND=(__embodied_pwd "${PROMPT_COMMAND[@]}");; '
                '*) PROMPT_COMMAND="__embodied_pwd;${PROMPT_COMMAND-}";; esac; fi; '
                f'__embodied_id={session}; __embodied_pwd')
    if shell == "zsh":
        return (f"typeset -g __embodied_id={session}; " + "__embodied_pwd() { " + report +
                " return 0; }; autoload -Uz add-zsh-hook; add-zsh-hook chpwd __embodied_pwd; "
                "add-zsh-hook precmd __embodied_pwd; __embodied_pwd")
    if shell == "fish":
        return (f"set -g __embodied_id {session}; "
                "function __embodied_pwd --on-variable PWD --on-event fish_prompt; "
                "if not string match -rq '[[:cntrl:]]' -- \"$PWD\"; "
                r"""printf '\033]7;ghostty-ssh-cwd://%s%s\007' "$__embodied_id" "$PWD"; end; end; __embodied_pwd""")
    raise ValueError(shell)


class Pane:
    def __init__(self, surface, render, title, machine, directory, tty):
        self.surface = surface.weak_ref()
        self.render = render.weak_ref()
        self.machine = machine.weak_ref()
        self.title = title.weak_ref()
        self.session = Session(directory, tty)
        self.closed = False
        self.actions = Gio.SimpleActionGroup()
        surface.insert_action_group("embodied", self.actions)
        self.action("label", self.edit_title)
        for shell in ("bash", "zsh", "fish"):
            self.action("track-" + shell, lambda shell=shell: self.track(shell))

    def action(self, name, callback):
        action = Gio.SimpleAction.new(name, None)
        action.connect("activate", lambda *_: callback())
        self.actions.add_action(action)

    def edit_title(self):
        def focus():
            if not self.closed:
                self.title().grab_focus()
                self.title().select_region(0, -1)
        GLib.idle_add(focus)

    def alert(self, error):
        if self.closed:
            return
        dialog = Gtk.AlertDialog(message=str(error))
        dialog.show(self.surface().get_root())

    def track(self, shell):
        def copy(target):
            if self.closed:
                return
            if not isinstance(target, Target):
                self.alert(Unconfirmed())
                return
            self.surface().get_clipboard().set(tracking_command(shell, target.session))
            self.alert(f"Tracking command copied. Run it in {shell} on {target.name}.")
        background(self.session.resolve, copy, self.alert)

    def report(self, value, x, y):
        return self.session.report(value)

    def close(self):
        self.closed = True
        surface = self.surface()
        if surface:
            surface.insert_action_group("embodied", None)
        for name in self.actions.list_actions():
            self.actions.remove_action(name)
