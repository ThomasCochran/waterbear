# lib/system.sh — Snapper, login style, firewall, update, snapshots.

# ---------------------------------------------------------------------------
# Snapper
# ---------------------------------------------------------------------------
snapper_setup() {
    if [[ "$(findmnt -no FSTYPE /)" != btrfs ]]; then
        warn "Your root filesystem isn't btrfs, so Snapper can't be used. Skipping."
        SNAPPER=no; SNAPPER_WEEKLY=no; return 0
    fi
    step "Snapper"
    pac snapper grub-btrfs inotify-tools pacman-contrib btrfs-assistant
    if [[ ! -f /etc/snapper/configs/root ]]; then
        # archinstall already made a /.snapshots subvolume, which makes create-config fail.
        local had_mount=false
        if mountpoint -q /.snapshots; then
            had_mount=true; sudo umount /.snapshots; sudo rmdir /.snapshots
        fi
        sudo snapper -c root create-config /
        if $had_mount; then
            sudo btrfs subvolume delete /.snapshots
            sudo mkdir /.snapshots; sudo mount /.snapshots; sudo chmod 750 /.snapshots
        fi
    fi
    sudo sed -i 's/^TIMELINE_CREATE=.*/TIMELINE_CREATE="no"/' /etc/snapper/configs/root
    sudo systemctl enable --now snapper-cleanup.timer
    # No snapshot on every pacman run (mask snap-pac's hooks in case it ever gets installed)
    sudo mkdir -p /etc/pacman.d/hooks
    local h; for h in 05-snap-pac-pre 10-snap-pac-removal zz-snap-pac-post; do
        sudo ln -sf /dev/null "/etc/pacman.d/hooks/$h.hook"
    done
    if [[ -d /boot/grub ]]; then
        sudo systemctl enable --now grub-btrfsd
        sudo grub-mkconfig -o /boot/grub/grub.cfg > /dev/null 2>&1 && info "Snapshots added to the GRUB menu."
    fi
    weekly_snapshot_set "$SNAPPER_WEEKLY"
    ok "Snapper ready."
}

# Weekly snapshot at login: root-owned script + service + a sudoers rule for that one command
weekly_snapshot_set() {  # yes|no
    if [[ "$1" == yes ]]; then
        sudo install -Dm755 -o root -g root "$WB_HOME/system/auto-snapshot.sh" /usr/local/bin/auto-snapshot.sh
        sudo install -Dm644 -o root -g root "$WB_HOME/system/weekly-snapshot.service" /etc/systemd/system/weekly-snapshot.service
        local tmp; tmp=$(mktemp)
        printf '%s ALL=(root) NOPASSWD: /usr/bin/systemctl start --no-block weekly-snapshot.service\n' "$(id -un)" > "$tmp"
        if sudo visudo -cf "$tmp" > /dev/null; then
            sudo install -m440 -o root -g root "$tmp" /etc/sudoers.d/weekly-snapshot
        else
            warn "sudoers rule failed validation; weekly snapshots won't start at login."
        fi
        rm -f "$tmp"
        sudo systemctl daemon-reload
        ln -sf "$WB_HOME/bin/waterbear-weekly-snapshot" "$WB_BIN/waterbear-weekly-snapshot"
        info "Weekly snapshot: on (checked at each login, keeps the newest 3, and trims the package cache)."
    else
        rm -f "$WB_BIN/waterbear-weekly-snapshot"
        sudo rm -f /etc/sudoers.d/weekly-snapshot
        info "Weekly snapshot: off."
    fi
}

snapper_off() {  # stops taking and cleaning up snapshots; the ones you have are kept
    sudo systemctl disable --now snapper-cleanup.timer grub-btrfsd.service > /dev/null 2>&1 || true
    weekly_snapshot_set no
    info "Snapper is off: no new snapshots, no cleanup. The ones you have are kept (list them: sudo snapper -c root list)."
}

