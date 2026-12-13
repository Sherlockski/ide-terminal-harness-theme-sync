#!/bin/bash

SELF_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(dirname "$SELF_PATH")"

# ── Platform detection ─────────────────────────────────────────────────────
# SYNC_OS overrides the detected OS. This exists so the remote receiver
# (--apply-remote) can be tested on a machine of the other platform, e.g.:
#   HOME=/tmp/fakehome SYNC_OS=Linux bash payload.sh --apply-remote
REMOTE_OS="${SYNC_OS:-$(uname -s)}"
case "$REMOTE_OS" in
    Darwin)
        IS_MACOS=1
        APP_SUPPORT_DIR="$HOME/Library/Application Support"
        ;;
    *)
        IS_MACOS=0
        APP_SUPPORT_DIR="$HOME/.config"
        ;;
esac

# ── Optional user config ───────────────────────────────────────────────────
# ~/.config/theme-sync/config.sh (or $THEME_SYNC_CONFIG) may set defaults so a
# bare `sync_theme.sh --watch` does everything:
#   THEME_SYNC_SOURCE=auto|omarchy|vscode
#   THEME_SYNC_REMOTES=( "user@host" "cmd:ssh-as-operator.sh personal ha" )
#   HA_URL, HA_TOKEN_FILE, HA_THEME_NAME, HA_CONFIG_DIR, HA_INSECURE
THEME_SYNC_CONFIG="${THEME_SYNC_CONFIG:-$HOME/.config/theme-sync/config.sh}"
# shellcheck source=/dev/null
[ -r "$THEME_SYNC_CONFIG" ] && . "$THEME_SYNC_CONFIG"

# ── Theme source ───────────────────────────────────────────────────────────
# "omarchy" reads Omarchy's rendered palette; "vscode" is the original path.
# "auto" prefers Omarchy when its state directory is present.
THEME_SYNC_SOURCE="${THEME_SYNC_SOURCE:-auto}"
OMARCHY_STATE_DIR="${OMARCHY_STATE_DIR:-$HOME/.local/state/omarchy/current}"
THEME_SOURCE_RESOLVED=""

# Home Assistant target (applied by whichever receiver runs on the HA host).
HA_URL="${HA_URL:-http://127.0.0.1:8123}"
HA_THEME_NAME="${HA_THEME_NAME:-omarchy}"
HA_CONFIG_DIR="${HA_CONFIG_DIR:-}"
HA_INSECURE="${HA_INSECURE:-0}"
HA_TOKEN_FILE="${HA_TOKEN_FILE:-$HOME/.config/theme-sync/home-assistant.token}"
HA_TOKEN="${HA_TOKEN:-}"
if [ -z "$HA_TOKEN" ] && [ -r "$HA_TOKEN_FILE" ]; then
    HA_TOKEN=$(tr -d '\r\n' < "$HA_TOKEN_FILE")
fi

# Portable in-place edit — BSD and GNU sed disagree about `-i`
sed_inplace() {
    local script="$1" file="$2"
    [ -f "$file" ] || return 0
    sed "$script" "$file" > "$file.st-tmp.$$" && mv -f "$file.st-tmp.$$" "$file"
}

GHOSTTY_CONFIG="$HOME/.config/ghostty/config"

VSCODE_SETTINGS="$APP_SUPPORT_DIR/Code/User/settings.json"

# Fork editors that share the VS Code marketplace
# Each entry: "name|settings_path|extensions_dir|cli_binary"
if [ "$IS_MACOS" = 1 ]; then
    FORKS=(
        "Antigravity|$APP_SUPPORT_DIR/Antigravity/User/settings.json||"
        "Antigravity IDE|$APP_SUPPORT_DIR/Antigravity IDE/User/settings.json|$HOME/.antigravity-ide/extensions|/Applications/Antigravity IDE.app/Contents/Resources/app/bin/antigravity-ide"
        "Cursor|$APP_SUPPORT_DIR/Cursor/User/settings.json|$HOME/.cursor/extensions|cursor"
        "OpenCode|$APP_SUPPORT_DIR/OpenCode/User/settings.json|$HOME/.opencode/extensions|"
    )
else
    FORKS=(
        "Antigravity|$APP_SUPPORT_DIR/Antigravity/User/settings.json||"
        "Antigravity IDE|$APP_SUPPORT_DIR/Antigravity IDE/User/settings.json|$HOME/.antigravity-ide/extensions|antigravity-ide"
        "Cursor|$APP_SUPPORT_DIR/Cursor/User/settings.json|$HOME/.cursor/extensions|cursor"
        "OpenCode|$APP_SUPPORT_DIR/OpenCode/User/settings.json|$HOME/.opencode/extensions|"
    )
fi

# Extension directories to search for theme files
EXTENSION_DIRS=(
    "$HOME/.vscode/extensions"
    "$HOME/.vscode-insiders/extensions"
    "$HOME/.vscode-oss/extensions"
    "$HOME/.vscode-server/extensions"
    "$HOME/.cursor/extensions"
    "$HOME/.antigravity/extensions"
    "$HOME/.codex/extensions"
    "$HOME/.opencode/extensions"
)
if [ "$IS_MACOS" = 1 ]; then
    # VS Code built-in themes (Quiet Light, Default Dark Modern, etc.)
    EXTENSION_DIRS+=(
        "/Applications/Visual Studio Code.app/Contents/Resources/app/extensions"
        "/Applications/Visual Studio Code - Insiders.app/Contents/Resources/app/extensions"
    )
else
    EXTENSION_DIRS+=(
        "/usr/share/code/resources/app/extensions"
        "/usr/share/code-insiders/resources/app/extensions"
    )
fi

# ── Helpers ────────────────────────────────────────────────────────────────
strip_alpha() { sed 's/^\(#[0-9a-fA-F]\{6\}\).*/\1/'; }

# Returns WCAG contrast ratio (e.g. "4.50") between two hex colours.
check_contrast() {
    python3 -c "
fg = '$1'
bg = '$2'
def rel_lum(h):
    h = h.lstrip('#')
    r, g, b = int(h[0:2], 16)/255, int(h[2:4], 16)/255, int(h[4:6], 16)/255
    def lin(c):
        return c/12.92 if c <= 0.04045 else ((c+0.055)/1.055)**2.4
    return 0.2126*lin(r) + 0.7152*lin(g) + 0.0722*lin(b)
l1, l2 = rel_lum(fg), rel_lum(bg)
if l1 < l2: l1, l2 = l2, l1
print(f'{(l1+0.05)/(l2+0.05):.2f}')
" 2>/dev/null
}

_clean_json() {
    python3 -c "
import sys, re

t = sys.stdin.read()

# 1. Remove // comments (full-line and inline) outside quoted strings
result = []
for line in t.split('\n'):
    in_string = False
    escape = False
    for i, ch in enumerate(line):
        if escape:
            escape = False
            continue
        if ch == '\\\\':
            escape = True
            continue
        if ch == '\"':
            in_string = not in_string
            continue
        if ch == '/' and i + 1 < len(line) and line[i + 1] == '/' and not in_string:
            line = line[:i]
            break
    result.append(line)
t = '\n'.join(result)

# 2. Remove trailing commas before ] or }
t = re.sub(r',\s*([\]}])', r'\1', t)

# 3. Remove trailing commas after } before ] or }  (e.g.  },\n    ]  ->  }\n    ])
t = re.sub(r'}\s*,\s*([\]}])', r'}\n\1', t)
# Also handle ] before ]  (e.g.  ],\n    ]  ->  ]\n    ])
t = re.sub(r'\]\s*,\s*\]', r']]', t)

sys.stdout.write(t)
" 2>/dev/null
}

ensure_dependencies() {
    local missing=()
    local cmd pkg

    for cmd in python3 jq; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done

    if [ ${#missing[@]} -eq 0 ]; then
        return 0
    fi

    echo "Missing required dependencies: ${missing[*]}"

    if command -v brew >/dev/null 2>&1; then
        echo "Attempting to install them with Homebrew..."
        for cmd in "${missing[@]}"; do
            case "$cmd" in
                python3) pkg="python@3" ;;
                jq) pkg="jq" ;;
                *) pkg="$cmd" ;;
            esac

            if ! brew install "$pkg"; then
                echo "Failed to install $pkg. Please install it manually and rerun the script."
                exit 1
            fi
        done

        echo "Dependencies installed successfully."
        return 0
    fi

    echo "Homebrew is not available. Please install the missing dependencies manually and rerun the script."
    exit 1
}

# ── Resolved theme globals ─────────────────────────────────────────────────
# resolve_theme() fills these in; apply_targets() consumes them. In
# --apply-remote (receiver) mode they come from the SSH payload instead.
#
#   ACTIVE_THEME               theme label, e.g. "Default Dark Modern"
#   THEME_MODE                 THEME_MODE_DARK | THEME_MODE_LIGHT
#   BG FG CURSOR               core colours (#rrggbb)
#   SELECTION_BG SELECTION_FG LINE_HIGHLIGHT FIND_MATCH_BG FIND_MATCH_FG
#   ANSI_*                     16 terminal palette colours
#   ACCENT                     single accent colour
#   COLORS                     compact JSON of the theme's .colors map
#   TOKEN_FGS                  comma-separated tokenColors/semantic foregrounds
#   EXTENSION_ID EXTENSION_DIR marketplace id + source dir of theme extension
VSCODE_AUTO_DETECT=""
VSCODE_PREFERRED_LIGHT=""
VSCODE_PREFERRED_DARK=""
TOKEN_FGS=""
# Optional palette extras (Omarchy source); empty for the VS Code source.
DEEP_BG=""
DARKEST_BG=""
SECONDARY_FG=""
MUTED=""
# Omarchy's rendered LazyVim theme spec (theme/neovim.lua), base64-encoded.
# Omarchy writes it on the host, but a non-Omarchy receiver has no renderer, so
# the sync pushes the same spec and the receiver writes it where its LazyVim
# config looks for it. Base64 keeps the Lua text out of the shell payload.
NEOVIM_THEME_SPEC_B64=""

# Assigned dynamically in resolve_theme()/load_payload_vars()
ANSI_Black="" ANSI_Red="" ANSI_Green="" ANSI_Yellow=""
ANSI_Blue="" ANSI_Magenta="" ANSI_Cyan="" ANSI_White=""
ANSI_BrightBlack="" ANSI_BrightRed="" ANSI_BrightGreen="" ANSI_BrightYellow=""
ANSI_BrightBlue="" ANSI_BrightMagenta="" ANSI_BrightCyan="" ANSI_BrightWhite=""

resolve_theme() {
    case "$THEME_SYNC_SOURCE" in
        omarchy) resolve_theme_omarchy ;;
        vscode) resolve_theme_vscode ;;
        auto)
            if [ -r "$OMARCHY_STATE_DIR/theme/colors.toml" ]; then
                resolve_theme_omarchy
            else
                resolve_theme_vscode
            fi
            ;;
        *)
            echo "error: unknown theme source '$THEME_SYNC_SOURCE' (use auto|omarchy|vscode)" >&2
            exit 1
            ;;
    esac
}

# Read a flat `key = "value"` pair from a TOML file (Omarchy's colors.toml is flat).
omarchy_toml_get() {
    local key="$1" file="$2"
    awk -F'=' -v key="$key" '
        $1 ~ "^[[:space:]]*" key "[[:space:]]*$" {
            v = $2
            gsub(/^[[:space:]"]+|[[:space:]"]+$/, "", v)
            print v
            exit
        }' "$file" 2>/dev/null
}

# Resolve colours from the theme Omarchy has already rendered for the current
# theme. The rendered directory is the source of truth: colors.toml carries the
# palette, ghostty.conf carries the exact 16-colour ANSI mapping and the cursor
# /selection colours. No VS Code theme is read, and no harmonization is applied
# (Omarchy palettes are authored, not scraped).
resolve_theme_omarchy() {
    local theme_dir="$OMARCHY_STATE_DIR/theme"
    local colors="$theme_dir/colors.toml"

    if [ ! -r "$colors" ]; then
        echo "Omarchy theme state not found at $colors — falling back to VS Code" >&2
        resolve_theme_vscode
        return
    fi

    THEME_SOURCE_RESOLVED="omarchy"
    VSCODE_AUTO_DETECT="" VSCODE_PREFERRED_LIGHT="" VSCODE_PREFERRED_DARK=""
    EXTENSION_ID="" EXTENSION_DIR="" TOKEN_FGS=""
    SOURCE_SETTINGS="$colors"
    FOUND_FILE="$colors"

    ACTIVE_THEME=$(cat "$OMARCHY_STATE_DIR/theme.name" 2>/dev/null || echo "omarchy")

    if [ "$(omarchy_toml_get mode "$colors")" = "light" ]; then
        THEME_MODE="THEME_MODE_LIGHT"
    else
        THEME_MODE="THEME_MODE_DARK"
    fi

    BG=$(omarchy_toml_get background "$colors")
    FG=$(omarchy_toml_get foreground "$colors")
    CURSOR=$(omarchy_toml_get accent "$colors")
    SELECTION_BG=$(omarchy_toml_get selection "$colors")
    SELECTION_FG=$(omarchy_toml_get bright_foreground "$colors")
    LINE_HIGHLIGHT=$(omarchy_toml_get lighter_background "$colors")
    FIND_MATCH_BG=$(omarchy_toml_get yellow "$colors")
    FIND_MATCH_FG=$(omarchy_toml_get background "$colors")
    ACCENT=$(omarchy_toml_get accent "$colors")
    DEEP_BG=$(omarchy_toml_get dark_background "$colors")
    DARKEST_BG=$(omarchy_toml_get darker_background "$colors")
    SECONDARY_FG=$(omarchy_toml_get dark_foreground "$colors")
    MUTED=$(omarchy_toml_get muted "$colors")

    [ -n "$BG" ] || BG="#1a1b26"
    [ -n "$FG" ] || FG="#c0caf5"
    [ -n "$SELECTION_BG" ] || SELECTION_BG=$(omarchy_toml_get muted "$colors")
    [ -n "$LINE_HIGHLIGHT" ] || LINE_HIGHLIGHT=$(omarchy_toml_get dark_background "$colors")
    [ -n "$ACCENT" ] || ACCENT="$FG"

    # Exact ANSI mapping from Omarchy's rendered Ghostty config, when present.
    local ghostty="$theme_dir/ghostty.conf"
    if [ -r "$ghostty" ]; then
        local pair idx hex
        while IFS= read -r pair; do
            idx="${pair%%=*}"
            hex="${pair#*=}"
            case "$idx" in
                0) ANSI_Black="$hex" ;; 1) ANSI_Red="$hex" ;;
                2) ANSI_Green="$hex" ;; 3) ANSI_Yellow="$hex" ;;
                4) ANSI_Blue="$hex" ;; 5) ANSI_Magenta="$hex" ;;
                6) ANSI_Cyan="$hex" ;; 7) ANSI_White="$hex" ;;
                8) ANSI_BrightBlack="$hex" ;; 9) ANSI_BrightRed="$hex" ;;
                10) ANSI_BrightGreen="$hex" ;; 11) ANSI_BrightYellow="$hex" ;;
                12) ANSI_BrightBlue="$hex" ;; 13) ANSI_BrightMagenta="$hex" ;;
                14) ANSI_BrightCyan="$hex" ;; 15) ANSI_BrightWhite="$hex" ;;
            esac
        done <<< "$(awk '/^palette[[:space:]]*=/{
            v = $0
            gsub(/[[:space:]]/, "", v)
            sub(/^palette=/, "", v)
            print v
        }' "$ghostty")"
        local cursor_color
        cursor_color=$(awk -F'=' '/^cursor-color[[:space:]]*=/{gsub(/[[:space:]]/,"",$2); print $2; exit}' "$ghostty")
        [ -n "$cursor_color" ] && CURSOR="$cursor_color"
        local sel_fg
        sel_fg=$(awk -F'=' '/^selection-foreground[[:space:]]*=/{gsub(/[[:space:]]/,"",$2); print $2; exit}' "$ghostty")
        [ -n "$sel_fg" ] && SELECTION_FG="$sel_fg"
    fi

    # Derive anything the rendered terminal config did not provide.
    [ -n "$ANSI_Black" ] || ANSI_Black="$BG"
    [ -n "$ANSI_Red" ] || ANSI_Red=$(omarchy_toml_get red "$colors")
    [ -n "$ANSI_Green" ] || ANSI_Green=$(omarchy_toml_get green "$colors")
    [ -n "$ANSI_Yellow" ] || ANSI_Yellow=$(omarchy_toml_get yellow "$colors")
    [ -n "$ANSI_Blue" ] || ANSI_Blue=$(omarchy_toml_get blue "$colors")
    [ -n "$ANSI_Magenta" ] || ANSI_Magenta=$(omarchy_toml_get magenta "$colors")
    [ -n "$ANSI_Cyan" ] || ANSI_Cyan=$(omarchy_toml_get cyan "$colors")
    [ -n "$ANSI_White" ] || ANSI_White="$FG"
    [ -n "$ANSI_BrightBlack" ] || ANSI_BrightBlack=$(omarchy_toml_get muted "$colors")
    [ -n "$ANSI_BrightRed" ] || ANSI_BrightRed=$(omarchy_toml_get bright_red "$colors")
    [ -n "$ANSI_BrightGreen" ] || ANSI_BrightGreen=$(omarchy_toml_get bright_green "$colors")
    [ -n "$ANSI_BrightYellow" ] || ANSI_BrightYellow=$(omarchy_toml_get bright_yellow "$colors")
    [ -n "$ANSI_BrightBlue" ] || ANSI_BrightBlue=$(omarchy_toml_get bright_blue "$colors")
    [ -n "$ANSI_BrightMagenta" ] || ANSI_BrightMagenta=$(omarchy_toml_get bright_magenta "$colors")
    [ -n "$ANSI_BrightCyan" ] || ANSI_BrightCyan=$(omarchy_toml_get bright_cyan "$colors")
    [ -n "$ANSI_BrightWhite" ] || ANSI_BrightWhite=$(omarchy_toml_get bright_foreground "$colors")

    # Synthesize the VS Code-shaped COLORS map the downstream appliers read, so
    # nothing below this line needs to know where the palette came from.
    COLORS=$(jq -cn \
        --arg bg "$BG" --arg fg "$FG" --arg cursor "$CURSOR" \
        --arg sel "$SELECTION_BG" --arg selfg "$SELECTION_FG" \
        --arg line "$LINE_HIGHLIGHT" --arg find "$FIND_MATCH_BG" --arg accent "$ACCENT" \
        --arg black "$ANSI_Black" --arg red "$ANSI_Red" --arg green "$ANSI_Green" \
        --arg yellow "$ANSI_Yellow" --arg blue "$ANSI_Blue" --arg magenta "$ANSI_Magenta" \
        --arg cyan "$ANSI_Cyan" --arg white "$ANSI_White" \
        --arg bblack "$ANSI_BrightBlack" --arg bred "$ANSI_BrightRed" \
        --arg bgreen "$ANSI_BrightGreen" --arg byellow "$ANSI_BrightYellow" \
        --arg bblue "$ANSI_BrightBlue" --arg bmagenta "$ANSI_BrightMagenta" \
        --arg bcyan "$ANSI_BrightCyan" --arg bwhite "$ANSI_BrightWhite" '
        {
            "editor.background": $bg,
            "editor.foreground": $fg,
            "editorCursor.foreground": $cursor,
            "editor.selectionBackground": $sel,
            "editor.selectionForeground": $selfg,
            "editor.lineHighlightBackground": $line,
            "editor.findMatchHighlightBackground": $find,
            "editor.findMatchHighlightForeground": $bg,
            "charts.orange": $accent,
            "textLink.foreground": $accent,
            "focusBorder": $accent,
            "button.background": $accent,
            "activityBarBadge.background": $accent,
            "terminal.ansiBlack": $black,
            "terminal.ansiRed": $red,
            "terminal.ansiGreen": $green,
            "terminal.ansiYellow": $yellow,
            "terminal.ansiBlue": $blue,
            "terminal.ansiMagenta": $magenta,
            "terminal.ansiCyan": $cyan,
            "terminal.ansiWhite": $white,
            "terminal.ansiBrightBlack": $bblack,
            "terminal.ansiBrightRed": $bred,
            "terminal.ansiBrightGreen": $bgreen,
            "terminal.ansiBrightYellow": $byellow,
            "terminal.ansiBrightBlue": $bblue,
            "terminal.ansiBrightMagenta": $bmagenta,
            "terminal.ansiBrightCyan": $bcyan,
            "terminal.ansiBrightWhite": $bwhite
        }' 2>/dev/null) || COLORS="{}"

    # LazyVim reads this file through
    # ~/.config/nvim/lua/plugins/theme.lua (a symlink on Omarchy). A receiver
    # without Omarchy gets the identical spec so its LazyVim tracks the same
    # colours; running sessions reload it like an Omarchy theme switch does.
    NEOVIM_THEME_SPEC_B64=""
    if [ -r "$theme_dir/neovim.lua" ]; then
        NEOVIM_THEME_SPEC_B64=$(base64 < "$theme_dir/neovim.lua" | tr -d '\r\n')
    fi

    echo "Source theme: Omarchy ${ACTIVE_THEME} ($colors)"
}

