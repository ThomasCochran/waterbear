#!/usr/bin/env bash
# tools/check.sh — checks to run before a commit. Nothing on your system is touched: it works in a
# throwaway folder and only reads the project.
#
#   tools/check.sh            run every check
#   tools/check.sh --strict   shellcheck warnings count as failures too
#
# What it checks:
#   1. every script parses (bash -n)
#   2. shellcheck, when it's installed (sudo pacman -S shellcheck)
#   3. the version is the same in VERSION, PKGBUILD, aur/PKGBUILD and the README
#   4. every helper script named in the code exists in bin/, and no name from before 1.4.0 is left
#   5. the app catalog: bundles only name apps that exist, every "hook" app has its app_hook_ function
#   6. every color scheme has 21 colors, and renders through every template with nothing left unfilled
#      (the Hyprland .lua files are also checked as Lua, when luac is installed)
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1
STRICT=false; [[ "${1:-}" == --strict ]] && STRICT=true

red=$'\033[1;31m'; grn=$'\033[1;32m'; yel=$'\033[1;33m'; off=$'\033[0m'
FAILS=0; NOTES=0
head_() { printf '\n== %s\n' "$1"; }
pass()  { printf '%s ok%s %s\n' "$grn" "$off" "$1"; }
fail()  { printf '%s xx%s %s\n' "$red" "$off" "$1"; FAILS=$((FAILS + 1)); }
note()  { printf '%s !!%s %s\n' "$yel" "$off" "$1"; NOTES=$((NOTES + 1)); }