snapshot_now() {  # snapshot_now DESCRIPTION
    [[ -f /etc/snapper/configs/root ]] || { warn "Snapper isn't set up."; return 1; }
    sudo snapper -c root create -d "$1" && ok "Snapshot '$1' created."
}

snapshots_menu() {
    [[ -f /etc/snapper/configs/root ]] || { warn "Snapper isn't set up. Turn it on in System → Snapper/yay."; ui_pause; return; }
    ui_title "Snapshots"
    sudo snapper -c root list
    echo
    local act
    act=$(ui_pick "Snapshots" back "Take a snapshot now::new" "Open the snapshot app (btrfs-assistant)::gui" "Back::back") || return
    case "$act" in
        new) local d; d=$(ui_input "Description" "manual-$(date +%F)") && snapshot_now "$d"; ui_pause ;;
        gui) (setsid btrfs-assistant > /dev/null 2>&1 &) ;;
    esac
    info "To roll back: reboot, pick a snapshot in the GRUB menu, then restore it with btrfs-assistant."
    info "Snapshots hold the system (packages, /etc), not your home folder: Waterbear's version and your configs stay as they are."
}

# ---------------------------------------------------------------------------
# Login: text login on tty1 (default), hyprlock as the login screen (one user), or the tuigreet greeter (any users)
# ---------------------------------------------------------------------------
other_login_screen() {  # the login screen that starts at boot, if it isn't greetd: sddm, gdm, lightdm… ("" = none)
    local t; t=$(readlink /etc/systemd/system/display-manager.service 2> /dev/null) || return 0
    t="${t##*/}"; t="${t%.service}"
    if [[ -n "$t" && "$t" != greetd ]]; then echo "$t"; fi
    return 0
}

login_label() {  # login_label [LOGIN]
    case "${1:-$LOGIN}" in
        screen)  echo "hyprlock login screen" ;;
        greeter) echo "tuigreet greeter (any user)" ;;
        *)       echo "text login on tty1" ;;
    esac
}

login_apply() {
    step "Login: $(login_label)"
    if [[ "$LOGIN" == screen || "$LOGIN" == greeter ]]; then
        local toml=greetd-config.toml what=hyprlock tmp
        if [[ "$LOGIN" == greeter ]]; then pac greetd greetd-tuigreet; toml=greetd-tuigreet.toml; what="the tuigreet greeter"; else pac greetd; fi
        tmp=$(mktemp)
        sed "s/@@LOGIN_USER@@/$(id -un)/" "$WB_HOME/system/$toml" > "$tmp"
        sudo install -Dm644 "$tmp" /etc/greetd/config.toml; rm -f "$tmp"
        if [[ "$LOGIN" == screen ]]; then
            info "This is an automatic login: the computer starts your session and locks it straight away."
            info "If hyprlock can't start, the session logs out to a text login instead of staying open."
        fi
        if grep -q 'start Hyprland on tty1' "$HOME/.bash_profile" 2>/dev/null; then
            sed -i '/^# .*start Hyprland on tty1$/,/^fi$/d' "$HOME/.bash_profile"
        fi
        # A login screen that's already there (SDDM on CachyOS, GDM, LightDM…) would keep starting at boot
        # instead of greetd: only one can be on. It's turned off, not removed, and stays up until you reboot.
        local dm; dm=$(other_login_screen)
        if [[ -n "$dm" ]]; then
            info "Your current login screen ($dm) gets turned off; $what takes its place."
            sudo systemctl disable "$dm.service" > /dev/null 2>&1 || warn "Couldn't turn off $dm."
            info "To get $dm back later: pick the text login in this menu, then: sudo systemctl enable $dm"
        fi
        sudo systemctl disable getty@tty1.service > /dev/null 2>&1 || true
        sudo systemctl enable greetd.service > /dev/null 2>&1 || true
        if systemctl is-enabled --quiet greetd.service 2> /dev/null; then
            info "Takes effect on the next boot."
        else
            warn "Couldn't turn on $what (greetd)${dm:+: $dm is still your login screen}."
            info "See why with: sudo systemctl enable greetd"
        fi
    else
        local dm; dm=$(other_login_screen)
        if [[ -n "$dm" ]]; then
            info "You have a login screen ($dm), and it stays: log in there and pick Hyprland."
            info "For the text login on tty1 instead: sudo systemctl disable $dm   (then reboot)"
        fi
        if systemctl is-enabled --quiet greetd.service 2>/dev/null; then
            sudo systemctl disable greetd.service
            sudo systemctl enable getty@tty1.service
        fi
        if ! grep -q 'start Hyprland on tty1' "$HOME/.bash_profile" 2>/dev/null; then
            cat >> "$HOME/.bash_profile" << 'PROFILE'

# Waterbear: start Hyprland on tty1
if [[ -z "$WAYLAND_DISPLAY" && "$(tty)" == /dev/tty1 ]]; then
    exec start-hyprland
fi
PROFILE
        else
            sed -i 's/^\(\s*\)exec Hyprland$/\1exec start-hyprland/' "$HOME/.bash_profile"
        fi
    fi
}