resolve_theme_vscode() {

    THEME_SOURCE_RESOLVED="vscode"
    # No Omarchy-rendered LazyVim spec in this path; apply_neovim skips.
    NEOVIM_THEME_SPEC_B64=""

    # ── 1. Detect active theme and theme preferences from VS Code ────────────
    VSCODE_AUTO_DETECT=$(grep -oE '"window\.autoDetectColorScheme"[[:space:]]*:[[:space:]]*true' "$VSCODE_SETTINGS" | head -1)
    VSCODE_PREFERRED_LIGHT=$(grep -oE '"workbench\.preferredLightColorTheme"[[:space:]]*:[[:space:]]*"[^"]*"' "$VSCODE_SETTINGS" | head -1 | cut -d'"' -f4 | tr -d '\r')
    VSCODE_PREFERRED_DARK=$(grep -oE '"workbench\.preferredDarkColorTheme"[[:space:]]*:[[:space:]]*"[^"]*"' "$VSCODE_SETTINGS" | head -1 | cut -d'"' -f4 | tr -d '\r')
    VSCODE_COLOR_THEME=$(grep -oE '"workbench\.colorTheme"[[:space:]]*:[[:space:]]*"[^"]*"' "$VSCODE_SETTINGS" | head -1 | cut -d'"' -f4 | tr -d '\r')

    DETECTED_THEME=""
    MACOS_MODE=""
    if [ "$IS_MACOS" = 1 ]; then
        MACOS_MODE=$(defaults read -g AppleInterfaceStyle 2>/dev/null || echo "Light")
    fi

    if [ -n "$VSCODE_AUTO_DETECT" ] && [ -n "$MACOS_MODE" ]; then
        if [ "$MACOS_MODE" = "Dark" ]; then
            DETECTED_THEME="$VSCODE_PREFERRED_DARK"
        else
            DETECTED_THEME="$VSCODE_PREFERRED_LIGHT"
        fi
        echo "macOS appearance: $MACOS_MODE → preferred theme: [$DETECTED_THEME]"
    fi

    if [ -z "$DETECTED_THEME" ]; then
        DETECTED_THEME="$VSCODE_COLOR_THEME"
    fi

    ACTIVE_THEME="${DETECTED_THEME:-Default Dark Modern}"

    SOURCE_SETTINGS="$VSCODE_SETTINGS"

    # ── 2. Locate the theme JSON file ──────────────────────────────────────────
    FOUND_FILE=""
    for ext_dir in "${EXTENSION_DIRS[@]}"; do
        [ -d "$ext_dir" ] || continue
        for pkg in "$ext_dir"/*/package.json; do
            [ -f "$pkg" ] || continue
            REL_PATH=$(jq -r --arg label "$ACTIVE_THEME" '
                .contributes.themes[]? | select(.label == $label or .id == $label) | .path
            ' "$pkg" 2>/dev/null)
            if [ -n "$REL_PATH" ] && [ "$REL_PATH" != "null" ]; then
                REL_PATH="${REL_PATH#./}"
                FOUND_FILE="$(dirname "$pkg")/$REL_PATH"
                break 2
            fi
        done
    done

    # Fallback: scan local theme files by "name"
    if [ -z "$FOUND_FILE" ]; then
        search_dirs=(
            "$HOME/.config/Code/User"
            "$HOME/.config/Antigravity/User"
            "$HOME/.config/Cursor/User"
            "$HOME/.config/Codex/User"
            "$HOME/.config/OpenCode/User"
            "$HOME/.vscode"
            "$HOME/.vscode-insiders"
        )
        for dir in "${search_dirs[@]}"; do
            for file in "$dir"/*.json "$dir"/themes/*.json "$dir"/colors/*.json; do
                [ -f "$file" ] || continue
                if _clean_json < "$file" | jq -e --arg label "$ACTIVE_THEME" '.name == $label' &>/dev/null; then
                    FOUND_FILE="$file"
                    break 2
                fi
            done
        done
    fi

    # ── 3. Extract colours ─────────────────────────────────────────────────
    if [ -z "$FOUND_FILE" ]; then
        echo "Could not find theme file for [$ACTIVE_THEME]; using fallback colours."
        BG="#1e1e1e"; FG="#cccccc"; CURSOR="#cccccc"
        SELECTION_BG="#264f78"; SELECTION_FG=""; LINE_HIGHLIGHT=""
        FIND_MATCH_BG=""; FIND_MATCH_FG=""
        COLORS="{}"; TOKEN_FGS=""
        for _n in Black Red Green Yellow Blue Magenta Cyan White \
                 BrightBlack BrightRed BrightGreen BrightYellow \
                 BrightBlue BrightMagenta BrightCyan BrightWhite; do
            printf -v "ANSI_${_n}" '%s' ""
        done
    else
        echo "Source theme: $FOUND_FILE"
        COLORS=$(_clean_json < "$FOUND_FILE" | jq -c '.colors // {}' 2>/dev/null)

        BG=$(echo "$COLORS" | jq -r '.["editor.background"] // .["background"] // empty' | strip_alpha)
        FG=$(echo "$COLORS" | jq -r '.["terminal.foreground"] // .["editor.foreground"] // .["foreground"] // empty' | strip_alpha)
        CURSOR=$(echo "$COLORS" | jq -r '.["editorCursor.foreground"] // empty' | strip_alpha)
        SELECTION_BG=$(echo "$COLORS" | jq -r '.["editor.selectionBackground"] // empty' | strip_alpha)
        SELECTION_FG=$(echo "$COLORS" | jq -r '.["editor.selectionForeground"] // empty' | strip_alpha)
        LINE_HIGHLIGHT=$(echo "$COLORS" | jq -r '.["editor.lineHighlightBackground"] // empty' | strip_alpha)
        FIND_MATCH_BG=$(echo "$COLORS" | jq -r '.["editor.findMatchHighlightBackground"] // empty' | strip_alpha)
        FIND_MATCH_FG=$(echo "$COLORS" | jq -r '.["editor.findMatchHighlightForeground"] // empty' | strip_alpha)

        for name in Black Red Green Yellow Blue Magenta Cyan White \
                    BrightBlack BrightRed BrightGreen BrightYellow \
                    BrightBlue BrightMagenta BrightCyan BrightWhite; do
            key="terminal.ansi${name}"
            val=$(echo "$COLORS" | jq -r --arg k "$key" '.[$k] // empty' | strip_alpha)
            # NOTE: printf -v assigns globally; plain `declare` here would
            # create a variable local to resolve_theme()
            printf -v "ANSI_${name}" '%s' "$val"
        done
        # Token foregrounds (syntax colors) for purpose-based substitution.
        # Quiet Light et al. define no terminal.ansi* but carry usable hues here.
        TOKEN_FGS=$(_clean_json < "$FOUND_FILE" | python3 -c "
import sys, json, re
try:
    t = json.load(sys.stdin)
except Exception:
    print('')
    sys.exit(0)
outs = []
for tc in (t.get('tokenColors') or []):
    try:
        f = (tc.get('settings') or {}).get('foreground')
        if isinstance(f, str) and re.match(r'^#[0-9a-fA-F]{6}', f):
            outs.append(f[:7])
    except Exception:
        pass
def walk(o):
    if isinstance(o, dict):
        for k, v in o.items():
            if k == 'foreground' and isinstance(v, str) and re.match(r'^#[0-9a-fA-F]{6}', v):
                outs.append(v[:7])
            else:
                walk(v)
    elif isinstance(o, list):
        for v in o:
            walk(v)
walk(t.get('semanticTokenColors'))
seen = set(); uniq = []
for c in outs:
    cl = c.lower()
    if cl not in seen:
        seen.add(cl); uniq.append(c)
print(','.join(uniq))
" 2>/dev/null)
    fi

    # Diagnostic output
    echo "  background          = $BG"
    echo "  foreground          = $FG"
    echo "  chrome surface     = $(echo "$COLORS" | jq -r '.["titleBar.activeBackground"] // .["sideBar.background"] // .["activityBar.background"] // "N/A"' 2>/dev/null | strip_alpha)"
    echo "  chrome ink         = $(echo "$COLORS" | jq -r '.["titleBar.activeForeground"] // .["sideBar.foreground"] // .["activityBar.foreground"] // "N/A"' 2>/dev/null | strip_alpha)"

    # ── 4. Apply workbench.colorCustomizations overrides from source ───────
    if [ -n "$SOURCE_SETTINGS" ]; then
        OVERRIDES=$(_clean_json < "$SOURCE_SETTINGS" | jq -r '.["workbench.colorCustomizations"] // empty' 2>/dev/null)
        if [ -n "$OVERRIDES" ] && [ "$OVERRIDES" != "null" ]; then
            echo "Applying workbench.colorCustomizations overrides …"
            # Map override keys → the variable names used by the script
            bg_val=$(echo "$OVERRIDES" | jq -r '.["editor.background"] // empty' | strip_alpha)
            fg_val=$(echo "$OVERRIDES" | jq -r '.["terminal.foreground"] // .["editor.foreground"] // empty' | strip_alpha)
            cursor_val=$(echo "$OVERRIDES" | jq -r '.["editorCursor.foreground"] // empty' | strip_alpha)
            sel_bg_val=$(echo "$OVERRIDES" | jq -r '.["editor.selectionBackground"] // empty' | strip_alpha)
            sel_fg_val=$(echo "$OVERRIDES" | jq -r '.["editor.selectionForeground"] // empty' | strip_alpha)
            lh_val=$(echo "$OVERRIDES" | jq -r '.["editor.lineHighlightBackground"] // empty' | strip_alpha)
            fmbg_val=$(echo "$OVERRIDES" | jq -r '.["editor.findMatchHighlightBackground"] // empty' | strip_alpha)
            fmfg_val=$(echo "$OVERRIDES" | jq -r '.["editor.findMatchHighlightForeground"] // empty' | strip_alpha)
            [ -n "$bg_val" ]   && BG="$bg_val"
            [ -n "$fg_val" ]   && FG="$fg_val"
            [ -n "$cursor_val" ] && CURSOR="$cursor_val"
            [ -n "$sel_bg_val" ] && SELECTION_BG="$sel_bg_val"
            [ -n "$sel_fg_val" ] && SELECTION_FG="$sel_fg_val"
            [ -n "$lh_val" ]    && LINE_HIGHLIGHT="$lh_val"
            [ -n "$fmbg_val" ]  && FIND_MATCH_BG="$fmbg_val"
            [ -n "$fmfg_val" ]  && FIND_MATCH_FG="$fmfg_val"
        fi
    fi

    # ── 5. Safe defaults (theme-aware, no white/black snap) ────────────────
    # BG: BG stays as theme intent; only fill when missing via background-ish
    # keys, then theme-name heuristic (Quiet Light -> light).
    if [ -z "$BG" ]; then
        BG=$(echo "$COLORS" | jq -r '.["editor.background"] // .["background"] // .["sideBar.background"] // .["activityBar.background"] // .["panel.background"] // empty' 2>/dev/null | strip_alpha)
    fi
    if [ -z "$BG" ]; then
        # NOTE: no ${VAR,,} here — macOS ships bash 3.2 and that expansion
        # needs bash 4+. tr is portable.
        case "$(printf '%s' "$ACTIVE_THEME" | tr '[:upper:]' '[:lower:]')" in
            *light*|*quiet*) BG="#F5F5F5" ;;
            *) BG="#1e1e1e" ;;
        esac
    fi
    # FG: prefer theme text colors / most common token foreground over a
    # hardcoded gray, so light themes don't inherit dark-theme "#cccccc".
    # FG: body text must stay neutral (dark grey on light BG). Prefer editor
    # text keys, then the token base foreground (#333333 in Quiet Light),
    # and only then chrome ink (activityBar etc., often an accent hue).
    if [ -z "$FG" ]; then
        FG=$(echo "$COLORS" | jq -r '.["terminal.foreground"] // .["editor.foreground"] // .["foreground"] // empty' 2>/dev/null | strip_alpha)
    fi
    if [ -z "$FG" ] && [ -n "$TOKEN_FGS" ]; then
        FG=$(echo "$TOKEN_FGS" | tr ',' '\n' | grep -m1 -E '^#[0-9a-fA-F]{6}$' || true)
    fi
    if [ -z "$FG" ]; then
        FG=$(echo "$COLORS" | jq -r '.["sideBar.foreground"] // .["activityBar.foreground"] // .["tab.activeForeground"] // empty' 2>/dev/null | strip_alpha)
    fi
    if [ -z "$FG" ]; then
        if [ "$(python3 -c "
bg = '$BG'.lstrip('#')
r, g, b = int(bg[0:2],16), int(bg[2:4],16), int(bg[4:6],16)
print('dark' if r*0.299+g*0.587+b*0.114 < 128 else 'light')
" 2>/dev/null)" = "dark" ]; then FG="#cccccc"; else FG="#333333"; fi
    fi
    [ -z "$CURSOR" ]         && CURSOR="$FG"
    [ -z "$SELECTION_BG" ]   && SELECTION_BG="#264f78"
    [ -z "$SELECTION_FG" ]   && SELECTION_FG=""
    [ -z "$LINE_HIGHLIGHT" ] && LINE_HIGHLIGHT=""

    # ── 6. Purpose-based + contrast-based harmonization ──────────────────────
    # Every FG/ANSI/accent/cursor color must reach 4.5:1 vs BG. Same-hue theme
    # colors (tokenColors + .colors) win; else lightness is shifted with hue
    # preserved. No pure white/black snapping.
    _harmonized=$(BG="$BG" FG="$FG" CURSOR="$CURSOR" ACCENT_PLACEHOLDER="${ACCENT:-}" COLORS="$COLORS" TOKEN_FGS="$TOKEN_FGS" \
        ANSI_Black="$ANSI_Black" ANSI_Red="$ANSI_Red" ANSI_Green="$ANSI_Green" ANSI_Yellow="$ANSI_Yellow" \
        ANSI_Blue="$ANSI_Blue" ANSI_Magenta="$ANSI_Magenta" ANSI_Cyan="$ANSI_Cyan" ANSI_White="$ANSI_White" \
        ANSI_BrightBlack="$ANSI_BrightBlack" ANSI_BrightRed="$ANSI_BrightRed" ANSI_BrightGreen="$ANSI_BrightGreen" ANSI_BrightYellow="$ANSI_BrightYellow" \
        ANSI_BrightBlue="$ANSI_BrightBlue" ANSI_BrightMagenta="$ANSI_BrightMagenta" ANSI_BrightCyan="$ANSI_BrightCyan" ANSI_BrightWhite="$ANSI_BrightWhite" \
        python3 -c "
import os, json, re, colorsys
MIN=4.5
def valid(h): return isinstance(h,str) and bool(re.match(r'^#[0-9a-fA-F]{6}\$', h or ''))
def rgb(h):
    h=h.lstrip('#'); return tuple(int(h[i:i+2],16) for i in (0,2,4))
def lum(h):
    h=h.lstrip('#')[:6]
    r,g,b=int(h[0:2],16)/255,int(h[2:4],16)/255,int(h[4:6],16)/255
    lin=lambda c: c/12.92 if c<=0.04045 else ((c+0.055)/1.055)**2.4
    return 0.2126*lin(r)+0.7152*lin(g)+0.0722*lin(b)
def cr(a,b):
    try: l1,l2=lum(a),lum(b)
    except Exception: return 0.0
    hi,lo=max(l1,l2),min(l1,l2); return (hi+0.05)/(lo+0.05)
def bucket(h):
    try: r,g,b=rgb(h)
    except Exception: return 'neutral'
    hl,li,sa=colorsys.rgb_to_hls(r/255,g/255,b/255)
    if sa<0.15: return 'neutral'
    if li>0.90 or li<0.10: return 'neutral'
    d=hl*360
    if d>=340 or d<20: return 'red'
    if d<45: return 'orange'
    if d<75: return 'yellow'
    if d<170: return 'green'
    if d<200: return 'cyan'
    if d<260: return 'blue'
    if d<295: return 'purple'
    return 'magenta'
def tohex(r,g,b): return f'#{max(0,min(255,round(r))):02x}{max(0,min(255,round(g))):02x}{max(0,min(255,round(b))):02x}'
def adjust(c,bg):
    if cr(c,bg)>=MIN: return c
    try: r,g,b=rgb(c)
    except Exception: return c
    h,ol,s=colorsys.rgb_to_hls(r/255,g/255,b/255)
    best=None; bd=None
    for i in range(101):
        li=i/100
        rr,gg,bb=colorsys.hls_to_rgb(h,li,s)
        cand=tohex(rr*255,gg*255,bb*255)
        if cr(cand,bg)>=MIN:
            d=abs(li-ol)
            if bd is None or d<bd: bd=d; best=cand
    return best or c
def pick(orig,pool,bg,want=None):
    if valid(orig) and cr(orig,bg)>=MIN and (want is None or bucket(orig) in want): return orig
    passing=[c for c in dict.fromkeys(pool) if valid(c) and cr(c,bg)>=MIN and (want is None or bucket(c) in want)]
    if passing: return max(passing,key=lambda c: cr(c,bg))
    cands=[c for c in pool if valid(c) and (want is None or bucket(c) in want)]
    if cands: return adjust(max(cands,key=lambda c: cr(c,bg)),bg)
    if valid(orig): return adjust(orig,bg)
    return orig
bg=os.environ.get('BG',''); g=lambda k: os.environ.get(k,'') or ''
names=['Black','Red','Green','Yellow','Blue','Magenta','Cyan','White','BrightBlack','BrightRed','BrightGreen','BrightYellow','BrightBlue','BrightMagenta','BrightCyan','BrightWhite']
ansi=[g('ANSI_'+n) for n in names]
try: colors=json.loads(os.environ.get('COLORS') or '{}')
except Exception: colors={}
pool=[]
for v in colors.values():
    if isinstance(v,str) and re.match(r'^#[0-9a-fA-F]{6}',v): pool.append(v[:7])
for c in (os.environ.get('TOKEN_FGS') or '').split(','):
    if re.match(r'^#[0-9a-fA-F]{6}\$',c.strip()): pool.append(c.strip())
pool+=[c for c in ansi if valid(c)]
acc=os.environ.get('ACCENT_PLACEHOLDER') or ''
if valid(acc): pool.append(acc)
fg0=g('FG'); cur0=g('CURSOR')
if valid(fg0): pool.append(fg0)
bmap={}
for c in pool: bmap.setdefault(bucket(c),[]).append(c)
slots={0:{'neutral'},8:{'neutral'},1:{'red'},9:{'red'},2:{'green'},10:{'green'},3:{'orange','yellow'},11:{'orange','yellow'},4:{'blue'},12:{'blue'},5:{'purple','magenta'},13:{'purple','magenta'},6:{'cyan'},14:{'cyan'},7:{'neutral'},15:{'neutral'}}
fg=pick(fg0,bmap.get('neutral',[])+([fg0] if valid(fg0) else []),bg,{'neutral'})
cur=pick(cur0 if valid(cur0) else fg,bmap.get('neutral',[])+[fg],bg,{'neutral'})
out=[]
for i in range(16):
    orig=ansi[i] if valid(ansi[i]) else ''
    if not orig:
        same=[]
        for b in slots[i]: same+=bmap.get(b,[])
        orig=max(same,key=lambda c: cr(c,bg)) if same else (fg if valid(fg) else bg)
    hp=[]
    for b in slots[i]: hp+=bmap.get(b,[])
    if i>=8 and valid(ansi[i-8]): hp.append(ansi[i-8])
    out.append(pick(orig,hp,bg,slots[i]))
for n,v in zip(names,out): print(f'ANSI_{n}={v}')
print(f'FG={fg}')
print(f'CURSOR={cur}')
" 2>/dev/null)
    if [ -n "$_harmonized" ]; then
        while IFS='=' read -r _k _v; do
            case "$_k" in
                ANSI_*|FG|CURSOR) printf -v "$_k" '%s' "$_v" ;;
            esac
        done <<< "$_harmonized"
        echo "  Harmonized FG + ANSI palette vs $BG (purpose-aware, min 4.5:1)"
        echo "  foreground          = $FG (harmonized)"
    fi

    # ── 6b. Locate the theme extension (id + dir) for fork installs ────────
    EXTENSION_ID=""
    EXTENSION_DIR=""
    if [ -n "$FOUND_FILE" ]; then
        # Walk up to the extension root (contains package.json)
        PKG_DIR="$(dirname "$FOUND_FILE")"
        while [ "$PKG_DIR" != "/" ] && [ ! -f "$PKG_DIR/package.json" ]; do
            PKG_DIR="$(dirname "$PKG_DIR")"
        done
        if [ -f "$PKG_DIR/package.json" ]; then
            EXTENSION_DIR="$PKG_DIR"
            EXTENSION_ID=$(jq -r '(.publisher // "") + "." + (.name // "")' "$PKG_DIR/package.json" 2>/dev/null)
            [ "$EXTENSION_ID" = "." ] && EXTENSION_ID=""
        fi
    fi

    # ── 6c. Accent colour (OpenCode Desktop + Gemini seeds) ────────────────
    ACCENT=""
    for key in charts.orange editorBracketHighlight.foreground2 tab.activeBorder activityBarBadge.background textLink.foreground focusBorder button.background; do
        ACCENT=$(echo "$COLORS" | jq -r --arg k "$key" '.[$k] // empty' | strip_alpha)
        [ -n "$ACCENT" ] && break
    done
    [ -z "$ACCENT" ] && ACCENT="#007acc"

    # Harmonize accent vs BG the same way (same-hue pool, else lightness shift).
    _acc_h=$(BG="$BG" ACCENT="$ACCENT" COLORS="$COLORS" TOKEN_FGS="$TOKEN_FGS" \
        ANSI_Black="$ANSI_Black" ANSI_Red="$ANSI_Red" ANSI_Green="$ANSI_Green" ANSI_Yellow="$ANSI_Yellow" \
        ANSI_Blue="$ANSI_Blue" ANSI_Magenta="$ANSI_Magenta" ANSI_Cyan="$ANSI_Cyan" ANSI_White="$ANSI_White" \
        ANSI_BrightBlack="$ANSI_BrightBlack" ANSI_BrightRed="$ANSI_BrightRed" ANSI_BrightGreen="$ANSI_BrightGreen" ANSI_BrightYellow="$ANSI_BrightYellow" \
        ANSI_BrightBlue="$ANSI_BrightBlue" ANSI_BrightMagenta="$ANSI_BrightMagenta" ANSI_BrightCyan="$ANSI_BrightCyan" ANSI_BrightWhite="$ANSI_BrightWhite" \
        python3 -c "
import os, json, re, colorsys
MIN=4.5
def valid(h): return isinstance(h,str) and bool(re.match(r'^#[0-9a-fA-F]{6}\$', h or ''))
def lum(h):
    h=h.lstrip('#')[:6]
    r,g,b=int(h[0:2],16)/255,int(h[2:4],16)/255,int(h[4:6],16)/255
    lin=lambda c: c/12.92 if c<=0.04045 else ((c+0.055)/1.055)**2.4
    return 0.2126*lin(r)+0.7152*lin(g)+0.0722*lin(b)
def cr(a,b):
    try: l1,l2=lum(a),lum(b)
    except Exception: return 0.0
    hi,lo=max(l1,l2),min(l1,l2); return (hi+0.05)/(lo+0.05)
def bucket(h):
    try:
        hh=h.lstrip('#'); r,g,b=int(hh[0:2],16),int(hh[2:4],16),int(hh[4:6],16)
    except Exception: return 'neutral'
    hl,li,sa=colorsys.rgb_to_hls(r/255,g/255,b/255)
    if sa<0.15: return 'neutral'
    if li>0.90 or li<0.10: return 'neutral'
    d=hl*360
    if d>=340 or d<20: return 'red'
    if d<45: return 'orange'
    if d<75: return 'yellow'
    if d<170: return 'green'
    if d<200: return 'cyan'
    if d<260: return 'blue'
    if d<295: return 'purple'
    return 'magenta'
def tohex(r,g,b): return f'#{max(0,min(255,round(r))):02x}{max(0,min(255,round(g))):02x}{max(0,min(255,round(b))):02x}'
def adjust(c,bg):
    if cr(c,bg)>=MIN: return c
    hh=c.lstrip('#'); r,g,b=int(hh[0:2],16),int(hh[2:4],16),int(hh[4:6],16)
    h,ol,s=colorsys.rgb_to_hls(r/255,g/255,b/255)
    best=None; bd=None
    for i in range(101):
        li=i/100
        rr,gg,bb=colorsys.hls_to_rgb(h,li,s)
        cand=tohex(rr*255,gg*255,bb*255)
        if cr(cand,bg)>=MIN:
            d=abs(li-ol)
            if bd is None or d<bd: bd=d; best=cand
    return best or c
bg=os.environ.get('BG',''); acc=os.environ.get('ACCENT','')
pool=[]
try: colors=json.loads(os.environ.get('COLORS') or '{}')
except Exception: colors={}
for v in colors.values():
    if isinstance(v,str) and re.match(r'^#[0-9a-fA-F]{6}',v): pool.append(v[:7])
for c in (os.environ.get('TOKEN_FGS') or '').split(','):
    c=c.strip()
    if re.match(r'^#[0-9a-fA-F]{6}\$',c): pool.append(c)
for k in ['ANSI_Black','ANSI_Red','ANSI_Green','ANSI_Yellow','ANSI_Blue','ANSI_Magenta','ANSI_Cyan','ANSI_White','ANSI_BrightBlack','ANSI_BrightRed','ANSI_BrightGreen','ANSI_BrightYellow','ANSI_BrightBlue','ANSI_BrightMagenta','ANSI_BrightCyan','ANSI_BrightWhite']:
    v=os.environ.get(k,'')
    if valid(v): pool.append(v)
want=bucket(acc) if valid(acc) else 'blue'
same=[c for c in pool if bucket(c)==want]
passing=[c for c in dict.fromkeys(same) if valid(c) and cr(c,bg)>=MIN]
if valid(acc) and cr(acc,bg)>=MIN:
    print(acc)
elif passing:
    print(max(passing,key=lambda c: cr(c,bg)))
elif valid(acc):
    cands=[acc]+same
    print(adjust(max(cands,key=lambda c: cr(c,bg)),bg))
else:
    print(acc)
" 2>/dev/null)
    if [ -n "$_acc_h" ]; then
        [ "$_acc_h" != "$ACCENT" ] && echo "  Harmonized accent $ACCENT → $_acc_h"
        ACCENT="$_acc_h"
    fi

    # ── 6d. Theme mode ────────────────────────────────────────────────────────
    # On macOS this follows the system appearance (source of truth). Elsewhere
    # there is no reliable equivalent across DEs, so infer from the background.
    if [ "$IS_MACOS" = 1 ]; then
        if [ "$MACOS_MODE" = "Dark" ]; then THEME_MODE="THEME_MODE_DARK"; else THEME_MODE="THEME_MODE_LIGHT"; fi
    else
        if [ "$(python3 -c "
bg = '$BG'.lstrip('#')
r, g, b = int(bg[0:2],16), int(bg[2:4],16), int(bg[4:6],16)
lum = r*0.299 + g*0.587 + b*0.114
print('dark' if lum < 128 else 'light')
" 2>/dev/null)" = "dark" ]; then
            THEME_MODE="THEME_MODE_DARK"
        else
            THEME_MODE="THEME_MODE_LIGHT"
        fi
    fi
}

reload_ghostty() {
    echo "  Ghostty theme → $ACTIVE_THEME (background $BG)"
    local GHOSTTY_PID=""
    if command -v pgrep &>/dev/null; then
        GHOSTTY_PID=$(pgrep -x ghostty 2>/dev/null || true)
    fi
    if [ -z "$GHOSTTY_PID" ] && command -v pgrep &>/dev/null; then
        GHOSTTY_PID=$(pgrep -i ghostty 2>/dev/null | head -1 || true)
    fi
    if [ -z "$GHOSTTY_PID" ]; then
        GHOSTTY_PID=$(ps aux | grep -i '[g]hostty' | awk '{print $2}' | head -1)
    fi
    if [ -n "$GHOSTTY_PID" ]; then
        kill -USR2 "$GHOSTTY_PID" 2>/dev/null && echo "  Ghostty config reloaded (SIGUSR2)" || echo "  [debug] kill failed on PID $GHOSTTY_PID"
    else
        echo "  [debug] could not find Ghostty process"
    fi
}

apply_herdr() {
    # Sync Herdr's UI chrome ([theme.custom] in config.toml) from the same
    # resolved VS Code palette, then hot-reload the server so the current
    # theme changes immediately (no restart, panes keep running).
    # Respects HERDR_CONFIG_PATH; skips gracefully when herdr is absent
    # (e.g. an SSH receiver without herdr installed).
    if ! command -v herdr &>/dev/null; then
        echo "  [debug] herdr not on PATH — skipping herdr theme sync"
        return 0
    fi
    local HERDR_CONFIG="${HERDR_CONFIG_PATH:-$HOME/.config/herdr/config.toml}"
    mkdir -p "$(dirname "$HERDR_CONFIG")"
    if [ -f "$HERDR_CONFIG" ]; then
        cp -p "$HERDR_CONFIG" "$HERDR_CONFIG.bak-$(date +%Y%m%d)" 2>/dev/null || true
    fi

    # NOTE: do NOT write COLORS="${COLORS:-{}}" here. POSIX shells end the
    # expansion at the first } (default "{" plus a literal "}"), so a
    # non-empty COLORS would gain a trailing brace and fail to parse.
    if [ -z "$COLORS" ]; then COLORS="{}"; fi


    BG="$BG" FG="$FG" ACCENT="$ACCENT" \
    SELECTION_BG="${SELECTION_BG:-}" SELECTION_FG="${SELECTION_FG:-}" LINE_HIGHLIGHT="${LINE_HIGHLIGHT:-}" \
    COLORS="$COLORS" THEME_MODE="${THEME_MODE:-THEME_MODE_DARK}" HERDR_CONFIG="$HERDR_CONFIG" \
    ANSI_Black="$ANSI_Black" ANSI_Red="$ANSI_Red" ANSI_Green="$ANSI_Green" ANSI_Yellow="$ANSI_Yellow" \
    ANSI_Blue="$ANSI_Blue" ANSI_Magenta="$ANSI_Magenta" ANSI_Cyan="$ANSI_Cyan" ANSI_White="$ANSI_White" \
    ANSI_BrightBlack="$ANSI_BrightBlack" ANSI_BrightRed="$ANSI_BrightRed" ANSI_BrightGreen="$ANSI_BrightGreen" ANSI_BrightYellow="$ANSI_BrightYellow" \
    ANSI_BrightBlue="$ANSI_BrightBlue" ANSI_BrightMagenta="$ANSI_BrightMagenta" ANSI_BrightCyan="$ANSI_BrightCyan" ANSI_BrightWhite="$ANSI_BrightWhite" \
    python3 - <<'PYEOF'
import json, os, re

path = os.environ["HERDR_CONFIG"]
def g(k): return (os.environ.get(k) or "").strip()
def valid(h): return isinstance(h, str) and bool(re.match(r'^#[0-9a-fA-F]{6}$', h or ''))
def first(*vals):
    for v in vals:
        if valid(v): return v
    return ""

try: colors = json.loads(os.environ.get("COLORS") or "{}")
except Exception: colors = {}
def ckey(*keys):
    for k in keys:
        v = (colors.get(k) or "")[:7]
        if valid(v): return v
    return ""

bg, fg, accent = g("BG"), g("FG"), g("ACCENT")
sel_bg, sel_fg, line_hl = g("SELECTION_BG"), g("SELECTION_FG"), g("LINE_HIGHLIGHT")
surface = ckey("titleBar.activeBackground", "sideBar.background", "activityBar.background", "panel.background")

tokens = {
    "panel_bg":      first(bg),
    "sidebar_bg":    first(surface, bg),
    "active_row_bg": first(sel_bg, line_hl, surface),
    "selection_bg":  first(sel_bg, line_hl),
    "surface0":      first(surface, bg),
    "surface1":      first(sel_bg, surface),
    "surface_dim":   first(bg),
    "overlay0":      first(g("ANSI_BrightBlack"), sel_fg, fg),
    "overlay1":      first(fg),
    "text":          first(fg),
    "subtext0":      first(sel_fg, g("ANSI_BrightBlack"), fg),
    "mauve":         first(g("ANSI_BrightMagenta"), g("ANSI_Magenta")),
    "green":         first(g("ANSI_BrightGreen"), g("ANSI_Green")),
    "yellow":        first(g("ANSI_BrightYellow"), g("ANSI_Yellow")),
    "red":           first(g("ANSI_BrightRed"), g("ANSI_Red")),
    "blue":          first(g("ANSI_BrightBlue"), g("ANSI_Blue")),
    "teal":          first(g("ANSI_BrightCyan"), g("ANSI_Cyan")),
    "peach":         first(g("ANSI_BrightYellow"), g("ANSI_Yellow")),
    "accent":        first(accent),
}
tokens = {k: v for k, v in tokens.items() if valid(v)}
dark = os.environ.get("THEME_MODE", "THEME_MODE_DARK") != "THEME_MODE_LIGHT"
base = "catppuccin" if dark else "catppuccin-latte"

text = ""
if os.path.exists(path):
    with open(path) as f: text = f.read()
if not text.endswith("\n") and text: text += "\n"

# Drop previously synced [theme.custom] blocks (plus light/dark subtables).
lines = text.splitlines(keepends=True)
out, skipping = [], False
for line in lines:
    s = line.strip()
    if re.match(r'^\[theme\.custom(\.\w+)?\s*\]', s):
        skipping = True
        continue
    if skipping and re.match(r'^\[.*\]', s):
        skipping = False
    if not skipping: out.append(line)
text = "".join(out)

# Ensure [theme] exists with a mode-matching base; manual selection stays
# off so the synced palette wins (auto_switch = false).
if re.search(r'(?m)^\[theme\]\s*$', text):
    def fix_section(m):
        body = m.group(0)
        body = re.sub(r'(?m)^name\s*=.*$', f'name = "{base}"', body)
        body = re.sub(r'(?m)^auto_switch\s*=.*$', 'auto_switch = false', body)
        if not re.search(r'(?m)^name\s*=', body): body += f'\nname = "{base}"'
        if not re.search(r'(?m)^auto_switch\s*=', body): body += '\nauto_switch = false'
        return body
    text = re.sub(r'(?m)^\[theme\]\s*$\n(?:^(?!\s*\[).*\n?)*', fix_section, text, count=1)
else:
    if text and not text.endswith("\n\n"): text += "\n"
    text += f'[theme]\nname = "{base}"\nauto_switch = false\n'

text = text.rstrip() + "\n\n[theme.custom]\n"
for k, v in tokens.items(): text += f'{k} = "{v}"\n'
with open(path, "w") as f: f.write(text)
print(f"  Herdr theme → {base} + {len(tokens)} synced tokens ({path})")
PYEOF

    if herdr server reload-config 2>/dev/null; then
        echo "  Herdr config reloaded (theme live, panes untouched)"
    else
        echo "  [debug] herdr server not running — theme applies on next start"
    fi
}

apply_hermes() {
    # Write a Hermes skin (skins/sync-theme.yaml) from the same resolved VS
    # Code palette and activate it. The gateway's skin watcher repaints every
    # surface live (~a second), so no restart is needed.
    # Respects HERMES_HOME (profile homes keep their own skins/). The skin file
    # is always written (pure python); only activation needs the hermes CLI,
    # so an SSH receiver without hermes still gets the file for next start.
    local HERMES_HOME_DIR="${HERMES_HOME:-$HOME/.hermes}"
    local SKIN="$HERMES_HOME_DIR/skins/sync-theme.yaml"
    mkdir -p "$(dirname "$SKIN")"
    local SKIN_BAK="$SKIN.bak-$(date +%Y%m%d)"
    [ -f "$SKIN" ] && cp -p "$SKIN" "$SKIN_BAK" 2>/dev/null || true

    # NOTE: same shell-quirk guard as apply_herdr — never use ${VAR:-{}}.
    if [ -z "$COLORS" ]; then COLORS="{}"; fi

    ACTIVE_THEME="$ACTIVE_THEME" BG="$BG" FG="$FG" ACCENT="$ACCENT" \
    SELECTION_BG="${SELECTION_BG:-}" SELECTION_FG="${SELECTION_FG:-}" LINE_HIGHLIGHT="${LINE_HIGHLIGHT:-}" \
    COLORS="$COLORS" THEME_MODE="${THEME_MODE:-THEME_MODE_DARK}" SKIN="$SKIN" \
    ANSI_Black="$ANSI_Black" ANSI_Red="$ANSI_Red" ANSI_Green="$ANSI_Green" ANSI_Yellow="$ANSI_Yellow" \
    ANSI_Blue="$ANSI_Blue" ANSI_Magenta="$ANSI_Magenta" ANSI_Cyan="$ANSI_Cyan" ANSI_White="$ANSI_White" \
    ANSI_BrightBlack="$ANSI_BrightBlack" ANSI_BrightRed="$ANSI_BrightRed" ANSI_BrightGreen="$ANSI_BrightGreen" ANSI_BrightYellow="$ANSI_BrightYellow" \
    ANSI_BrightBlue="$ANSI_BrightBlue" ANSI_BrightMagenta="$ANSI_BrightMagenta" ANSI_BrightCyan="$ANSI_BrightCyan" ANSI_BrightWhite="$ANSI_BrightWhite" \
    python3 - <<'PYEOF'
import json, os, re

path = os.environ["SKIN"]
def g(k): return (os.environ.get(k) or "").strip()
def valid(h): return isinstance(h, str) and bool(re.match(r'^#[0-9a-fA-F]{6}$', h or ''))
def first(*vals):
    for v in vals:
        if valid(v): return v
    return ""

try: colors = json.loads(os.environ.get("COLORS") or "{}")
except Exception: colors = {}
def ckey(*keys):
    for k in keys:
        v = (colors.get(k) or "")[:7]
        if valid(v): return v
    return ""

bg, fg, accent = g("BG"), g("FG"), g("ACCENT")
sel_bg, sel_fg, line_hl = g("SELECTION_BG"), g("SELECTION_FG"), g("LINE_HIGHLIGHT")
subtext = first(sel_fg, g("ANSI_BrightBlack"), fg)
surface = ckey("titleBar.activeBackground", "sideBar.background", "activityBar.background", "panel.background")
border = surface if (valid(surface) and surface.lower() != bg.lower()) else first(g("ANSI_BrightBlack"), subtext, fg)
sel = first(sel_bg, line_hl, surface)
green = first(g("ANSI_BrightGreen"), g("ANSI_Green"))
yellow = first(g("ANSI_BrightYellow"), g("ANSI_Yellow"))
red = first(g("ANSI_BrightRed"), g("ANSI_Red"))
blue = first(g("ANSI_BrightBlue"), g("ANSI_Blue"))
magenta = first(g("ANSI_BrightMagenta"), g("ANSI_Magenta"))
cyan = first(g("ANSI_BrightCyan"), g("ANSI_Cyan"))
label = first(magenta, cyan, accent, fg)

# Key set mirrors hermes_cli/skin_engine.py built-ins; missing engine keys
# fall back to the default skin, unknown keys are ignored.
palette = {
    "background": bg,
    "banner_border": border, "banner_title": fg, "banner_accent": accent,
    "banner_dim": subtext, "banner_text": fg,
    "ui_accent": accent, "ui_label": label,
    "ui_ok": green, "ui_warn": yellow, "ui_error": red,
    "prompt": fg, "input_rule": accent, "response_border": first(blue, accent),
    "status_bar_bg": first(surface, bg), "status_bar_text": fg,
    "status_bar_strong": accent, "status_bar_dim": subtext,
    "status_bar_good": green, "status_bar_warn": yellow,
    "status_bar_bad": red, "status_bar_critical": first(g("ANSI_BrightRed"), red),
    "session_label": first(cyan, accent), "session_border": border,
    "completion_menu_bg": first(surface, bg),
    "completion_menu_current_bg": first(sel, surface),
    "completion_menu_meta_bg": first(surface, bg),
    "completion_menu_meta_current_bg": first(sel, surface),
    "selection_bg": first(sel, surface),
    "shell_dollar": first(green, accent), "voice_status_bg": first(surface, bg),
}
palette = {k: v for k, v in palette.items() if valid(v)}
src = re.sub(r'[\r\n"]+', ' ', g("ACTIVE_THEME")).strip() or "unknown theme"
lines = ["name: sync-theme",
         f'description: "Auto-synced from {src} by sync_theme.sh"',
         "colors:"]
for k, v in palette.items(): lines.append(f'  {k}: "{v}"')
text = "\n".join(lines) + "\n"
with open(path, "w") as f: f.write(text)

# Structural check (pyyaml is not a script dependency): every color line
# must be `  key: "#rrggbb"`.
bad = [ln for ln in text.splitlines()[3:] if not re.match(r'^  [a-z_]+: "#[0-9a-fA-F]{6}"$', ln)]
if bad:
    print(f"  [warn] hermes skin failed validation: {bad[:3]}")
else:
    print(f"  Hermes skin → sync-theme + {len(palette)} tokens ({path})")
try:
    import yaml  # optional, when present
    d = yaml.safe_load(text)
    assert isinstance(d.get("colors"), dict) and d.get("name") == "sync-theme"
except ImportError:
    pass
except Exception as e:
    print(f"  [warn] hermes skin YAML did not parse: {e}")
PYEOF

    # Activate only when needed; the writer path above is the safe one
    # (never hand-edit config.yaml).
    if ! command -v hermes &>/dev/null; then
        echo "  [debug] hermes not on PATH — skin file written; activate with: hermes config set display.skin sync-theme"
    elif hermes config get display.skin 2>/dev/null | grep -q 'sync-theme'; then
        echo "  Hermes skin already active (sync-theme)"
    elif HERMES_ERR=$(hermes config set display.skin sync-theme 2>&1); then
        echo "  Hermes skin activated (sync-theme — surfaces repaint live)"
    else
        echo "  [debug] hermes config set failed (${HERMES_ERR:-unknown error}) — skin file written; activate with: hermes config set display.skin sync-theme"
    fi

    # A running TUI caches its skin in-process (no file watcher); it only
    # re-reads on /skin <name> or restart. Say so when the palette moved.
    if [ -f "$SKIN_BAK" ]; then
        if cmp -s "$SKIN" "$SKIN_BAK"; then SKIN_CHANGED=0; else SKIN_CHANGED=1; fi
    else
        SKIN_CHANGED=1
    fi
    if [ "$SKIN_CHANGED" = 1 ]; then
        echo "  [note] running Hermes TUIs repaint with in-session /skin sync-theme (or restart)"
    fi
}

apply_neovim() {
    # LazyVim follows its theme the way Omarchy drives it: a lazy.nvim spec
    # (colorscheme + palette) is loaded from
    # ~/.config/nvim/lua/plugins/theme.lua, which Omarchy points at its
    # rendered theme/neovim.lua. The receiver has no Omarchy renderer, so it
    # writes the spec pushed from the source host to wherever that link points.
    # LazyVim's 2s change detection reloads running sessions, exactly as it
    # does after an Omarchy theme switch; no signal or restart is needed.
    if command -v omarchy >/dev/null 2>&1; then
        echo "  [debug] Omarchy manages LazyVim theming — skipping"
        return 0
    fi

    local theme_file="$HOME/.config/nvim/lua/plugins/theme.lua"
    if [ ! -e "$theme_file" ] && [ ! -L "$theme_file" ]; then
        echo "  [debug] LazyVim config not found at $theme_file — skipping"
        return 0
    fi
    if [ -z "$NEOVIM_THEME_SPEC_B64" ]; then
        echo "  [debug] payload has no rendered Neovim theme — skipping"
        return 0
    fi

    local target
    if [ -L "$theme_file" ]; then
        target=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$theme_file" 2>/dev/null)
    else
        target="$theme_file"
    fi
    if [ -z "$target" ]; then
        echo "  [warn] could not resolve LazyVim theme path ($theme_file)"
        return 0
    fi

    mkdir -p "$(dirname "$target")"
    local tmp="$target.st-tmp.$$"
    if SPEC_B64="$NEOVIM_THEME_SPEC_B64" TMP_PATH="$tmp" python3 -c '
import base64, os
data = base64.b64decode(os.environ["SPEC_B64"])
with open(os.environ["TMP_PATH"], "wb") as f:
    f.write(data if data.endswith(b"\n") else data + b"\n")
' && mv -f "$tmp" "$target"; then
        echo "  LazyVim theme → $target (running sessions reload within ~2s)"
    else
        rm -f "$tmp"
        echo "  [warn] could not write LazyVim theme → $target"
    fi
}

apply_opencode() {
    # The same method Omarchy uses: OpenCode's `system` theme follows the
    # terminal palette, and this script themes that terminal (Ghostty) and the
    # Herdr panes opencode runs in. No generated theme file to keep in sync.
    if [ ! -d "$HOME/.config/opencode" ] && ! command -v opencode >/dev/null 2>&1; then
        echo "  [debug] opencode not installed — skipping"
        return 0
    fi

    local CLI_JSON="$HOME/.config/opencode/cli.json"
    [ -f "$CLI_JSON" ] && cp -p "$CLI_JSON" "$CLI_JSON.bak-$(date +%Y%m%d)" 2>/dev/null || true

    CLI_JSON="$CLI_JSON" python3 - <<'PYEOF'
import json
import os

path = os.environ["CLI_JSON"]
data = {}
if os.path.exists(path):
    try:
        with open(path) as fh:
            data = json.load(fh)
    except Exception:
        data = {}
if not isinstance(data, dict):
    data = {}
data["theme"] = {"name": "system"}
with open(path, "w") as fh:
    json.dump(data, fh, indent=2)
    fh.write("\n")
print("  OpenCode theme → system (inherits the terminal palette)")
PYEOF

    # Remove theme files generated by earlier versions of this script.
    rm -f "$HOME/.config/opencode/themes/sync-theme.json" 2>/dev/null || true
    rm -f "$HOME"/.config/opencode/themes/sync-theme.json.bak-* 2>/dev/null || true

    # Reload a running TUI so the change shows without restarting the session
    # (the same SIGUSR2 reload Omarchy uses).
    if command -v pgrep >/dev/null 2>&1 && command -v pkill >/dev/null 2>&1 &&
        pgrep -x opencode >/dev/null 2>&1; then
        pkill -SIGUSR2 -x opencode 2>/dev/null && echo "  OpenCode reloaded (SIGUSR2)"
    fi
}

apply_codex() {
    # Skip machines without Codex; never create its config tree.
    if [ ! -d "${CODEX_HOME:-$HOME/.codex}" ] && ! command -v codex >/dev/null 2>&1; then
        echo "  [debug] codex not installed — skipping"
        return 0
    fi
    # Codex TUI native themes: a sync-theme.tmTheme under $CODEX_HOME/themes,
    # selected via [tui] theme in config.toml. Replaces the dead
    # [desktop.appearanceDarkChromeTheme] block (nothing reads those keys) and
    # the daemon kill that went with it. Restart codex to apply.
    local CODEX_HOME_DIR="${CODEX_HOME:-$HOME/.codex}"
    local CODEX_CONFIG="$CODEX_HOME_DIR/config.toml"
    local THEMES_DIR="$CODEX_HOME_DIR/themes"
    mkdir -p "$THEMES_DIR"
    local TMTHEME="$THEMES_DIR/sync-theme.tmTheme"
    [ -f "$TMTHEME" ] && cp -p "$TMTHEME" "$TMTHEME.bak-$(date +%Y%m%d)" 2>/dev/null || true
    [ -f "$CODEX_CONFIG" ] && cp -p "$CODEX_CONFIG" "$CODEX_CONFIG.bak-$(date +%Y%m%d)" 2>/dev/null || true

    if [ -z "$COLORS" ]; then COLORS="{}"; fi

    ACTIVE_THEME="$ACTIVE_THEME" BG="$BG" FG="$FG" ACCENT="$ACCENT" CURSOR="${CURSOR:-}" \
    SELECTION_BG="${SELECTION_BG:-}" SELECTION_FG="${SELECTION_FG:-}" LINE_HIGHLIGHT="${LINE_HIGHLIGHT:-}" \
    COLORS="$COLORS" CODEX_CONFIG="$CODEX_CONFIG" TMTHEME="$TMTHEME" \
    ANSI_Black="$ANSI_Black" ANSI_Red="$ANSI_Red" ANSI_Green="$ANSI_Green" ANSI_Yellow="$ANSI_Yellow" \
    ANSI_Blue="$ANSI_Blue" ANSI_Magenta="$ANSI_Magenta" ANSI_Cyan="$ANSI_Cyan" ANSI_White="$ANSI_White" \
    ANSI_BrightBlack="$ANSI_BrightBlack" ANSI_BrightRed="$ANSI_BrightRed" ANSI_BrightGreen="$ANSI_BrightGreen" ANSI_BrightYellow="$ANSI_BrightYellow" \
    ANSI_BrightBlue="$ANSI_BrightBlue" ANSI_BrightMagenta="$ANSI_BrightMagenta" ANSI_BrightCyan="$ANSI_BrightCyan" ANSI_BrightWhite="$ANSI_BrightWhite" \
    python3 - <<'PYEOF'
import json, os, re, sys

def g(k): return (os.environ.get(k) or "").strip()
def valid(h): return isinstance(h, str) and bool(re.match(r'^#[0-9a-fA-F]{6}$', h or ''))
def first(*vals):
    for v in vals:
        if valid(v): return v
    return ""

bg, fg, accent = g("BG"), g("FG"), g("ACCENT")
if not (valid(bg) and valid(fg)):
    print("  [debug] codex skipped: no resolved background/foreground")
    sys.exit(0)
sel_bg, sel_fg = g("SELECTION_BG"), g("SELECTION_FG")
subtext = first(sel_fg, g("ANSI_BrightBlack"), fg)
caret = first(g("CURSOR"), fg)
green = first(g("ANSI_BrightGreen"), g("ANSI_Green"), fg)
yellow = first(g("ANSI_BrightYellow"), g("ANSI_Yellow"), fg)
red = first(g("ANSI_BrightRed"), g("ANSI_Red"), fg)
blue = first(g("ANSI_BrightBlue"), g("ANSI_Blue"), fg)
magenta = first(g("ANSI_BrightMagenta"), g("ANSI_Magenta"), fg)
cyann = first(g("ANSI_BrightCyan"), g("ANSI_Cyan"), fg)

def rule(scope, color, font_style=None):
    style = f"<key>fontStyle</key><string>{font_style}</string>" if font_style else ""
    return (f"<dict><key>name</key><string>{scope}</string>"
            f"<key>scope</key><string>{scope}</string>"
            f"<key>settings</key><dict><key>foreground</key><string>{color}</string>{style}</dict></dict>")

lh = f"<key>lineHighlight</key><string>{g('LINE_HIGHLIGHT')}</string>" if valid(g("LINE_HIGHLIGHT")) else ""
tm = f"""<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>name</key><string>Sync Theme</string>
<key>settings</key><array><dict>
<key>settings</key><dict>
<key>foreground</key><string>{fg}</string>
<key>background</key><string>{bg}</string>
<key>caret</key><string>{caret}</string>
<key>selection</key><string>{first(sel_bg, bg)}</string>
{lh}
<key>invisibles</key><string>{subtext}</string>
</dict></dict>
{rule("comment", subtext, "italic")}
{rule("keyword", magenta)}
{rule("string", green)}
{rule("constant.numeric", yellow)}
{rule("entity.name.function", blue)}
{rule("entity.name.type", cyann)}
{rule("variable", fg)}
{rule("punctuation", subtext)}
</array></dict></plist>
"""
tp = os.environ["TMTHEME"]
with open(tp, "w") as f: f.write(tm)
print(f"  Codex theme → sync-theme.tmTheme ({tp})")

# Select it via [tui] theme (config_toml.tui.theme); drop the dead
# [desktop.appearanceDarkChromeTheme] blocks this script used to write.
cp = os.environ["CODEX_CONFIG"]
if not os.path.exists(cp):
    print("  [debug] no codex config.toml — theme file written; add [tui] theme = \"sync-theme\" after onboarding")
    sys.exit(0)
with open(cp) as f: text = f.read()
if not text.endswith("\n") and text: text += "\n"
lines, out, skipping = text.splitlines(keepends=True), [], False
for line in lines:
    s = line.strip()
    if re.match(r'^\[desktop\.appearanceDarkChromeTheme(\.\w+)?\s*\]', s):
        skipping = True
        continue
    if skipping and re.match(r'^\[.*\]', s):
        skipping = False
    if skipping: continue
    if re.match(r'^appearanceDarkCodeThemeId\s*=\s*"codex"\s*$', s):
        continue
    out.append(line)
text = "".join(out)
if re.search(r'(?m)^\[tui\]\s*$', text):
    def fix_section(m):
        body = m.group(0)
        body = re.sub(r'(?m)^theme\s*=.*$', 'theme = "sync-theme"', body)
        if not re.search(r'(?m)^theme\s*=', body): body += '\ntheme = "sync-theme"'
        return body
    text = re.sub(r'(?m)^\[tui\]\s*$\n(?:^(?!\s*\[).*\n?)*', fix_section, text, count=1)
else:
    text = text.rstrip() + '\n\n[tui]\ntheme = "sync-theme"\n'
with open(cp, "w") as f: f.write(text)
print("  Codex config.toml → [tui] theme sync-theme (restart codex to apply)")
PYEOF
}

# ── Home Assistant frontend theme ───────────────────────────────────────────
# Renders the resolved palette as a Home Assistant theme and installs it into
# the HA config dir. That directory only exists on the HA host, so this no-ops
# everywhere else — the HA box receives it through the normal remote push. When
# an access token is present, the theme is reloaded and selected as the global
# default without touching the HA UI.
apply_home_assistant() {
    local config_dir="${HA_CONFIG_DIR:-}"
    local candidate

    if [ -z "$config_dir" ]; then
        for candidate in /srv/homeassistant/config "$HOME/homeassistant/config" /config; do
            if [ -d "$candidate" ]; then
                config_dir="$candidate"
                break
            fi
        done
    fi
    if [ -z "$config_dir" ] || [ ! -d "$config_dir" ]; then
        echo "  [debug] Home Assistant config not found — skipping"
        return 0
    fi

    local themes_dir="$config_dir/themes"
    local theme_file="$themes_dir/${HA_THEME_NAME}.yaml"
    local tmp
    tmp=$(mktemp "${TMPDIR:-/tmp}/ha-theme.XXXXXX") || return 0

    BG="${BG:-#1a1b26}" FG="${FG:-#c0caf5}" ACCENT="${ACCENT:-#7aa2f7}" \
    SELECTION_BG="${SELECTION_BG:-}" LINE_HIGHLIGHT="${LINE_HIGHLIGHT:-}" \
    DEEP_BG="${DEEP_BG:-}" SECONDARY_FG="${SECONDARY_FG:-}" MUTED="${MUTED:-}" \
    ANSI_Red="${ANSI_Red:-}" ANSI_Green="${ANSI_Green:-}" ANSI_Yellow="${ANSI_Yellow:-}" \
    ANSI_Blue="${ANSI_Blue:-}" ANSI_Magenta="${ANSI_Magenta:-}" ANSI_Cyan="${ANSI_Cyan:-}" \
    HA_THEME_NAME="$HA_THEME_NAME" python3 - > "$tmp" <<'PYEOF'
import os

def g(key, default=""):
    return (os.environ.get(key) or default).strip()

bg = g("BG", "#1a1b26")
fg = g("FG", "#c0caf5")
accent = g("ACCENT", "#7aa2f7")
selection = g("SELECTION_BG") or g("LINE_HIGHLIGHT", "#292e42")
surface = g("LINE_HIGHLIGHT") or selection
deep = g("DEEP_BG") or selection
secondary = g("SECONDARY_FG") or g("MUTED") or g("ANSI_Red") or selection
muted = g("MUTED") or secondary
name = g("HA_THEME_NAME", "omarchy")

values = {
    "primary-color": accent,
    "accent-color": accent,
    "primary-background-color": bg,
    "secondary-background-color": surface,
    "card-background-color": surface,
    "ha-card-background": surface,
    "ha-card-border-radius": "12px",
    "ha-card-border-color": selection,
    "primary-text-color": fg,
    "secondary-text-color": secondary,
    "text-primary-color": bg,
    "divider-color": selection,
    "sidebar-background-color": deep,
    "sidebar-text-color": fg,
    "sidebar-icon-color": secondary,
    "sidebar-selected-icon-color": accent,
    "sidebar-selected-text-color": accent,
    "app-header-background-color": deep,
    "app-header-text-color": fg,
    "state-icon-color": secondary,
    "state-icon-active-color": accent,
    "paper-item-icon-color": muted,
    "switch-checked-color": accent,
    "slider-color": accent,
    "slider-secondary-color": selection,
    "input-fill-color": surface,
    "input-ink-color": fg,
    "markdown-code-background-color": deep,
    "code-editor-background-color": deep,
    "table-row-background-color": bg,
    "table-row-alternative-background-color": surface,
}

print(f"{name}:")
for key, value in values.items():
    print(f'  {key}: "{value}"')
PYEOF

    if [ -w "$config_dir" ] || [ -w "$themes_dir" ]; then
        mkdir -p "$themes_dir" && install -m 0644 "$tmp" "$theme_file"
    elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
        sudo -n mkdir -p "$themes_dir" && sudo -n install -m 0644 -o root -g root "$tmp" "$theme_file"
    else
        echo "  [warn] cannot write $theme_file (no write access and no passwordless sudo)"
        rm -f "$tmp"
        return 1
    fi
    rm -f "$tmp"
    echo "  ✓ Home Assistant theme → $theme_file"

    if [ -z "${HA_TOKEN:-}" ]; then
        echo "  [warn] no HA token at $HA_TOKEN_FILE — theme written but not reloaded/selected"
        return 0
    fi
    if ! command -v curl >/dev/null 2>&1; then
        echo "  [warn] curl not installed — cannot reload the HA theme"
        return 0
    fi

    local curl_opts=(-fsS --max-time 10)
    [ "${HA_INSECURE:-0}" = "1" ] && curl_opts+=(-k)

    if curl "${curl_opts[@]}" -o /dev/null -X POST \
        -H "Authorization: Bearer ${HA_TOKEN}" \
        -H "Content-Type: application/json" \
        "${HA_URL}/api/services/frontend/reload_themes"; then
        echo "  ✓ Home Assistant themes reloaded"
    else
        echo "  [warn] Home Assistant theme reload failed (${HA_URL})"
        return 1
    fi

    if curl "${curl_opts[@]}" -o /dev/null -X POST \
        -H "Authorization: Bearer ${HA_TOKEN}" \
        -H "Content-Type: application/json" \
        -d "{\"name\": \"${HA_THEME_NAME}\"}" \
        "${HA_URL}/api/services/frontend/set_theme"; then
        echo "  ✓ Home Assistant theme set to ${HA_THEME_NAME}"
    else
        echo "  [warn] Home Assistant set_theme failed (${HA_URL})"
    fi
}

# ── Browser theme colour ────────────────────────────────────────────────────
# The colour Chromium paints the toolbar, as six hex digits without "#".
# On Omarchy that is the rendered chromium.theme RGB triplet, which is exactly
# what omarchy-theme-set-browser feeds the policy; elsewhere it is BG, the value
# apply_brave writes. The new tab page uses the same value, so both stay in step.
browser_toolbar_hex() {
    local setter="${OMARCHY_PATH:-/usr/share/omarchy}/bin/omarchy-theme-set-browser"
    local hex=""

    if [ -x "$setter" ]; then
        local rgb theme_file="$OMARCHY_STATE_DIR/theme/chromium.theme"
        if [ -r "$theme_file" ]; then
            rgb=$(tr -d '[:space:]' < "$theme_file")
            if [[ "$rgb" =~ ^([0-9]{1,3}),([0-9]{1,3}),([0-9]{1,3})$ ]] &&
                (( 10#${BASH_REMATCH[1]} < 256 && 10#${BASH_REMATCH[2]} < 256 && 10#${BASH_REMATCH[3]} < 256 )); then
                printf '%02x%02x%02x' \
                    "$((10#${BASH_REMATCH[1]}))" "$((10#${BASH_REMATCH[2]}))" "$((10#${BASH_REMATCH[3]}))"
                return 0
            fi
        fi
        hex="1c2027" # browser-policy.sh's default when chromium.theme is unusable
    else
        hex=$(printf '%s' "${BG:-}" | tr -d '#[:space:]' | tr '[:upper:]' '[:lower:]')
    fi

    if [[ "$hex" =~ ^[0-9a-f]{6}$ ]]; then
        printf '%s' "$hex"
    fi
    return 0
}

# Brave (and Chromium, Chrome, Edge) take the toolbar colour from a managed
# Chromium policy. On Omarchy, run its own helper, which reads the rendered
# theme, writes every installed browser's policy through a passwordless sudoers
# rule, and refreshes running browsers. Elsewhere, write Brave's policy directly
# when the guest allows passwordless sudo.
apply_brave() {
    local omarchy_root="${OMARCHY_PATH:-/usr/share/omarchy}"
    local setter="$omarchy_root/bin/omarchy-theme-set-browser"

    if [ -x "$setter" ]; then
        if OMARCHY_PATH="$omarchy_root" "$setter"; then
            echo "  ✓ Browser policy colour refreshed (Omarchy)"
        else
            echo "  [warn] Omarchy browser policy update failed"
        fi
        return 0
    fi

    local hex
    hex=$(browser_toolbar_hex)
    if ! [[ "$hex" =~ ^[0-9a-f]{6}$ ]]; then
        echo "  [debug] invalid background colour for the browser theme — skipping"
        return 0
    fi

    if [ -d /etc/brave/policies/managed ]; then
        if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
            printf '{"BrowserThemeColor": "#%s", "BrowserColorScheme": "device"}\n' "$hex" |
                sudo -n install -m 0644 -o root -g root -T /dev/stdin /etc/brave/policies/managed/color.json
            echo "  ✓ Brave policy colour → #$hex"
        else
            echo "  [debug] Brave policy dir present but no passwordless sudo — skipping"
        fi
    elif command -v brave >/dev/null 2>&1 || [ -d "$HOME/.config/BraveSoftware" ]; then
        echo "  [warn] Brave is installed but /etc/brave/policies/managed does not exist;"
        echo "         run once: sudo install -d -m 0755 /etc/brave/policies/managed"
    else
        echo "  [debug] Brave not installed — skipping"
    fi
}

# ── Unpacked extension registration (Chromium/Brave) ────────────────────────
# Chromium honours only the last --load-extension line, so merge every listed
# path into one line and leave the rest of the flags file untouched. Prints
# CHANGED or UNCHANGED.
register_extension_flag() {
    local flags_conf="$1" ext_dir="$2"
    FLAGS_CONF="$flags_conf" EXT_DIR="$ext_dir" python3 - <<'PYEOF'
import os

path = os.environ["FLAGS_CONF"]
ext = os.environ["EXT_DIR"]
prefix = "--load-extension="

lines = []
if os.path.exists(path):
    with open(path) as f:
        lines = f.read().splitlines()

paths = []
out = []
at = None
for line in lines:
    stripped = line.strip()
    if stripped.startswith(prefix):
        if at is None:
            at = len(out)  # keep the line where it already is
        for entry in stripped[len(prefix):].split(","):
            entry = entry.strip()
            if entry and entry not in paths:
                paths.append(entry)
        continue  # merged back below (Chromium honours only the last line)
    out.append(line)

if ext not in paths:
    paths.append(ext)
merged = prefix + ",".join(paths)
if at is None:
    out.append(merged)
else:
    out.insert(at, merged)

new = "\n".join(out) + "\n"
old = ""
if os.path.exists(path):
    with open(path) as f:
        old = f.read()

if new == old:
    print("UNCHANGED")
else:
    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    with open(path, "w") as f:
        f.write(new)
    print("CHANGED")
PYEOF
}

# Ensure a feature appears in a Chromium --disable-features line, merging any
# existing line (Chromium honours only the last one). Prints CHANGED or
# UNCHANGED.
register_disabled_feature() {
    local flags_conf="$1" feature="$2"
    FLAGS_CONF="$flags_conf" FEATURE="$feature" python3 - <<'PYEOF'
import os

path = os.environ["FLAGS_CONF"]
feature = os.environ["FEATURE"]
prefix = "--disable-features="

lines = []
if os.path.exists(path):
    with open(path) as f:
        lines = f.read().splitlines()

features = []
out = []
at = None
for line in lines:
    stripped = line.strip()
    if stripped.startswith(prefix):
        if at is None:
            at = len(out)  # keep the line where it already is
        for entry in stripped[len(prefix):].split(","):
            entry = entry.strip()
            if entry and entry not in features:
                features.append(entry)
        continue
    out.append(line)

if feature not in features:
    features.append(feature)
merged = prefix + ",".join(features)
if at is None:
    out.append(merged)
else:
    out.insert(at, merged)

new = "\n".join(out) + "\n"
old = ""
if os.path.exists(path):
    with open(path) as f:
        old = f.read()

if new == old:
    print("UNCHANGED")
else:
    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    with open(path, "w") as f:
        f.write(new)
    print("CHANGED")
PYEOF
}

# Whether *this run's* Brave process has an unpacked extension loaded. The flag
# is read at launch, so a running Brave without it needs one restart. Prints
# loaded, running (Brave is up but the flag is missing), or closed.
brave_extension_state() {
    local ext_dir="$1" loaded=0 brave_running=0 brave_pid
    if command -v pgrep >/dev/null 2>&1; then
        for brave_pid in $(pgrep -x brave 2>/dev/null); do
            brave_running=1
            [ -r "/proc/$brave_pid/cmdline" ] || continue
            if tr '\0' '\n' < "/proc/$brave_pid/cmdline" 2>/dev/null |
                grep -F -- "--load-extension=" | grep -Fq -- "$ext_dir"; then
                loaded=1
                break
            fi
        done
    fi
    if [ "$loaded" = 1 ]; then
        echo loaded
    elif [ "$brave_running" = 1 ]; then
        echo running
    else
        echo closed
    fi
}

# ── Discord web app (Chromium/Brave) ────────────────────────────────────────
# The Omarchy Discord web app is a Chromium --app window in the normal Brave
# profile (omarchy-launch-webapp). Its toolbar already follows the browser
# policy applied above; this adds the page content by loading a small unpacked
# extension that injects a generated palette stylesheet into discord.com.
# Omarchy loads its own web-app extensions the same way (--load-extension in
# ~/.config/brave-flags.conf), so no third-party client mod is involved: the
# extension only adds CSS, never touches Discord's API or account.
#
# The extension polls its bundled theme.css, so a theme switch repaints a
# running Discord without a restart. Only the first registration needs Brave
# to be restarted once, because --load-extension is a process-wide flag.
apply_discord() {
    if [ "${DISCORD_SYNC:-1}" = "0" ]; then
        echo "  [debug] DISCORD_SYNC=0 — skipping Discord web app theme"
        return 0
    fi
    if [ "$IS_MACOS" = 1 ]; then
        echo "  [debug] Discord web app theme needs a Chromium flags file — skipping on macOS"
        return 0
    fi
    if ! command -v brave >/dev/null 2>&1 && [ ! -d "$HOME/.config/BraveSoftware" ]; then
        echo "  [debug] Brave not installed — skipping Discord web app theme"
        return 0
    fi

    local ext_dir="${DISCORD_EXT_DIR:-$HOME/.config/theme-sync/discord}"
    local flags_conf="${DISCORD_FLAGS_CONF:-${XDG_CONFIG_HOME:-$HOME/.config}/brave-flags.conf}"
    local theme_css="$ext_dir/theme.css"
    local ext_version="1.0.0"
    mkdir -p "$ext_dir"

    # ── Extension shell (static; rewritten only when the version changes) ──
    if [ ! -f "$ext_dir/manifest.json" ] ||
        ! grep -q "\"version\": \"$ext_version\"" "$ext_dir/manifest.json" 2>/dev/null; then
        cat > "$ext_dir/manifest.json" <<'EOF'
{
  "manifest_version": 3,
  "name": "Theme Sync — Discord",
  "version": "1.0.0",
  "description": "Applies the Omarchy palette to the Discord web app, this extension is installed by theme-sync",
  "content_scripts": [
    {
      "matches": ["https://discord.com/*", "https://ptb.discord.com/*", "https://canary.discord.com/*"],
      "js": ["inject.js"],
      "run_at": "document_start"
    }
  ],
  "web_accessible_resources": [
    {
      "resources": ["theme.css"],
      "matches": ["https://discord.com/*", "https://ptb.discord.com/*", "https://canary.discord.com/*"]
    }
  ]
}
EOF
        cat > "$ext_dir/inject.js" <<'EOF'
// Re-read theme.css and keep the injected <style> last in <head>, so the
// synced palette wins over Discord's own equal-specificity rules. Polling the
// bundled file is what makes a theme switch live without a browser restart.
(() => {
  const ID = "__theme_sync_discord__";
  let last = null;

  function mount(css) {
    let style = document.getElementById(ID);
    if (!style) {
      style = document.createElement("style");
      style.id = ID;
    }
    if (style.textContent !== css) style.textContent = css;
    const parent = document.head || document.documentElement;
    if (parent && (style.parentNode !== parent || parent.lastElementChild !== style)) {
      parent.appendChild(style); // keep it last
    }
  }

  async function refresh() {
    try {
      const url = chrome.runtime.getURL("theme.css");
      const res = await fetch(url, { cache: "no-store" });
      const css = await res.text();
      if (css === last) {
        mount(css);
        return;
      }
      last = css;
      mount(css);
    } catch (e) {
      /* extension reloaded or resource unavailable — try again next tick */
    }
  }

  refresh();
  setInterval(refresh, 5000);
})();
EOF
    fi

    # ── Palette → Discord token CSS ───────────────────────────────────────
    local tmp_css
    tmp_css=$(mktemp "${TMPDIR:-/tmp}/discord-theme.XXXXXX") || return 0
    ACTIVE_THEME="$ACTIVE_THEME" BG="$BG" FG="$FG" ACCENT="$ACCENT" \
    SELECTION_BG="${SELECTION_BG:-}" SELECTION_FG="${SELECTION_FG:-}" \
    LINE_HIGHLIGHT="${LINE_HIGHLIGHT:-}" DEEP_BG="${DEEP_BG:-}" DARKEST_BG="${DARKEST_BG:-}" \
    SECONDARY_FG="${SECONDARY_FG:-}" MUTED="${MUTED:-}" THEME_MODE="${THEME_MODE:-THEME_MODE_DARK}" \
    ANSI_Black="$ANSI_Black" ANSI_Red="$ANSI_Red" ANSI_Green="$ANSI_Green" ANSI_Yellow="$ANSI_Yellow" \
    ANSI_Blue="$ANSI_Blue" ANSI_Magenta="$ANSI_Magenta" ANSI_Cyan="$ANSI_Cyan" ANSI_White="$ANSI_White" \
    ANSI_BrightBlack="$ANSI_BrightBlack" ANSI_BrightRed="$ANSI_BrightRed" ANSI_BrightGreen="$ANSI_BrightGreen" ANSI_BrightYellow="$ANSI_BrightYellow" \
    ANSI_BrightBlue="$ANSI_BrightBlue" ANSI_BrightMagenta="$ANSI_BrightMagenta" ANSI_BrightCyan="$ANSI_BrightCyan" ANSI_BrightWhite="$ANSI_BrightWhite" \
    python3 - > "$tmp_css" <<'PYEOF'
