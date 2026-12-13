One palette, every surface: resolve the current desktop theme once, write it into
the apps you use locally, and push it to other machines over SSH.

## Theme sources

- **Omarchy** (default when present): reads the theme Omarchy has already
  rendered in `~/.local/state/omarchy/current/theme/` — `colors.toml` for the
  palette, `ghostty.conf` for the exact 16-colour ANSI map plus cursor and
  selection colours. No VS Code theme is read, and the palette is used verbatim
  (the VS Code contrast harmonization is skipped, since Omarchy palettes are
  authored).
- **VS Code** (macOS and anything without Omarchy): reads `settings.json` and
  the active theme extension, exactly as before.
- `--source auto|omarchy|vscode` selects explicitly; `auto` is the default and
  prefers Omarchy.

## Targets

- Cursor GUI, VS Code-family forks (only when installed)
- Ghostty (skipped on Omarchy, which owns its Ghostty theming)
- Brave / Chromium / Chrome / Edge toolbar colour (managed Chromium policy; on
  Omarchy it runs `omarchy-theme-set-browser`, which also refreshes running
  browsers)
- Brave / Chromium new tab background (solid toolbar colour; tiny unpacked
  extension, see below)
- Discord web app page content (Brave, see below)
- Herdr, Hermes, OpenCode CLI/TUI (selection set to `system`, like Omarchy), Codex
  TUI, Antigravity (only when configured)
- LazyVim/Neovim (Omarchy's rendered `neovim.lua` spec; running sessions
  reload live, see below)
- **Home Assistant** (see below)

## Home Assistant

The receiver on the HA host writes `themes/omarchy.yaml` into the config dir
(`/srv/homeassistant/config` by default), then — when a token is available —
calls `frontend.reload_themes` and `frontend.set_theme(name=omarchy)` on the
loopback API. The theme name is stable, so switching Omarchy themes never
requires re-selecting it in Home Assistant.

One-time setup: create a long-lived access token (profile → Security →
Long-lived access tokens) and store it `0600` at
`~/.config/theme-sync/home-assistant.token`. Without it the theme is still
installed, with a warning; reload and selection are skipped.

## Multi-device sync

`~/.config/theme-sync/config.sh` (or `$THEME_SYNC_CONFIG`) supplies defaults so
a bare `--watch` does everything:

```sh
THEME_SYNC_SOURCE="auto"
THEME_SYNC_REMOTES=(
    # cd into the repo so mise resolves its pinned toolchain when the command
    # runs from a systemd user unit (cwd=$HOME, no mise.toml there).
    "cmd:cd $HOME/programming/infrastructure && ./scripts/ssh-as-operator.sh personal ha"
    # The agent harness runs OpenCode/Herdr/Hermes as the `agent` user, so the
    # receiver has to run there too. %CMD% is replaced by the receiver command.
    "cmd:cd $HOME/programming/infrastructure && ./scripts/ssh-as-operator.sh personal agent-harness \"sudo -H -u agent %CMD%\""
)
HA_THEME_NAME="omarchy"
HA_TOKEN_FILE="$HOME/.config/theme-sync/home-assistant.token"
```

Remote specs:

- `user@host` — plain `ssh` with `BatchMode=yes`.
- `cmd:<command>` — anything that behaves like `ssh host <cmd>`; use it for
  hosts reached through a wrapper (Vault-signed certificates, jump hosts).
  `%CMD%` is replaced by the receiver command, so the spec can wrap it — e.g.
  run the receiver as another user with `sudo -H -u agent %CMD%`.

Remotes only apply the targets that exist there; each needs `python3` and `jq`.
Theme extensions under 15 MB are bundled with the push for editors without a
CLI.

## Watch and autostart

`--watch` polls the source every 2 s. On Omarchy the fingerprint is
`theme.name` + `theme.generation`, so a `omarchy theme set` triggers a sync
(local and all remotes) immediately without a filesystem watcher. Elsewhere it
polls VS Code settings and the system appearance, as before.

`--install-autostart` writes `~/.config/systemd/user/theme-sync.service`
(`WantedBy=graphical-session.target` where available, else `default.target`),
enables it, and starts it. The unit puts `~/.local/bin` and the mise shims on
PATH so agent CLIs resolve.

## Brave / Chromium

Chromium-family browsers take their toolbar colour from a managed policy:
`{"BrowserThemeColor": "#1a1b26", "BrowserColorScheme": "device"}` in
`/etc/brave/policies/managed/color.json` (likewise chromium/chrome/edge).

On Omarchy the sync calls `omarchy-theme-set-browser`, which reads the rendered
theme, writes every installed browser's `color.json` through Omarchy's
passwordless sudoers helper, and refreshes running browsers with
`--refresh-platform-policy`. Elsewhere it writes Brave's policy directly when
the host allows passwordless sudo.

Brave must already have a managed-policy root; the sync will not create one
(that would hand the browser a policy root it would not otherwise have). If it
is missing, the sync prints the one-time fix:

```bash
sudo install -d -m 0755 /etc/brave/policies/managed
```

## New tab page

Chromium has no policy for the new tab background colour, so the sync writes a
tiny unpacked extension to `~/.config/theme-sync/newtab/` and registers it in
`~/.config/brave-flags.conf` with the same `--load-extension` mechanism Omarchy
uses for its web-app extensions. It overrides the new tab with an otherwise
empty page painted in the toolbar colour — the rendered `chromium.theme` on
Omarchy, or `BG` elsewhere — so the tab matches the browser toolbar exactly.
Every new tab loads the current colour immediately, and an already-open new tab
repaints within a second because the page re-reads `theme.json`.