# ---------------------------------------------------------------------------
# Firewall (ufw): block incoming by default, open only what you tick
# ---------------------------------------------------------------------------
FW_OPTIONS=(
 "SSH (port 22) — connect to this computer remotely::ssh"
 "Steam Remote Play / in-home streaming::steam"
 "Dev servers on your network (3000 · 5173 · 8000 · 8080)::dev"
 "KDE Connect / GSConnect (phone integration)::kdeconnect"
)

# Waterbear's rules carry the comment "waterbear", so it can replace its own and leave yours alone.
fw_rule() { sudo ufw "$@" comment waterbear > /dev/null; }

fw_own_rules() {  # the rules Waterbear added, one per line, as ufw wrote them down (without "ufw" and the comment)
    sudo ufw show added 2> /dev/null | sed -nE "s/^ufw (.*) comment 'waterbear'\$/\1/p"
}

fw_apply() {
    step "Firewall"
    if [[ "$FIREWALL" != yes ]]; then
        if command -v ufw > /dev/null; then
            sudo ufw disable > /dev/null || true
            sudo systemctl disable --now ufw > /dev/null 2>&1 || true
        fi
        info "Firewall off: everything allowed."
        return 0
    fi
    pac ufw
    if [[ "$FW_TAGGED" != yes ]]; then
        # Rules from before 1.4.0 have no comment, so they can't be told apart from yours: start clean one last time
        info "One-time cleanup of the old firewall rules (from now on only Waterbear's own rules are replaced)."
        sudo ufw --force reset > /dev/null
        FW_TAGGED=yes
    else
        local rule
        while IFS= read -r rule; do
            [[ -n "$rule" ]] || continue
            # shellcheck disable=SC2086
            sudo ufw delete $rule > /dev/null || true
        done < <(fw_own_rules)
    fi
    sudo ufw default deny incoming > /dev/null
    sudo ufw default allow outgoing > /dev/null
    local p; for p in $FW_PORTS; do
        case "$p" in
            ssh)        pac openssh; sudo systemctl enable --now sshd > /dev/null 2>&1 || true
                        fw_rule limit 22/tcp; info "Open: SSH (22, with brute-force limiting)" ;;
            steam)      fw_rule allow 27031:27036/udp; fw_rule allow 27036:27037/tcp
                        info "Open: Steam Remote Play" ;;
            dev)        local port; for port in 3000 5173 8000 8080; do
                            fw_rule allow from 192.168.0.0/16 to any port "$port" proto tcp
                            fw_rule allow from 10.0.0.0/8 to any port "$port" proto tcp
                        done
                        info "Open on your local network only: 3000, 5173, 8000, 8080" ;;
            kdeconnect) fw_rule allow 1714:1764/udp; fw_rule allow 1714:1764/tcp
                        info "Open: KDE Connect" ;;
        esac
    done
    if has_app localsend; then
        fw_rule allow 53317/tcp; fw_rule allow 53317/udp
        info "Open: LocalSend (53317)"
    fi
    sudo ufw --force enable > /dev/null
    sudo systemctl enable ufw > /dev/null 2>&1 || true
    ok "Firewall on: incoming blocked except the ports above (and any rules you added yourself)."
}
fw_apply_quiet() { [[ "$FIREWALL" == yes ]] && command -v ufw > /dev/null && fw_apply > /dev/null; return 0; }