import colorsys, os, re

def g(k, d=""):
    return (os.environ.get(k) or d).strip()

def valid(h):
    return isinstance(h, str) and bool(re.match(r'^#[0-9a-fA-F]{6}$', h or ''))

def rgb(h):
    h = h.lstrip('#')
    return tuple(int(h[i:i + 2], 16) for i in (0, 2, 4))

def tohex(v):
    return '#%02x%02x%02x' % tuple(max(0, min(255, round(c))) for c in v)

def mix(a, b, t):
    if not (valid(a) and valid(b)):
        return a or b
    ca, cb = rgb(a), rgb(b)
    return tohex(tuple(ca[i] + (cb[i] - ca[i]) * t for i in range(3)))

def lum(h):
    r, gr, b = (c / 255 for c in rgb(h))
    lin = lambda c: c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4
    return 0.2126 * lin(r) + 0.7152 * lin(gr) + 0.0722 * lin(b)

def hsl_triplet(h):
    r, gr, b = (c / 255 for c in rgb(h))
    hh, l, s = colorsys.rgb_to_hls(r, gr, b)
    return "%d %d%% %d%%" % (round(hh * 360) % 360, round(s * 100), round(l * 100))

def rgba(h, a):
    r, gr, b = rgb(h)
    return "rgba(%d, %d, %d, %s)" % (r, gr, b, a)