Chrome 138+ adds a footer naming an extension that overrides the new tab. It is
browser UI, not part of the page, and has no policy, so the sync also adds
`--disable-features=NtpFooter` to the same flags file.

This replaces Brave's own new tab content (shortcuts, cards, background
images). Opt out with `NEWTAB_SYNC=0` in the config file; remove the
`theme-sync/newtab` entry and `--disable-features=NtpFooter` from
`brave-flags.conf`, and delete `~/.config/theme-sync/newtab/` to remove it
entirely. `NEWTAB_EXT_DIR` and `NEWTAB_FLAGS_CONF` override the extension
directory and flags file. On macOS, or without Brave, the target skips.

The first registration shares the Discord extension's one-time restart:
`--load-extension` and `--disable-features` are read when Brave starts. After
that, palette changes are live immediately.

## Discord web app

The Omarchy Discord app is a Brave `--app` window (`omarchy-launch-webapp`), so
its toolbar already follows the browser policy above. The page content is
themed separately, because Discord has no way to import a palette:

- A small unpacked extension is written to `~/.config/theme-sync/discord/` and
  registered in `~/.config/brave-flags.conf`, the same `--load-extension`
  mechanism Omarchy uses for its own web-app extensions. It injects CSS only —
  it never calls Discord's API or touches the account, and it matches nothing
  except `discord.com`, `ptb.discord.com` and `canary.discord.com`.
- The sync regenerates `theme.css` there from the resolved palette, mapping it
  onto Discord's `--primary-*`/`--brand-*` scales (hex and the `-hsl` triplet
  forms) plus the semantic tokens (`--background-*`, `--text-*`, `--interactive-*`,
  and so on) for both light and dark themes. It also maps Discord's newer
  100-stop `--neutral-*` design scale — the source of the chat, rail, input,
  border and text colours in the refreshed UI — and the newer
  `--interactive-*`, `--input-*` and `--background-surface-*` families. The
  rules match Discord's `theme-dark`/`theme-midnight`/`theme-light` wrappers, not
  just `:root`, because that is where Discord declares those variables.
- The extension re-reads that file every few seconds, so a theme switch repaints
  a running Discord with no restart.

One-time setup: the `--load-extension` flag is process-wide, so Brave must be
restarted once after the first registration of the new tab or Discord
extension. The sync says so when it applies. After that, palette changes are
live.

Notes:

- Discord's Nitro "client themes" are a server-side five-colour gradient, not
  CSS, and cannot express the palette. If one is active it will fight this
  sync — set Appearance to a plain Dark/Light theme.
- Opt out with `DISCORD_SYNC=0` in `~/.config/theme-sync/config.sh`. The
  extension then keeps applying the last generated palette; remove the
  `theme-sync/discord` entry from `brave-flags.conf` and delete
  `~/.config/theme-sync/discord/` to remove it entirely.
- `DISCORD_EXT_DIR` and `DISCORD_FLAGS_CONF` override the extension directory
  and the flags file (the latter for Chromium-family browsers with a different
  flags file). On macOS, or without Brave, the target skips.

## Omarchy-owned targets

On Omarchy the sync deliberately leaves alone the apps Omarchy already themes,
so the two systems do not fight:

- **Ghostty** — skipped on Omarchy; it renders and owns `~/.config/ghostty`.
- **Neovim/LazyVim** — skipped on Omarchy; it renders `theme/neovim.lua`, and
  `~/.config/nvim/lua/plugins/theme.lua` links to it. A non-Omarchy receiver
  has no renderer, so it gets the same spec from the push (see below).
- Everything else (Herdr, Hermes, Codex, Antigravity, Home Assistant, browser
  policy) still applies.

The same rule runs inside a remote receiver: an Omarchy host themes itself.

OpenCode is handled the way Omarchy does it: its theme is set to `system` and it
inherits the palette from the terminal (or Herdr panes) that the sync themes. No
generated OpenCode theme file is written, so there is nothing to keep in sync —
and a running TUI is reloaded with `SIGUSR2` after the change.

If another tool manages `~/.config/opencode/cli.json` (an Ansible role, a
dotfiles template), do not let it pin a theme name while the sync owns the
selection — point it at `sync-theme` or make it stop managing the file,
otherwise the next converge silently reverts the theme.

## LazyVim on non-Omarchy hosts

Omarchy's theme switch rewrites `theme/neovim.lua`; LazyVim's config change
detection notices the changed spec and reloads the colorscheme, so a running
editor follows the desktop theme without a restart.

The agent-harness guest has no Omarchy renderer of its own, so the sync pushes
the source host's rendered `neovim.lua` and writes it to whatever
`~/.config/nvim/lua/plugins/theme.lua` points at (or to that file when it is
not a symlink). LazyVim applies it the same way within about two seconds. If the
guest has no LazyVim config, the target skips; if the source is VS Code rather
than Omarchy, there is no rendered spec to push, so it skips too.

## Notes

- A remote push includes the resolved palette and, when configured, the HA
  token. Only list your own machines.
- macOS paths (`~/Library/Application Support`) are unchanged; Ghostty and the
  editor forks still work there.
- Debugging: `--emit-payload` prints exactly what would be sent to a remote.