# ---------------------------------------------------------------------------
# Browser policies (system files, so they need sudo): Firefox dark mode, and with DuckDuckGo ticked
# (SEARCH=duckduckgo) Firefox / Chromium / Brave start on DuckDuckGo. Both live in one Firefox file,
# so this writes everything each time. Chromium/Brave get "recommended" policies: you can still change them.
# ---------------------------------------------------------------------------
DDG_URL="https://duckduckgo.com"
browser_policies_apply() {
    dark_vars
    local f=/etc/firefox/policies/policies.json key="layout.css.prefers-color-scheme.content-override" tmp fresh
    local ddg=false home=""; [[ "${SEARCH:-google}" == duckduckgo ]] && ddg=true
    $ddg && home=",
  \"Homepage\": { \"URL\": \"$DDG_URL\", \"StartPage\": \"homepage\", \"Locked\": false }"
    tmp=$(mktemp); fresh=$(mktemp)
    printf '%s\n' "{ \"policies\": {
  \"Preferences\": { \"$key\": { \"Value\": $T_FF, \"Status\": \"default\" } }$home
} }" > "$fresh"
    # Policies that are already there (yours, or your distro's) are kept: only Waterbear's own settings change.
    # The homepage is only taken away again if it's still the DuckDuckGo one Waterbear set.
    if [[ -s "$f" ]] && command -v jq > /dev/null &&
       jq --arg k "$key" --argjson v "$T_FF" --arg url "$DDG_URL" --argjson ddg "$ddg" '
           .policies.Preferences[$k] = { Value: $v, Status: "default" }
           | if $ddg then .policies.Homepage = { URL: $url, StartPage: "homepage", Locked: false }
             elif .policies.Homepage.URL? == $url then del(.policies.Homepage)
             else . end' "$f" > "$tmp" 2> /dev/null; then
        :
    else
        if [[ -s "$f" ]] && ! grep -q "$key" "$f"; then
            sudo cp "$f" "$f.bak"
            warn "Couldn't read $f, so it was replaced (your old one is kept as policies.json.bak)."
        fi
        cp "$fresh" "$tmp"
    fi
    sudo install -Dm644 "$tmp" "$f"
    rm -f "$tmp" "$fresh"
    local d
    for d in /etc/chromium/policies/recommended /etc/brave/policies/recommended; do
        if [[ "${SEARCH:-google}" == duckduckgo ]]; then
            sudo mkdir -p "$d"
            printf '%s\n' "{
  \"RestoreOnStartup\": 4,
  \"RestoreOnStartupURLs\": [\"$DDG_URL\"],
  \"HomepageLocation\": \"$DDG_URL\",
  \"HomepageIsNewTabPage\": false,
  \"DefaultSearchProviderEnabled\": true,
  \"DefaultSearchProviderName\": \"DuckDuckGo\",
  \"DefaultSearchProviderKeyword\": \"ddg\",
  \"DefaultSearchProviderSearchURL\": \"$DDG_URL/?q={searchTerms}\"
}" | sudo tee "$d/waterbear.json" > /dev/null
        else
            sudo rm -f "$d/waterbear.json"
        fi
    done
}