bg = g('BG', '#1e1e2e')
fg = g('FG', '#cdd6f4')
if not valid(bg):
    bg = '#1e1e2e'
if not valid(fg):
    fg = '#cdd6f4'
accent = g('ACCENT') if valid(g('ACCENT')) else fg
sel = g('SELECTION_BG') if valid(g('SELECTION_BG')) else mix(bg, fg, 0.18)
sel_fg = g('SELECTION_FG') if valid(g('SELECTION_FG')) else fg
surface = g('LINE_HIGHLIGHT') if valid(g('LINE_HIGHLIGHT')) else mix(bg, fg, 0.08)
deep = g('DEEP_BG') if valid(g('DEEP_BG')) else mix(bg, '#000000', 0.30)
darkest = g('DARKEST_BG') if valid(g('DARKEST_BG')) else mix(deep, '#000000', 0.30)
secondary = g('SECONDARY_FG') if valid(g('SECONDARY_FG')) else mix(fg, bg, 0.28)
muted = g('MUTED') if valid(g('MUTED')) else mix(fg, bg, 0.48)
bright = g('ANSI_BrightWhite') if valid(g('ANSI_BrightWhite')) else fg
green = g('ANSI_Green') if valid(g('ANSI_Green')) else '#a6e3a1'
red = g('ANSI_Red') if valid(g('ANSI_Red')) else '#f38ba8'
yellow = g('ANSI_Yellow') if valid(g('ANSI_Yellow')) else '#f9e2af'
teal = g('ANSI_Cyan') if valid(g('ANSI_Cyan')) else green
purple = g('ANSI_Magenta') if valid(g('ANSI_Magenta')) else accent
blue = g('ANSI_Blue') if valid(g('ANSI_Blue')) else accent
magenta = purple
mode = 'light' if 'LIGHT' in (os.environ.get('THEME_MODE') or '') else 'dark'
title = re.sub(r'[\r\n*/]+', ' ', g('ACTIVE_THEME')).strip() or 'unknown theme'