SCRIPTS=(waterbear install.sh lib/*.sh bin/* system/*.sh tools/*.sh)
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# ---------------------------------------------------------------------------
head_ "1. Scripts parse"
bad=0
for f in "${SCRIPTS[@]}"; do
    out=$(bash -n "$f" 2>&1) || { fail "$f: ${out%%$'\n'*}"; bad=1; }
done
(( bad )) || pass "${#SCRIPTS[@]} scripts"

# ---------------------------------------------------------------------------
head_ "2. shellcheck"
if command -v shellcheck > /dev/null; then
    if out=$(shellcheck -x -S error "${SCRIPTS[@]}" 2>&1); then pass "no errors"
    else echo "$out"; fail "shellcheck found errors"; fi
    if out=$(shellcheck -x -S warning "${SCRIPTS[@]}" 2>&1); then pass "no warnings"
    else
        n=$(grep -c '^In ' <<< "$out")
        if $STRICT; then echo "$out"; fail "$n shellcheck warning(s)"
        else note "$n shellcheck warning(s): see them with  tools/check.sh --strict"; fi
    fi
else
    note "shellcheck isn't installed, so this check was skipped (sudo pacman -S shellcheck)"
fi

# ---------------------------------------------------------------------------
head_ "3. Version"
ver=$(tr -d '[:space:]' < VERSION)
pk=$(sed -n 's/^pkgver=\([^ ]*\).*/\1/p' PKGBUILD)
rd=$(sed -n 's/^| \*\*Version\*\* | \(.*\) |$/\1/p' README.md)
[[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "VERSION is '$ver', not a number like 1.4.0"
[[ "$pk" == "$ver" ]] || fail "PKGBUILD says $pk, VERSION says $ver"
[[ "$rd" == "$ver" ]] || fail "README.md says $rd, VERSION says $ver"
if [[ -f aur/PKGBUILD ]]; then
    ak=$(sed -n 's/^pkgver=\([^ ]*\).*/\1/p' aur/PKGBUILD)
    [[ "$ak" == "$ver" ]] || note "aur/PKGBUILD says $ak, VERSION says $ver (tools/aur-release.sh sets it when you release)"
fi
[[ "$pk" == "$ver" && "$rd" == "$ver" ]] && pass "$ver everywhere"

# ---------------------------------------------------------------------------
head_ "4. Helper script names"
bad=0
# Anything written as a path into bin/ (bin/NAME, $WB_BIN/NAME, or `bin .. "NAME` in the Lua keybinds)
while read -r name; do
    [[ -f "bin/$name" ]] || { fail "'$name' is used in the code, but there is no bin/$name"; bad=1; }
done < <(grep -rhoE '(bin/|WB_BIN/|bin \.\. ")waterbear-[a-z][a-z-]*' waterbear install.sh lib bin templates system |
         sed -E 's/.*(waterbear-[a-z][a-z-]*)$/\1/' | sort -u)
# The names from before 1.4.0 may only appear in the list that cleans up their old links (lib/apply.sh)
old='clipboard\.sh|dropterm\.sh|keybind-search\.sh|powermenu\.sh|rofi-websearch\.sh|screenshot\.sh|status\.sh|waybar-sys\.sh|weekly-snapshot-login\.sh|steam-setup\.sh|eduroam-setup\.sh'
skip=$(grep -n 'for old in ' lib/apply.sh | head -n1 | cut -d: -f1)
while IFS= read -r line; do
    if [[ "$line" =~ ^lib/apply\.sh:([0-9]+): ]] && (( BASH_REMATCH[1] >= skip - 2 && BASH_REMATCH[1] <= skip + 1 )); then continue; fi
    fail "old script name: $line"; bad=1
done < <(grep -rnE "(^|[^a-z-])($old)" waterbear install.sh lib bin templates system README.md)
for f in bin/*; do [[ -x "$f" ]] || { fail "$f isn't executable"; bad=1; }; done
(( bad )) || pass "all there, no old names"

# ---------------------------------------------------------------------------
# The rest runs Waterbear's own code, with a throwaway HOME so nothing of yours is read or written
run() {  # run 'bash code' — prints the problems it finds, one per line
    HOME="$TMP/home" WATERBEAR_HOME="$ROOT" INTERACTIVE=false bash -c '
        set -uo pipefail
        mkdir -p "$HOME"
        . "$WATERBEAR_HOME/lib/core.sh"; . "$WB_HOME/lib/menu.sh"; . "$WB_HOME/lib/apply.sh"; . "$WB_HOME/lib/apps.sh"
        . "$WB_HOME/lib/system.sh"; . "$WB_HOME/lib/monitors.sh"; . "$WB_HOME/lib/palette.sh"
        state_load
        '"$1" 2>&1
}

head_ "5. App catalog"
out=$(run '
    for e in "${APP_CATALOG[@]}"; do
        IFS="|" read -r id sec label pkgs flags <<< "$e"
        [[ " ${APP_SECTIONS[*]/ /_} " == *" ${sec/ /_} "* ]] || echo "app $id is in section \"$sec\", which is not in APP_SECTIONS"
        if [[ "$flags" == *hook* ]]; then declare -F "app_hook_$id" > /dev/null || echo "app $id has the hook flag but there is no app_hook_$id"
        else declare -F "app_hook_$id" > /dev/null && echo "app_hook_$id exists but app $id has no hook flag (it never runs)"; fi
    done
    for b in "${APP_BUNDLES[@]}"; do
        for id in $(cut -d"|" -f3 <<< "$b"); do [[ -n "$(app_field "$id" 1)" ]] || echo "bundle ${b%%|*} names an app that does not exist: $id"; done
    done
    printf "%s\n" "${APP_CATALOG[@]%%|*}" | sort | uniq -d | sed "s/^/app id used twice: /"
    true')
if [[ -n "$out" ]]; then while IFS= read -r l; do fail "$l"; done <<< "$out"; else pass "apps, hooks and bundles agree"; fi

# ---------------------------------------------------------------------------
head_ "6. Color schemes and templates"
out=$(run '
    n=0
    for file in "$WB_HOME"/schemes/*; do
        s="${file##*/}"
        pal=$( . "$file"; echo "$PALETTE" )
        ok=1; c=0
        for hex in $pal; do c=$((c + 1)); [[ "$hex" =~ ^[0-9a-fA-F]{6}$ ]] || { echo "scheme $s: \"$hex\" is not a 6-digit hex color"; ok=0; }; done
        (( c == 21 )) || { echo "scheme $s: PALETTE has $c colors, it needs 21"; ok=0; }
        (( ok )) || continue
        for acc in "" $(scheme_accents "$s" | cut -d: -f1); do
            ACCENT="$acc"
            ( scheme_load "$s" ) > /dev/null 2>&1 || { echo "scheme $s${acc:+ ($acc)}: does not load"; continue; }
            scheme_load "$s"
            out="$HOME/render/$s${acc:+-$acc}"
            while IFS= read -r t; do
                ( render "$t" "$out/$t" ) > /dev/null 2>&1 || { echo "scheme $s: template $t does not render"; continue; }
                left=$(grep -oE "@@[A-Za-z0-9_]+@@" "$out/$t" | grep -vxE "@@(MENU_KEY|W|H)@@" | sort -u | tr "\n" " ")
                [[ -z "$left" ]] || echo "template $t: not filled in for scheme $s: $left"
                if [[ "$t" == *.lua ]] && command -v luac > /dev/null; then
                    luac -p "$out/$t" 2> /dev/null || echo "template $t: not valid Lua once filled in (scheme $s)"
                fi
                n=$((n + 1))
            done < <(cd "$WB_HOME/templates" && find . -type f | sed "s|^\./||" | sort)
        done
    done
    echo "COUNT $n"')
count=$(sed -n 's/^COUNT //p' <<< "$out"); out=$(grep -v '^COUNT ' <<< "$out")
if [[ -n "$out" ]]; then while IFS= read -r l; do fail "$l"; done <<< "$(sort -u <<< "$out")"
else pass "$(ls schemes | wc -l) schemes, ${count:-0} files rendered"; fi
command -v luac > /dev/null || note "luac isn't installed, so the Lua check was skipped (sudo pacman -S lua)"

# ---------------------------------------------------------------------------
echo
if (( FAILS )); then printf '%s%d problem(s).%s\n' "$red" "$FAILS" "$off"; exit 1; fi
printf '%sAll checks passed%s%s\n' "$grn" "$off" "$( (( NOTES )) && echo " ($NOTES note(s) above)")"