# ---------------------------------------------------------------------------
# Screensaver & lock timing
# ---------------------------------------------------------------------------
idle_preset() {  # idle_preset short|normal|long|never  -> sets IDLE_* (saver lock off suspend, minutes)
    case "$1" in
        short)  IDLE_SAVER=2; IDLE_LOCK=3;  IDLE_OFF=5;  IDLE_SUSPEND=15 ;;
        normal) IDLE_SAVER=4; IDLE_LOCK=5;  IDLE_OFF=7;  IDLE_SUSPEND=20 ;;
        long)   IDLE_SAVER=9; IDLE_LOCK=10; IDLE_OFF=15; IDLE_SUSPEND=30 ;;
        never)  IDLE_SAVER=0; IDLE_LOCK=0;  IDLE_OFF=0;  IDLE_SUSPEND=0 ;;
    esac
    IDLE_PRESET="$1"
}

# ---------------------------------------------------------------------------
# Update: snapshot → system update → newest Waterbear → re-apply configs
# Every step that fails is collected and shown in a red box at the very end (and as a
# desktop notification, and in ~/.cache/waterbear/last-update.log), so it can't scroll by unseen.
# ---------------------------------------------------------------------------
WB_UPDATE_LOG="${XDG_CACHE_HOME:-$HOME/.cache}/waterbear/last-update.log"

# Gets the newest Waterbear into $WB_HOME. On failure: prints why, sets WB_UPDATE_ERR, returns 1.
wb_self_update() {
    WB_UPDATE_ERR=""
    local out
    # Installed as a package (makepkg): the files belong to root and pacman, so they're updated the same way
    if [[ ! -w "$WB_HOME" ]]; then
        WB_UPDATE_ERR="Waterbear is installed as a package ($WB_HOME), so it's updated like one: with your AUR helper (yay -Syu), or in your clone:  git pull && makepkg -si"
        return 2
    fi
    if [[ -d "$WB_HOME/.git" ]]; then
        # Files edited (or added) by hand inside the install folder make `git pull` refuse to update
        local dirty; dirty=$(git -C "$WB_HOME" status --porcelain 2>&1) || true
        if [[ -n "$dirty" ]]; then
            warn "Waterbear's install folder has files that were changed by hand:"
            sed 's/^/      /' <<< "$dirty"
            info "Updating would overwrite them, so the update can't go ahead until they're set aside."
            if ui_confirm "Set these changes aside (git stash) and update?" y; then
                if ! out=$(git -C "$WB_HOME" stash push --include-untracked -m "set aside by waterbear update $(date '+%F %T')" 2>&1); then
                    sed 's/^/      /' <<< "$out"
                    WB_UPDATE_ERR="Waterbear wasn't updated: couldn't set aside the hand-made changes in $WB_HOME (git's message is above)."
                    return 1
                fi
                ok "Changes set aside. To get them back: git -C $WB_HOME stash pop"
            else
                WB_UPDATE_ERR="Waterbear wasn't updated: $WB_HOME has hand-made changes (listed above). Run 'waterbear update' again and say yes to setting them aside, or undo them with: git -C $WB_HOME checkout -- ."
                return 1
            fi
        fi
        if ! out=$(git -C "$WB_HOME" pull --ff-only 2>&1); then
            sed 's/^/      /' <<< "$out"
            if grep -qiE "could not resolve|unable to access|timed out|network" <<< "$out"; then
                WB_UPDATE_ERR="Waterbear wasn't updated: couldn't reach GitHub. Check your internet connection, then run 'waterbear update' again."
            elif grep -qiE "not possible to fast-forward|diverg" <<< "$out"; then
                WB_UPDATE_ERR="Waterbear wasn't updated: $WB_HOME has its own commits that aren't on GitHub (git -C $WB_HOME log). Move them to your dev copy, then: git -C $WB_HOME reset --hard origin/main"
            else
                WB_UPDATE_ERR="Waterbear wasn't updated: 'git pull' failed in $WB_HOME (git's message is above)."
            fi
            return 1
        fi
    else
        local tmp; tmp=$(mktemp -d)
        if ! out=$(git clone --depth 1 "$WB_REPO_URL" "$tmp/wb" 2>&1) || [[ ! -x "$tmp/wb/waterbear" ]]; then
            sed 's/^/      /' <<< "$out"
            rm -rf "$tmp"
            WB_UPDATE_ERR="Waterbear wasn't updated: couldn't download it from $WB_REPO_URL (message above). Kept the current version."
            return 1
        fi
        rm -rf "$WB_HOME.old"
        if ! { mv "$WB_HOME" "$WB_HOME.old" && mv "$tmp/wb" "$WB_HOME"; }; then
            [[ -d "$WB_HOME" ]] || mv "$WB_HOME.old" "$WB_HOME"
            rm -rf "$tmp"
            WB_UPDATE_ERR="Waterbear wasn't updated: couldn't replace the files in $WB_HOME. Kept the current version."
            return 1
        fi
        rm -rf "$WB_HOME.old" "$tmp"
    fi
    return 0
}