# Neutral ramp: Discord's primary scale runs light (100) to dark (900) in both
# themes. Walk our palette's role colours by relative luminance, at the same
# darkness fraction Discord's own stops use, so text and surface stops land
# where Discord expects them instead of bunching up.
default_lightness = {
    100: 97.6, 130: 95.5, 160: 92.9, 200: 90.0, 230: 87.1, 260: 83.7,
    300: 78.8, 330: 73.3, 345: 67.5, 360: 61.2, 400: 52.9, 430: 44.9,
    460: 38.0, 500: 32.5, 530: 27.3, 560: 23.5, 600: 20.6, 630: 18.0,
    645: 16.9, 660: 14.7, 700: 12.5, 730: 11.0, 760: 9.2, 800: 7.3,
    830: 4.9, 860: 2.5, 900: 0.8,
}
stops = [100, 130, 160, 200, 230, 260, 300, 330, 345, 360, 400, 430, 460,
         500, 530, 560, 600, 630, 645, 660, 700, 730, 760, 800, 830, 860, 900]

def lin(c):
    return c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4

def gray_lum(lightness):
    v = max(0.0, min(1.0, lightness))
    return lin(v)

anchors = [fg, secondary, muted, surface, bg, deep, darkest]
anchors = [a for a in dict.fromkeys(anchors) if valid(a)]
anchors.sort(key=lum, reverse=True)  # lightest -> darkest
a_lums = [lum(a) for a in anchors]
a_hi, a_lo = max(a_lums), min(a_lums)
a_pos = [(a_hi - l) / (a_hi - a_lo) if a_hi > a_lo else 0.0 for l in a_lums]

def sample(pos):
    if len(anchors) == 1:
        return anchors[0]
    if pos <= a_pos[0]:
        return anchors[0]
    if pos >= a_pos[-1]:
        return anchors[-1]
    for i in range(len(anchors) - 1):
        lo, hi = a_pos[i], a_pos[i + 1]
        if hi <= lo:
            continue
        if lo <= pos <= hi:
            return mix(anchors[i], anchors[i + 1], (pos - lo) / (hi - lo))
    return anchors[-1]

d_hi = gray_lum(default_lightness[100] / 100)
d_lo = gray_lum(default_lightness[900] / 100)
primary = {}
for stop in stops:
    p = (d_hi - gray_lum(default_lightness[stop] / 100)) / (d_hi - d_lo)
    primary[stop] = sample(p)

# Discord's newer design system derives chat, rails, inputs, borders and text
# from a 100-stop --neutral-* scale (1 = lightest, 100 = darkest, in every
# theme class). Those variables are declared on .theme-dark/.theme-midnight/etc
# elements, so overriding :root alone is not enough: the rules below also match
# the theme classes. Mapping the scale here recolours every derived value at
# once. Lightness stops are Discord's own, so text/surface stops keep their
# intended contrast.
neutral_l = (
    100.0, 98.431, 97.059, 95.49, 94.118, 92.549, 91.373, 89.804, 88.431, 86.863,
    85.49, 83.922, 82.745, 81.176, 79.804, 78.235, 77.059, 75.49, 74.118, 72.549,
    71.373, 70.0, 68.431, 67.255, 65.686, 64.314, 63.137, 61.569, 60.392, 59.02,
    57.647, 56.275, 55.098, 53.529, 52.353, 50.98, 49.608, 48.235, 47.059, 45.882,
    44.314, 43.137, 41.961, 40.588, 39.412, 38.235, 36.863, 35.49, 34.314, 33.137,
    32.353, 31.765, 31.176, 30.588, 29.804, 29.216, 28.431, 28.039, 27.255, 26.471,
    25.882, 25.294, 24.706, 23.922, 23.529, 22.745, 22.157, 21.569, 20.98, 20.392,
    19.608, 19.216, 18.431, 18.039, 17.255, 16.667, 16.275, 15.49, 15.098, 14.314,
    13.725, 13.333, 12.549, 12.157, 11.373, 10.98, 10.392, 9.804, 9.216, 8.824,
    8.039, 7.451, 6.863, 5.882, 5.098, 4.314, 3.137, 2.157, 0.98, 0.0,
)
neutral = {}
for n in range(1, 101):
    p = (d_hi - gray_lum(neutral_l[n - 1] / 100)) / (d_hi - d_lo)
    neutral[n] = sample(p)

# Brand ramp: tint toward white below 500, shade toward black above it.
brand = {}
for stop in stops:
    if stop <= 500:
        brand[stop] = mix(accent, '#ffffff', (500 - stop) / 400 * 0.82)
    else:
        brand[stop] = mix(accent, '#000000', (stop - 500) / 400 * 0.82)

border_muted = rgba(fg, '0.10')
border_normal = rgba(fg, '0.16')
border_strong = rgba(fg, '0.26')
surface_high = mix(deep, surface, 0.55)
surface_highest = mix(surface, fg, 0.05)

sem = {
    'background-primary': bg,
    'background-mobile-primary': bg,
    'background-secondary': deep,
    'background-mobile-secondary': deep,
    'background-secondary-alt': deep,
    'background-tertiary': deep,
    'background-accent': mix(bg, muted, 0.60),
    'background-floating': deep,
    'background-nested-floating': deep,
    'background-base-low': deep,
    'background-base-lower': bg,
    'background-base-lowest': bg,
    'bg-base-primary': bg,
    'bg-base-secondary': deep,
    'bg-base-tertiary': bg,
    'bg-mod-faint': rgba(fg, '0.08'),
    'bg-mod-subtle': rgba(fg, '0.12'),
    'bg-mod-strong': rgba(fg, '0.20'),
    'bg-surface-overlay-tmp': surface,
    'custom-channel-members-bg': deep,
    'bg-brand': accent,
    'brand-experiment': accent,
    'background-modifier-hover': rgba(sel, '0.18'),
    'background-modifier-active': rgba(sel, '0.28'),
    'background-modifier-selected': rgba(sel, '0.38'),
    'background-modifier-accent': rgba(fg, '0.10'),
    'background-mentioned': rgba(sel, '0.55'),
    'background-mentioned-hover': rgba(sel, '0.70'),
    'background-message-hover': rgba(sel, '0.18'),
    'background-message-highlight': rgba(accent, '0.12'),
    'background-message-highlight-hover': rgba(accent, '0.08'),
    'channeltextarea-background': surface,
    'activity-card-background': deep,
    'modal-background': bg,
    'modal-footer-background': deep,
    'input-background': deep,
    'bg-surface-raised': surface,
    'bg-surface-overlay': surface,
    'deprecated-card-bg': rgba(surface, '0.60'),
    'deprecated-card-editable-bg': rgba(surface, '0.35'),
    'deprecated-store-bg': bg,
    'deprecated-quickswitcher-input-background': deep,
    'scrollbar-thin-thumb': muted,
    'scrollbar-thin-track': 'transparent',
    'scrollbar-auto-thumb': muted,
    'scrollbar-auto-track': 'transparent',
    'scrollbar-auto-scrollbar-color-thumb': muted,
    'scrollbar-auto-scrollbar-color-track': 'transparent',
    'text-normal': fg,
    'text-default': fg,
    'text-strong': bright,
    'text-subtle': secondary,
    'text-muted': secondary,
    'text-link': accent,
    'text-brand': accent,
    'text-positive': green,
    'text-warning': yellow,
    'text-danger': red,
    'header-primary': bright,
    'header-secondary': secondary,
    'channels-default': secondary,
    'interactive-normal': secondary,
    'interactive-hover': fg,
    'interactive-active': bright,
    'interactive-muted': muted,
    'focus-primary': accent,
    'info-positive-foreground': green,
    'info-warning-foreground': yellow,
    'info-danger-foreground': red,
    'status-positive': green,
    'status-warning': yellow,
    'status-danger': red,
    'textbox-markdown-syntax': muted,
    # New design token families (surfaces, inputs, borders, interactive state).
    'app-frame-background': bg,
    'app-frame-border': border_normal,
    'background-surface-high': surface_high,
    'background-surface-higher': surface,
    'background-surface-highest': surface_highest,
    'background-gradient-app-frame': bg,
    'background-gradient-low': deep,
    'background-gradient-lower': bg,
    'background-gradient-lowest': bg,
    'background-gradient-chat': bg,
    'background-gradient-high': surface_high,
    'background-gradient-higher': surface,
    'background-gradient-highest': surface_highest,
    'background-mod-muted': rgba(sel, '0.08'),
    'background-mod-subtle': rgba(sel, '0.12'),
    'background-mod-normal': rgba(sel, '0.18'),
    'background-mod-strong': rgba(sel, '0.26'),
    'background-brand': accent,
    'background-code': rgba(accent, '0.10'),
    'background-code-addition': rgba(green, '0.12'),
    'background-code-deletion': rgba(red, '0.12'),
    'mention-background': rgba(accent, '0.22'),
    'mention-foreground': bright,
    'chat-background-default': bg,
    'chat-text-muted': secondary,
    'channel-icon': secondary,
    'channel-text-area-placeholder': muted,
    'input-background-default': deep,
    'input-text-default': fg,
    'input-placeholder-text-default': muted,
    'input-border-default': border_normal,
    'input-border-hover': border_strong,
    'input-border-active': accent,
    'input-border-error-default': red,
    'interactive-text-default': secondary,
    'interactive-text-hover': fg,
    'interactive-text-active': bright,
    'interactive-icon-default': secondary,
    'interactive-icon-hover': fg,
    'interactive-icon-active': bright,
    'interactive-background-hover': rgba(sel, '0.14'),
    'interactive-background-active': rgba(sel, '0.20'),
    'interactive-background-selected': rgba(sel, '0.30'),
    'border-muted': border_muted,
    'border-normal': border_normal,
    'border-strong': border_strong,
    'border-subtle': border_muted,
    'border-focus': accent,
    'text-feedback-critical': red,
    'text-feedback-info': blue,
    'text-feedback-positive': green,
    'text-feedback-warning': yellow,
    'background-feedback-critical': rgba(red, '0.08'),
    'background-feedback-info': rgba(blue, '0.08'),
    'background-feedback-positive': rgba(green, '0.08'),
    'background-feedback-warning': rgba(yellow, '0.08'),
    'text-code-comment': muted,
    'text-code-keyword': magenta,
    'text-code-string': green,
    'text-code-number': yellow,
    'text-code-attribute': yellow,
    'text-code-builtin': accent,
    'text-code-title': bright,
    'text-code-type': teal,
    'text-code-variable': fg,
    'text-code-property': teal,
    'text-code-link': accent,
    'text-code-addition': green,
    'text-code-deletion': red,
    'text-code-error': red,
    'text-code-operator': magenta,
    'text-code-escape': magenta,
    'text-code-section': magenta,
    'text-code-bullet': secondary,
    'text-code-regexp': green,
    'text-code-tag': magenta,
    'text-code-decorator': yellow,
    'text-code-namespace': accent,
}