# Shows what went wrong: red box in the terminal, desktop notification, log file
update_report_failure() {
    local p
    mkdir -p "$(dirname "$WB_UPDATE_LOG")"
    {
        echo "waterbear update — $(date '+%F %T') — FAILED"
        for p in "$@"; do echo "  - $p"; done
    } > "$WB_UPDATE_LOG"
    echo
    if command -v gum > /dev/null; then
        gum style --border double --border-foreground 9 --foreground 9 --padding "0 2" --margin "0 1" --width 78 \
            "UPDATE FAILED" "" "${@/#/• }" "" "This message is saved in: $WB_UPDATE_LOG"
    else
        printf '%s xx UPDATE FAILED%s\n' "$c_red" "$c_off" >&2
        for p in "$@"; do printf '%s xx%s %s\n' "$c_red" "$c_off" "$p" >&2; done
        printf '    This message is saved in: %s\n' "$WB_UPDATE_LOG" >&2
    fi
    if [[ -n "${WAYLAND_DISPLAY:-}" ]] && command -v notify-send > /dev/null; then
        notify-send -u critical -a Waterbear "Waterbear update failed" "$1 (details: $WB_UPDATE_LOG)" 2> /dev/null || true
    fi
}

waterbear_update() {
    need_sudo
    local problems=()
    if [[ -f /etc/snapper/configs/root ]]; then
        snapshot_now "before-update-$(date +%F)" || problems+=("Couldn't take the before-update snapshot (snapper's message is above).")
    fi
    step "Updating the system"
    sudo pacman -Syu --noconfirm || problems+=("The system update (pacman -Syu) failed. Scroll up for pacman's error.")
    if command -v yay > /dev/null; then
        step "Updating AUR apps"
        yay -Sua --noconfirm || problems+=("Some AUR updates (yay -Sua) failed. Scroll up for yay's error.")
    fi

    step "Updating Waterbear (you have $WB_VERSION)"
    local new="$WB_VERSION" rc=0
    wb_self_update || rc=$?
    if (( rc == 0 )); then
        new="$(cat "$WB_HOME/VERSION" 2> /dev/null || echo unknown)"
        if [[ "$new" == "$WB_VERSION" ]]; then ok "Waterbear is up to date ($new)."
        else ok "Waterbear updated: $WB_VERSION → $new"; fi
    elif (( rc == 2 )); then
        info "$WB_UPDATE_ERR"   # a package install: not a failure, just updated another way
    else
        problems+=("$WB_UPDATE_ERR")
    fi

    step "Refreshing configs"
    # Run the (possibly new) Waterbear to re-apply configs with the latest templates
    "$WB_HOME/waterbear" apply || problems+=("Refreshing configs ('waterbear apply') failed. Scroll up for the error.")

    if (( ${#problems[@]} )); then
        update_report_failure "${problems[@]}"
        update_restart_notice
        return 1
    fi
    mkdir -p "$(dirname "$WB_UPDATE_LOG")"
    echo "waterbear update — $(date "+%F %T") — OK (version $new)" > "$WB_UPDATE_LOG"
    ok "System and Waterbear updated."
    update_restart_notice
}

# Kernel or graphics driver updated: say so (a half-updated desktop can look broken until the restart),
# and say how to get back if the new ones don't work on this computer.
update_restart_notice() {
    local why; why=$(restart_needed)
    [[ -n "$why" ]] || return 0
    echo "  restart needed: ${why//$'\n'/; }" >> "$WB_UPDATE_LOG"
    echo
    warn "Restart your computer to finish the update:"
    sed 's/^/      /' <<< "$why"
    info "Until then, newly opened windows may look wrong or stay black."
    if [[ -f /etc/snapper/configs/root ]]; then
        info "If the desktop doesn't come up after the restart: pick the snapshot 'before-update-$(date +%F)' in the"
        info "boot menu, then restore it with btrfs-assistant (booting it alone doesn't undo the update)."
    fi
    if [[ -n "${WAYLAND_DISPLAY:-}" ]]; then wb_notify normal "Restart to finish the update" "${why//$'\n'/; }"; fi
    return 0
}

# ---------------------------------------------------------------------------
# Update Waterbear only: checks GitHub for a newer version and installs it if there is one.
# No system packages, so no password needed.
# ---------------------------------------------------------------------------
version_newer() {  # version_newer A B — true if version A is newer than B
    [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$1" ]]
}

wb_notify() {  # wb_notify URGENCY TITLE BODY [notify-send args...]
    local u="$1" t="$2" b="$3"; shift 3
    command -v notify-send > /dev/null || return 0
    notify-send -u "$u" -a Waterbear "$@" "$t" "$b" 2> /dev/null || true
}

remote_version() {  # the VERSION on GitHub, or "" if it can't be reached
    local v
    # ?t=… skips GitHub's 5-minute cache, so a release you just pushed is seen right away
    v=$(curl -fsSL --max-time 10 -H 'Cache-Control: no-cache' "$WB_RAW_URL/VERSION?t=$(date +%s)" 2> /dev/null | tr -d '[:space:]') || v=""
    [[ "$v" =~ ^[0-9]+(\.[0-9]+)*$ ]] && echo "$v"
    return 0
}

waterbear_update_self() {
    step "Checking for a newer Waterbear (you have $WB_VERSION)"
    local remote; remote=$(remote_version)
    if [[ -z "$remote" ]]; then
        update_report_failure "Couldn't reach GitHub to check for a newer Waterbear. Check your internet connection, then try again."
        return 1
    fi
    if ! version_newer "$remote" "$WB_VERSION"; then
        ok "Waterbear is up to date ($WB_VERSION)."
        return 0
    fi
    info "Waterbear $remote is available."
    local rc=0
    wb_self_update || rc=$?
    if (( rc == 2 )); then info "$WB_UPDATE_ERR"; return 0; fi   # a package install: updated another way
    if (( rc != 0 )); then update_report_failure "$WB_UPDATE_ERR"; return 1; fi

    step "Refreshing configs"
    if ! "$WB_HOME/waterbear" apply; then
        update_report_failure "Downloaded Waterbear $remote, but refreshing configs ('waterbear apply') failed. Scroll up for the error."
        return 1
    fi
    mkdir -p "$(dirname "$WB_UPDATE_LOG")"
    echo "waterbear update (Waterbear only) — $(date '+%F %T') — OK ($WB_VERSION → $remote)" > "$WB_UPDATE_LOG"
    ok "Waterbear updated: $WB_VERSION → $remote"
}

# ---------- Network (Wi-Fi) ----------
# The same steps as the bar's Wi-Fi picker (bin/waterbear-wifi), in the arrow-key menu.
WIFI_BIN="$WB_HOME/bin/waterbear-wifi"

lbl_net() {
    local c; c=$("$WIFI_BIN" current 2> /dev/null)
    echo "Network      $([[ -n "$c" ]] && echo "Wi-Fi: $c" || echo "not on Wi-Fi") · pick a network"
}

wifi_password() {  # wifi_password SSID -> prints what you typed; fails on esc
    gum input --password --header "Password for $1  (enter = ok, esc = back)"
}

wifi_join() {  # wifi_join SSID SECURITY
    local ssid="$1" sec="$2" pw="" out
    if [[ "$sec" == *802.1X* ]]; then
        warn "$ssid needs a username and certificate (WPA Enterprise / 802.1X)."
        info "For eduroam use: waterbear-eduroam. For anything else, NetworkManager's own screen does it."
        ui_confirm "Open that now (nmtui)?" y && nmtui-connect "$ssid"
        return 0
    fi
    if [[ "$sec" != "--" ]] && ! "$WIFI_BIN" known "$ssid"; then
        pw=$(wifi_password "$ssid") || return 0
    fi
    while true; do
        info "Connecting to $ssid…"
        if out=$(WIFI_PASSWORD="$pw" "$WIFI_BIN" connect "$ssid"); then
            ok "Connected to $ssid."; ui_pause; return 0
        fi
        warn "Couldn't connect to $ssid: ${out##*$'\n'}"
        [[ "$sec" == "--" ]] && { ui_pause; return 1; }
        ui_confirm "Try again with a password?" y || return 1
        pw=$(wifi_password "$ssid") || return 1
    done
}

wifi_menu() {
    local err
    if ! err=$("$WIFI_BIN" check); then warn "$err"; ui_pause; return 0; fi
    local scan=auto c
    while true; do
        ui_title "Network"
        if [[ "$("$WIFI_BIN" radio)" != on ]]; then
            c=$(ui_pick "Wi-Fi is off" on "Turn Wi-Fi on::on") || return 0
            "$WIFI_BIN" on && ok "Wi-Fi is on. Looking for networks…"; sleep 3; scan=yes; continue
        fi
        info "Looking for networks…"
        local cur items=() nets=() secs=() use sig sec ssid i=0 lbl
        cur=$("$WIFI_BIN" current)
        [[ -n "$cur" ]] && items+=("Disconnect from $cur::disconnect")
        items+=("-- Networks nearby (signal · locked = needs a password)")
        while IFS=$'\t' read -r use sig sec ssid; do
            printf -v lbl '%-32s %3s%%  %s' "$ssid" "$sig" "$([[ "$sec" == "--" ]] && echo open || echo locked)"
            [[ "$use" == "*" ]] && lbl+="  ✓ connected"
            items+=("$lbl::n$i"); nets+=("$ssid"); secs+=("$sec"); i=$((i + 1))
        done < <("$WIFI_BIN" list "$scan")
        (( i == 0 )) && items+=("-- (none found: try Scan again)")
        items+=("-- " "Hidden network (type its name)::hidden" "Scan again::rescan" "Turn Wi-Fi off::off")
        scan=auto
        c=$(ui_pick "Wi-Fi" "$([[ $i -gt 0 ]] && echo n0 || echo rescan)" "${items[@]}") || return 0
        case "$c" in
            disconnect) "$WIFI_BIN" disconnect > /dev/null 2>&1 && ok "Disconnected from $cur." || warn "Couldn't disconnect."; ui_pause ;;
            off)        "$WIFI_BIN" off && ok "Wi-Fi is off."; ui_pause ;;
            rescan)     scan=yes ;;
            hidden)     ssid=$(ui_input "Network name" "") || continue
                        [[ -n "$ssid" ]] || continue
                        local pw; pw=$(gum input --password --header "Password for $ssid  (empty = none, esc = back)") || continue
                        info "Connecting to $ssid…"
                        if WIFI_PASSWORD="$pw" "$WIFI_BIN" connect "$ssid" > /dev/null; then ok "Connected to $ssid."
                        else warn "Couldn't connect to $ssid."; fi
                        ui_pause ;;
            n*)         i="${c#n}"
                        if [[ "${nets[$i]}" == "$cur" ]]; then ok "You're already on ${nets[$i]}."; ui_pause
                        else wifi_join "${nets[$i]}" "${secs[$i]}"; fi ;;
        esac
    done
}