out = ["/* Generated by sync_theme.sh from %s — do not edit. */" % title,
       ":root, .theme-dark, .theme-light, .theme-midnight, .theme-darker, .theme-amoled, .custom-theme-background {",
       "  color-scheme: %s !important;" % mode]
for stop in stops:
    out.append("  --primary-%d: %s !important;" % (stop, primary[stop]))
    out.append("  --primary-%d-hsl: %s !important;" % (stop, hsl_triplet(primary[stop])))
for stop in stops:
    out.append("  --brand-%d: %s !important;" % (stop, brand[stop]))
    out.append("  --brand-%d-hsl: %s !important;" % (stop, hsl_triplet(brand[stop])))
for n in range(1, 101):
    out.append("  --neutral-%d: %s !important;" % (n, neutral[n]))
    out.append("  --neutral-%d-hsl: %s !important;" % (n, hsl_triplet(neutral[n])))
out += [
    "  --green-360: %s !important;" % green,
    "  --green-360-hsl: %s !important;" % hsl_triplet(green),
    "  --red-400: %s !important;" % red,
    "  --red-400-hsl: %s !important;" % hsl_triplet(red),
    "  --yellow-300: %s !important;" % yellow,
    "  --yellow-300-hsl: %s !important;" % hsl_triplet(yellow),
]
for key, value in sem.items():
    out.append("  --%s: %s !important;" % (key, value))
out += [
    "}",
    "",
    "::selection {",
    "  background-color: %s !important;" % sel,
    "  color: %s !important;" % sel_fg,
    "}",
    "",
    "/* Keep links and code blocks readable against the synced surfaces. */",
    "a { color: var(--text-link); }",
    "",
]
print("\n".join(out))
PYEOF

    if [ -f "$theme_css" ] && cmp -s "$tmp_css" "$theme_css"; then
        rm -f "$tmp_css"
    else
        mv -f "$tmp_css" "$theme_css"
        chmod 0644 "$theme_css" 2>/dev/null || true
        echo "  Discord web app theme → ${ACTIVE_THEME:-unknown} ($theme_css)"
    fi

    # ── Register the extension with Brave (idempotent) ────────────────────
    if [ "$(register_extension_flag "$flags_conf" "$ext_dir")" = "CHANGED" ]; then
        echo "  Discord extension registered in $flags_conf"
    fi

    # The flag only takes effect when Brave starts; the CSS itself is live.
    case "$(brave_extension_state "$ext_dir")" in
        loaded) echo "  Discord web app extension loaded" ;;
        running)
            echo "  [note] Brave is running without the Discord theme extension;"
            echo "         close its windows and run 'omarchy restart browser' once to load it"
            ;;
        *) echo "  Discord theme extension will load on the next Brave launch" ;;
    esac
}

# ── Browser new tab (solid toolbar colour) ──────────────────────────────────
# Chromium has no policy for the new tab page's background colour, so a tiny
# unpacked extension overrides it with a plain page painted in the same colour
# as the toolbar. newtab.html is regenerated from the resolved palette, and the
# page re-reads theme.json, so every new tab shows the current colour
# immediately and an open one repaints on the next poll. Only the first
# registration needs Brave to be restarted once, because --load-extension and
# --disable-features are process-wide flags.
apply_browser_newtab() {
    if [ "${NEWTAB_SYNC:-1}" = "0" ]; then
        echo "  [debug] NEWTAB_SYNC=0 — skipping new tab background"
        return 0
    fi
    if [ "$IS_MACOS" = 1 ]; then
        echo "  [debug] new tab background needs a Chromium flags file — skipping on macOS"
        return 0
    fi
    if ! command -v brave >/dev/null 2>&1 && [ ! -d "$HOME/.config/BraveSoftware" ]; then
        echo "  [debug] Brave not installed — skipping new tab background"
        return 0
    fi

    local ext_dir="${NEWTAB_EXT_DIR:-$HOME/.config/theme-sync/newtab}"
    local flags_conf="${NEWTAB_FLAGS_CONF:-${DISCORD_FLAGS_CONF:-${XDG_CONFIG_HOME:-$HOME/.config}/brave-flags.conf}}"
    local hex
    hex=$(browser_toolbar_hex)
    if ! [[ "$hex" =~ ^[0-9a-f]{6}$ ]]; then
        echo "  [debug] invalid toolbar colour for the new tab background — skipping"
        return 0
    fi
    mkdir -p "$ext_dir"

    local mode="dark"
    [ "$THEME_MODE" = "THEME_MODE_LIGHT" ] && mode="light"

    # ── Extension shell (static; rewritten only when the version changes) ──
    if [ ! -f "$ext_dir/manifest.json" ] ||
        ! grep -q '"version": "1.1.0"' "$ext_dir/manifest.json" 2>/dev/null ||
        [ ! -f "$ext_dir/newtab.js" ]; then
        cat > "$ext_dir/manifest.json" <<'EOF'
{
  "manifest_version": 3,
  "name": "Theme Sync — New Tab",
  "version": "1.1.0",
  "description": "Paints the new tab page in the synced toolbar colour, this extension is installed by theme-sync",
  "chrome_url_overrides": {
    "newtab": "newtab.html"
  }
}
EOF
        cat > "$ext_dir/newtab.js" <<'EOF'
// The generated <style> paints the first frame; this keeps an already-open new
// tab in step when the theme changes, and applies the current colour on load.
(() => {
  const apply = (theme) => {
    if (!theme || !/^#[0-9a-fA-F]{6}$/.test(theme.background || "")) return;
    document.documentElement.style.backgroundColor = theme.background;
    if (document.body) document.body.style.backgroundColor = theme.background;
    document.documentElement.style.colorScheme =
      theme.mode === "light" ? "light" : "dark";
  };

  const refresh = async () => {
    try {
      const res = await fetch("theme.json", { cache: "no-store" });
      apply(await res.json());
    } catch (e) {
      /* extension reloading or file unavailable — retry next tick */
    }
  };

  refresh();
  setInterval(refresh, 1000);
})();
EOF
    fi

    # ── Solid page, regenerated from the current toolbar colour ───────────
    local tmp_html
    tmp_html=$(mktemp "${TMPDIR:-/tmp}/newtab.XXXXXX") || return 0
    cat > "$tmp_html" <<EOF
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="color-scheme" content="$mode">
<title>New Tab</title>
<style>
  html, body {
    height: 100%;
    margin: 0;
    background: #$hex;
  }
</style>
</head>
<body>
<script src="newtab.js"></script>
</body>
</html>
EOF

    if [ -f "$ext_dir/newtab.html" ] && cmp -s "$tmp_html" "$ext_dir/newtab.html"; then
        rm -f "$tmp_html"
    else
        mv -f "$tmp_html" "$ext_dir/newtab.html"
        chmod 0644 "$ext_dir/newtab.html" 2>/dev/null || true
        echo "  New tab background → #$hex ($ext_dir/newtab.html)"
    fi

    # The script re-reads this file, so a theme switch repaints an open new tab.
    local tmp_json
    tmp_json=$(mktemp "${TMPDIR:-/tmp}/newtab.XXXXXX") || return 0
    printf '{"background":"#%s","mode":"%s"}\n' "$hex" "$mode" > "$tmp_json"
    if [ -f "$ext_dir/theme.json" ] && cmp -s "$tmp_json" "$ext_dir/theme.json"; then
        rm -f "$tmp_json"
    else
        mv -f "$tmp_json" "$ext_dir/theme.json"
        chmod 0644 "$ext_dir/theme.json" 2>/dev/null || true
    fi

    # ── Register the extension with Brave (idempotent) ────────────────────
    if [ "$(register_extension_flag "$flags_conf" "$ext_dir")" = "CHANGED" ]; then
        echo "  New tab extension registered in $flags_conf"
    fi

    # Chrome 138+ draws a footer naming whichever extension overrides the new
    # tab. It is pure browser UI (not part of our page) and has no policy, but
    # its feature can be disabled with the normal Chromium feature switch.
    local footer_result
    footer_result=$(register_disabled_feature "$flags_conf" "NtpFooter")
    if [ "$footer_result" = "CHANGED" ]; then
        echo "  New tab footer disabled in $flags_conf"
    fi

    case "$(brave_extension_state "$ext_dir")" in
        loaded)
            echo "  New tab extension loaded"
            [ "$footer_result" = "CHANGED" ] &&
                echo "  [note] restart Brave once to hide the new tab footer"
            ;;
        running)
            echo "  [note] Brave is running without the new tab extension;"
            echo "         close its windows and run 'omarchy restart browser' once to load it"
            ;;
        *) echo "  New tab extension will load on the next Brave launch" ;;
    esac
}

install_via_cli() {
    local CLI="$1" ID="$2"
    echo "  Installing $ID via $CLI …"
    "$CLI" --install-extension "$ID" --force 2>/dev/null
    return 0
}

install_via_copy() {
    local EXT_DIR="$1" SRC="$2"
    mkdir -p "$EXT_DIR"
    local FOLDER
    FOLDER=$(basename "$SRC")
    if [ ! -d "$EXT_DIR/$FOLDER" ]; then
        echo "  Copying $(basename "$SRC") → $EXT_DIR"
        cp -R "$SRC" "$EXT_DIR/$FOLDER"
    fi
}

ensure_settings() {
    local SETTINGS="$1"
    mkdir -p "$(dirname "$SETTINGS")"
    if [ ! -f "$SETTINGS" ]; then
        echo '{}' > "$SETTINGS"
    fi
}

set_theme_name() {
    local SETTINGS="$1"
    TMP=$(mktemp)
    JQ_SCRIPT='del(.["workbench.colorCustomizations"])'
    JQ_SCRIPT+=' | .["workbench.colorTheme"] = "'"$ACTIVE_THEME"'"'
    if [ -n "$VSCODE_AUTO_DETECT" ]; then
        JQ_SCRIPT+=' | .["window.autoDetectColorScheme"] = true'
        [ -n "$VSCODE_PREFERRED_LIGHT" ] && JQ_SCRIPT+=' | .["workbench.preferredLightColorTheme"] = "'"$VSCODE_PREFERRED_LIGHT"'"'
        [ -n "$VSCODE_PREFERRED_DARK" ]  && JQ_SCRIPT+=' | .["workbench.preferredDarkColorTheme"] = "'"$VSCODE_PREFERRED_DARK"'"'
    else
        JQ_SCRIPT+=' | del(.["window.autoDetectColorScheme"])'
        JQ_SCRIPT+=' | del(.["workbench.preferredLightColorTheme"])'
        JQ_SCRIPT+=' | del(.["workbench.preferredDarkColorTheme"])'
    fi
    _clean_json < "$SETTINGS" | jq "$JQ_SCRIPT" > "$TMP" 2>/dev/null && mv "$TMP" "$SETTINGS" || rm -f "$TMP"
}

apply_targets() {

    # ── 7. Write Ghostty config ──────────────────────────────────────────────
    # Omarchy renders its own Ghostty theme and owns ~/.config/ghostty; writing
    # our inline block there would fight the theme-set pipeline.
    if [ -d "$HOME/.local/state/omarchy" ] || command -v omarchy >/dev/null 2>&1; then
        echo "  [debug] Omarchy manages Ghostty theming — skipping"
    else
    # Remove old inline sync block, stale config-file directive, and theme lines
    sed_inplace '/^[[:space:]]*# BEGIN SYNC_THEME/,/^[[:space:]]*# END SYNC_THEME/d' "$GHOSTTY_CONFIG"
    sed_inplace '/^[[:space:]]*config-file[[:space:]]*=.*sync-theme/d' "$GHOSTTY_CONFIG"
    sed_inplace '/^[[:space:]]*theme[[:space:]]*=/d' "$GHOSTTY_CONFIG"
    # Clean up any old separate theme file
    rm -f "$HOME/.config/ghostty/themes/sync-theme"

    if [ "$IS_MACOS" = 1 ]; then
        # The macOS-specific config file is loaded AFTER the XDG config and
        # overrides it. Delete it so our XDG config takes full effect.
        rm -f "$HOME/Library/Application Support/com.mitchellh.ghostty/config.ghostty"
    fi

    # Write colors inline in the main config (no separate theme file needed)
    mkdir -p "$(dirname "$GHOSTTY_CONFIG")"
    {
        echo ""
        echo "# BEGIN SYNC_THEME"
        echo "background = $BG"
        echo "foreground = $FG"
        [ -n "$SELECTION_FG" ] && echo "selection-foreground = $SELECTION_FG"
        echo "selection-background = $SELECTION_BG"
        for pair in \
            "0=$ANSI_Black" "1=$ANSI_Red" "2=$ANSI_Green" "3=$ANSI_Yellow" \
            "4=$ANSI_Blue" "5=$ANSI_Magenta" "6=$ANSI_Cyan" "7=$ANSI_White" \
            "8=$ANSI_BrightBlack" "9=$ANSI_BrightRed" "10=$ANSI_BrightGreen" \
            "11=$ANSI_BrightYellow" "12=$ANSI_BrightBlue" "13=$ANSI_BrightMagenta" \
            "14=$ANSI_BrightCyan" "15=$ANSI_BrightWhite"; do
            idx=${pair%%=*}
            val=${pair#*=}
            [ -n "$val" ] && echo "palette = $idx=$val"
        done
        echo "# END SYNC_THEME"
    } >> "$GHOSTTY_CONFIG"

    reload_ghostty
    fi

    # ── 7b. Herdr TUI (config-file driven, hot-reloaded) ───────────────────
    apply_herdr

    # ── 7c. Hermes TUI/CLI/desktop (skins/sync-theme.yaml, live repaint) ──
    apply_hermes

    # ── 7d. LazyVim (Omarchy's rendered neovim.lua, live reload) ──────────
    apply_neovim

    # ── 8. Install theme extension + sync to fork editors ───────────────────
    # Forks share the VS Code marketplace, so install the extension and set the
    # theme name rather than extracting colours as colorCustomizations.
    for fork in "${FORKS[@]}"; do
        IFS='|' read -r NAME SETTINGS EXT_DIR CLI <<< "$fork"

        # Skip editors that are not installed; never create their config trees.
        if [ ! -d "$APP_SUPPORT_DIR/$NAME" ] && { [ -z "$CLI" ] || ! command -v "$CLI" >/dev/null 2>&1; }; then
            echo "  [debug] $NAME not installed — skipping"
            continue
        fi

        # Ensure the settings file and extensions dir exist
        ensure_settings "$SETTINGS"
        [ -n "$EXT_DIR" ] && mkdir -p "$EXT_DIR"

        if [ -n "$EXTENSION_ID" ]; then
            INSTALLED=false
            # Prefer CLI (it handles platform detection, marketplace, etc.)
            if [ -n "$CLI" ] && command -v "$CLI" &>/dev/null; then
                install_via_cli "$CLI" "$EXTENSION_ID" && INSTALLED=true
            fi
            # Fallback: copy the extension directory from VS Code
            if [ "$INSTALLED" = false ] && [ -n "$EXTENSION_DIR" ] && [ -n "$EXT_DIR" ]; then
                install_via_copy "$EXT_DIR" "$EXTENSION_DIR"
            fi
        fi

        if [ "$NAME" = "OpenCode" ]; then
            # OpenCode editor fork: set workbench.colorTheme for its native
            # theme engine (CLI/TUI theming is handled by apply_opencode).
            set_theme_name "$SETTINGS"
            echo "Synced theme name to OpenCode (workbench.colorTheme)"
        else
            # Other forks (VS Code, Cursor, etc.) use settings.json theme
            set_theme_name "$SETTINGS"
            echo "Synced theme name to $SETTINGS"
        fi
    done

    # ── 9. OpenCode CLI/TUI v2 native theme ────────────────────────────────
    apply_opencode

    # ── 10. Antigravity.app (agent app, not editor fork) ────────────────────
    # Antigravity.app reads theme from ~/.gemini/config/config.json, not
    # from its VS Code-style settings.json. It supports custom theme seeds
    # for light and dark modes with background, foreground, and primary colors.
    if [ -d "$APP_SUPPORT_DIR/Antigravity" ] || [ -d "$HOME/.gemini" ] || command -v antigravity >/dev/null 2>&1; then
    GEMINI_CONFIG="$HOME/.gemini/config/config.json"
    mkdir -p "$(dirname "$GEMINI_CONFIG")"

    python3 <<PYEOF
import json, os

path = "$GEMINI_CONFIG"
config = {}
if os.path.exists(path):
    try:
        with open(path) as f:
            config = json.load(f)
    except json.JSONDecodeError:
        pass

us = config.setdefault("userSettings", {})
us["themeMode"] = "$THEME_MODE"
us["customThemeSeedsLight"] = {
    "background": "$BG",
    "foregroundOverride": "$FG",
    "primary": "$ACCENT"
}
us["customThemeSeedsDark"] = {
    "background": "$BG",
    "foregroundOverride": "$FG",
    "primary": "$ACCENT"
}

with open(path, "w") as f:
    json.dump(config, f, indent=2)
PYEOF
    echo "Synced theme to $GEMINI_CONFIG (mode=$THEME_MODE)"
    else
        echo "  [debug] Antigravity not installed — skipping"
    fi

    # ── 11. Codex TUI native theme ─────────────────────────────────────────
    apply_codex

    # ── 12. Home Assistant frontend theme (only on the HA host) ────────────
    apply_home_assistant

    # ── 13. Brave/Chromium toolbar colour ──────────────────────────────────
    apply_brave

    # ── 14. Brave/Chromium new tab background ──────────────────────────────
    apply_browser_newtab

    # ── 15. Discord web app page content (local CSS extension) ─────────────
    apply_discord

    echo "Sync complete"
}

# ── SSH sync ─────────────────────────────────────────────────────────────────
# The resolved colour set is pushed to each remote host as %q-quoted shell
# assignments followed by this script itself, which re-executes in
# --apply-remote mode on the far side. One ssh connection per host; nothing
# needs to be pre-installed beyond python3 + jq.

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=8)

PAYLOAD_VARS=(
    ACTIVE_THEME THEME_MODE BG FG CURSOR
    SELECTION_BG SELECTION_FG LINE_HIGHLIGHT FIND_MATCH_BG FIND_MATCH_FG
    ACCENT COLORS TOKEN_FGS EXTENSION_ID
    VSCODE_AUTO_DETECT VSCODE_PREFERRED_LIGHT VSCODE_PREFERRED_DARK
    ANSI_Black ANSI_Red ANSI_Green ANSI_Yellow
    ANSI_Blue ANSI_Magenta ANSI_Cyan ANSI_White
    ANSI_BrightBlack ANSI_BrightRed ANSI_BrightGreen ANSI_BrightYellow
    ANSI_BrightBlue ANSI_BrightMagenta ANSI_BrightCyan ANSI_BrightWhite
    THEME_SOURCE_RESOLVED
    DEEP_BG DARKEST_BG SECONDARY_FG MUTED
    NEOVIM_THEME_SPEC_B64
    HA_URL HA_THEME_NAME HA_CONFIG_DIR HA_INSECURE HA_TOKEN
)

_b64decode() {
    python3 -c 'import sys, base64; sys.stdout.buffer.write(base64.b64decode(sys.stdin.read().strip()))'
}

# Bundle the theme extension itself (so forks without a CLI can copy it),
# unless it is too large to be worth shipping over the wire.
build_extension_bundle() {
    BUNDLE_TGZ_B64=""
    BUNDLE_EXT_NAME=""
    if [ -n "${EXTENSION_DIR:-}" ] && [ -d "$EXTENSION_DIR" ]; then
        local size_kb
        size_kb=$(du -sk "$EXTENSION_DIR" 2>/dev/null | cut -f1)
        if [ "${size_kb:-0}" -le 15360 ]; then
            BUNDLE_EXT_NAME=$(basename "$EXTENSION_DIR")
            BUNDLE_TGZ_B64=$(tar -C "$(dirname "$EXTENSION_DIR")" -cz "$BUNDLE_EXT_NAME" | base64 | tr -d '\n')
        else
            echo "  (theme extension exceeds 15 MB — remotes will use CLI install only)"
        fi
    fi
}

emit_payload_prelude() {
    local tgz_b64="$1" ext_name="$2" v val
    echo "# ---- sync_theme payload (generated; do not edit) ----"
    for v in "${PAYLOAD_VARS[@]}"; do
        val="${!v:-}"
        printf 'SYNC_%s=%q\n' "$v" "$val"
    done
    printf 'SYNC_EXTENSION_TGZ_B64=%s\n' "$tgz_b64"
    printf 'SYNC_EXTENSION_NAME=%q\n' "$ext_name"
}

load_payload_vars() {
    local v ref
    for v in "${PAYLOAD_VARS[@]}"; do
        ref="SYNC_$v"
        printf -v "$v" '%s' "${!ref:-}"
    done
}

RECEIVER_TMP=""
cleanup_receiver_tmp() { [ -n "$RECEIVER_TMP" ] && rm -rf "$RECEIVER_TMP"; }
trap cleanup_receiver_tmp EXIT

stage_remote_extras() {
    RECEIVER_TMP=$(mktemp -d "${TMPDIR:-/tmp}/sync-theme-receiver.XXXXXX")

    EXTENSION_DIR=""
    if [ -n "${SYNC_EXTENSION_TGZ_B64:-}" ] && [ -n "${SYNC_EXTENSION_NAME:-}" ]; then
        printf '%s' "$SYNC_EXTENSION_TGZ_B64" | _b64decode > "$RECEIVER_TMP/ext.tgz" 2>/dev/null
        if tar -C "$RECEIVER_TMP" -xzf "$RECEIVER_TMP/ext.tgz" 2>/dev/null &&
           [ -d "$RECEIVER_TMP/$SYNC_EXTENSION_NAME" ]; then
            EXTENSION_DIR="$RECEIVER_TMP/$SYNC_EXTENSION_NAME"
        fi
    fi
}

# Run something on a remote. A spec is either a plain ssh destination
# ("user@host") or "cmd:<command>" for anything that behaves like
# `ssh host <cmd>` — e.g. the infrastructure ssh-as-operator.sh wrapper that
# mints a Vault-signed certificate for managed guests.
remote_run() {
    local spec="$1"
    shift
    local command_string="$*"

    # A spec may wrap the receiver command: "%CMD%" is replaced by the command
    # text, so a remote can run it as another user, e.g.
    #   cmd:ssh-as-operator.sh personal agent-harness "sudo -H -u agent %CMD%"
    if [[ "$spec" == cmd:* && "${spec#cmd:}" == *"%CMD%"* ]]; then
        local body
        body="${spec#cmd:}"
        body="${body//%CMD%/$command_string}"
        bash -c "$body"
        return
    fi

    case "$spec" in
        cmd:*)
            bash -c "${spec#cmd:} \"\$@\"" _ "$@"
            ;;
        *)
            ssh "${SSH_OPTS[@]}" "$spec" "$@"
            ;;
    esac
}

push_to_remote() {
    local host="$1"

    # Preflight: reachable + receiver dependencies present. Skipped for
    # "%CMD%" specs (wrapped commands such as sudo -u), where the push itself
    # is the connectivity check.
    if [[ "$host" != *"%CMD%"* ]] &&
        ! remote_run "$host" 'command -v python3 >/dev/null 2>&1 && command -v jq >/dev/null 2>&1'; then
        echo "  [warn] $host: unreachable or missing python3/jq — skipped"
        return 1
    fi

    build_extension_bundle

    echo "→ Pushing theme to $host …"
    if { emit_payload_prelude "$BUNDLE_TGZ_B64" "$BUNDLE_EXT_NAME"; cat "$SELF_PATH"; } |
        remote_run "$host" 'bash -s -- --apply-remote'; then
        echo "  ✓ $host synced"
    else
        echo "  [warn] $host: sync failed — skipped"
        return 1
    fi
}

push_remotes() {
    local host rc=0
    for host in "${REMOTES[@]}"; do
        push_to_remote "$host" || rc=1
    done
    return $rc
}

sync_once() {
    resolve_theme
    apply_targets
    if [ "${#REMOTES[@]}" -gt 0 ]; then
        push_remotes || true
    fi
}

# ── Watch mode ───────────────────────────────────────────────────────────────
# Returns a stable fingerprint of the theme-related settings AND the current
# OS appearance so we can detect when VS Code switches theme (either manually
# or via auto-detect) or when the system toggles light/dark.
get_theme_fingerprint() {
    local fp

    # Omarchy exposes a change token: theme.generation bumps on every
    # `omarchy theme set`, so polling it is cheaper than hashing the palette.
    if [ "$THEME_SOURCE_RESOLVED" = "omarchy" ]; then
        printf '%s|%s\n' \
            "$(cat "$OMARCHY_STATE_DIR/theme.name" 2>/dev/null)" \
            "$(cat "$OMARCHY_STATE_DIR/theme.generation" 2>/dev/null)"
        return
    fi

    fp=$(_clean_json < "$VSCODE_SETTINGS" | jq -c '{
        auto: .["window.autoDetectColorScheme"],
        light: .["workbench.preferredLightColorTheme"],
        dark: .["workbench.preferredDarkColorTheme"],
        theme: .["workbench.colorTheme"]
    }' 2>/dev/null) || fp=""
    if [ -z "$fp" ]; then
        echo ""
        return
    fi
    if [ "$IS_MACOS" = 1 ]; then
        MACOS_MODE=$(defaults read -g AppleInterfaceStyle 2>/dev/null || echo "Light")
    fi
    printf '%s|%s\n' "$fp" "$MACOS_MODE"
}

install_autostart() {
    local unit_dir="$HOME/.config/systemd/user"
    local unit_name="theme-sync.service"
    local target="graphical-session.target"
    local part_of_line=""

    if ! command -v systemctl >/dev/null 2>&1 || ! systemctl --user show-environment >/dev/null 2>&1; then
        echo "No systemd user session; add '$SELF_PATH --watch' to your session autostart instead." >&2
        return 1
    fi
    if ! systemctl --user list-unit-files 2>/dev/null | grep -q '^graphical-session.target'; then
        target="default.target"
    else
        part_of_line="PartOf=graphical-session.target"
    fi

    mkdir -p "$unit_dir"
    cat > "$unit_dir/$unit_name" <<EOF
[Unit]
Description=Sync the current desktop theme to apps and remote hosts
After=$target
$part_of_line

[Service]
Type=simple
ExecStart=$SELF_PATH --watch
Environment=THEME_SYNC_CONFIG=$THEME_SYNC_CONFIG
Environment=PATH=%h/.local/bin:%h/.local/share/mise/shims:/usr/local/bin:/usr/bin:/bin
Restart=always
RestartSec=5

[Install]
WantedBy=$target
EOF

    systemctl --user daemon-reload
    systemctl --user enable "$unit_name"
    systemctl --user restart "$unit_name"
    echo "Installed $unit_dir/$unit_name (WantedBy=$target) and started it."
    systemctl --user --no-pager status "$unit_name" 2>/dev/null | head -5 || true
}

usage() {
    cat <<EOF
Usage: $(basename "$0") [--watch] [--source auto|omarchy|vscode]
                       [--remote user@host|cmd:<command>]... [--install-autostart]

  (no flags)     Resolve the current theme and sync all local targets, then push
                 to every remote (defaults can come from $THEME_SYNC_CONFIG).
  --source SRC   Theme source: "omarchy" reads Omarchy's rendered colors.toml +
                 ghostty.conf, "vscode" reads VS Code settings (the macOS path),
                 "auto" (default) prefers Omarchy when it is present.
  --watch        Keep running; poll the source theme every 2s and re-sync
                 (locally and to all remotes) on every change.
  --remote SPEC  Additionally push the resolved theme. "user@host" uses ssh;
                 "cmd:<command>" runs <command> like an ssh host, e.g.
                 'cmd:~/programming/infrastructure/scripts/ssh-as-operator.sh personal ha'.
                 Repeatable. A remote only needs python3 and jq.
  --install-autostart
                 Write and enable a systemd --user unit that runs --watch at
                 login (WantedBy=graphical-session.target when available).
  --help         Show this help.
EOF
}

main() {
    MODE="run"
    REMOTES=()
    if declare -p THEME_SYNC_REMOTES >/dev/null 2>&1; then
        REMOTES=("${THEME_SYNC_REMOTES[@]}")
    fi
    while [ $# -gt 0 ]; do
        case "$1" in
            --watch)
                MODE="watch" ;;
            --source)
                [ -n "${2:-}" ] || { echo "error: --source requires a value" >&2; exit 1; }
                case "$2" in
                    auto|omarchy|vscode) THEME_SYNC_SOURCE="$2" ;;
                    *) echo "error: unknown source: $2 (use auto|omarchy|vscode)" >&2; exit 1 ;;
                esac
                shift ;;
            --remote)
                [ -n "${2:-}" ] || { echo "error: --remote requires a host argument" >&2; exit 1; }
                REMOTES+=("$2")
                shift ;;
            --install-autostart)
                MODE="install-autostart" ;;
            --apply-remote)
                MODE="apply-remote" ;;
            --emit-payload)
                MODE="emit-payload" ;;
            --help|-h)
                usage
                exit 0 ;;
            *)
                echo "error: unknown option: $1" >&2
                usage >&2
                exit 1 ;;
        esac
        shift
    done

    case "$MODE" in
        install-autostart)
            install_autostart
            ;;
        apply-remote)
            # Receiver side of an SSH push: colours arrive via the payload
            # prelude; never touch the network or local detection here.
            # Non-interactive sshd rarely sources profile files, so prefer
            # ~/.local/bin (herdr, hermes, editor CLIs) on PATH when present.
            if [ -d "$HOME/.local/bin" ]; then
                case ":$PATH:" in
                    *":$HOME/.local/bin:"*) ;;
                    *) PATH="$HOME/.local/bin:$PATH" ;;
                esac
            fi
            for cmd in python3 jq; do
                command -v "$cmd" >/dev/null 2>&1 || {
                    echo "sync_theme receiver: missing dependency: $cmd" >&2
                    exit 1
                }
            done
            load_payload_vars
            stage_remote_extras
            apply_targets
            ;;
        emit-payload)
            # Debug helper: prints exactly what would be piped to a remote host.
            ensure_dependencies
            resolve_theme >&2
            build_extension_bundle
            emit_payload_prelude "$BUNDLE_TGZ_B64" "$BUNDLE_EXT_NAME"
            cat "$SELF_PATH"
            ;;
        run)
            ensure_dependencies
            resolve_theme
            apply_targets
            if [ "${#REMOTES[@]}" -gt 0 ]; then
                push_remotes || true
            fi
            ;;
        watch)
            ensure_dependencies
            echo "Watching theme changes (${THEME_SYNC_SOURCE}; poll every 2s)..."
            if [ "${#REMOTES[@]}" -gt 0 ]; then
                echo "Remotes: ${REMOTES[*]}"
            fi
            echo "Press Ctrl+C to stop."
            echo ""
            # Record the baseline BEFORE the initial sync. A sync can take tens
            # of seconds (remote pushes); if the theme changes during it, taking
            # the baseline afterwards would swallow the change and the watcher
            # would never re-sync it. Compare the next poll against this value
            # instead. The same rule applies inside the loop below: set the new
            # baseline before syncing, not after.
            LAST_FINGERPRINT=$(get_theme_fingerprint)
            sync_once
            while true; do
                sleep 2
                CURRENT_FINGERPRINT=$(get_theme_fingerprint)
                if [ -z "$CURRENT_FINGERPRINT" ]; then
                    echo "  (settings file vanished — waiting for it to reappear)"
                    LAST_FINGERPRINT=""
                    continue
                fi
                if [ "$CURRENT_FINGERPRINT" != "$LAST_FINGERPRINT" ]; then
                    echo ""
                    echo "== Theme changed, re-syncing... =="
                    LAST_FINGERPRINT="$CURRENT_FINGERPRINT"
                    sync_once
                    echo "== Watch resumed =="
                fi
            done
            ;;
    esac
}

main "$@"
