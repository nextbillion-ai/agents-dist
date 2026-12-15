#!/bin/bash
# Installs or upgrades agents-gateway on macOS (Apple silicon), the same
# setup as the NixOS module: the daemon runs as its own hidden service
# account, which alone can read the GitHub App's private key, and the agents'
# account gets git and gh wrappers first on its PATH.
#
# Run as an admin, from any directory:
#
#   curl -fsSL https://raw.githubusercontent.com/nextbillion-ai/agents-dist/main/agents-gateway/install-macos.sh | sudo bash
#
# It installs the latest release on nextbillion-ai/agents-dist (checking its
# hash). To update later: `sudo agents-gateway update`, which reruns this
# script. Settings are the variables below (a rerun keeps the installed
# daemon's); override one with e.g.
# `sudo AGENT_USER=other bash install-macos.sh` (or `sudo AGENT_USER=other
# agents-gateway update`).
set -euo pipefail
# sudo keeps a stricter umask of the admin's (e.g. 077), which would make
# the directories created below unreadable to the service and the agents.
umask 022

LABEL=ai.nextbillion.agents-gateway
PLIST=/Library/LaunchDaemons/$LABEL.plist
# prev FLAG: the value the installed daemon has for FLAG, so a rerun (and
# `agents-gateway update`) keeps what an earlier run was told.
prev() {
  [ -f "$PLIST" ] || return 0
  local i=0 a
  while a=$(/usr/libexec/PlistBuddy -c "Print :ProgramArguments:$i" "$PLIST" 2>/dev/null); do
    if [ "$a" = "$1" ]; then
      /usr/libexec/PlistBuddy -c "Print :ProgramArguments:$((i + 1))" "$PLIST" 2>/dev/null || true
      return 0
    fi
    i=$((i + 1))
  done
}

# The installed daemon runs as _$SERVICE.
if [ -z "${SERVICE:-}" ] && [ -f "$PLIST" ]; then
  SERVICE=$(/usr/libexec/PlistBuddy -c "Print :UserName" "$PLIST" 2>/dev/null || true)
  SERVICE=${SERVICE#_}
fi
SERVICE=${SERVICE:-nextbillion-agents-gateway}  # account _$SERVICE
# Unless given, the installed daemon's value, else the default.
AGENT_USER=${AGENT_USER:-$(prev --allow-user)}
AGENT_USER=${AGENT_USER:-raft-nextbillion}     # the account the agents run as
APP_ID=${APP_ID:-$(prev --app-id)}
APP_ID=${APP_ID:-Iv23licEAOVVKGAYwdKm}         # client ID of the GitHub App nb-agents-gateway
INSTALLATION=${INSTALLATION:-$(prev --installation)}
INSTALLATION=${INSTALLATION:-nextbillion-ai}
COMMIT_EMAIL=${COMMIT_EMAIL:-$(prev --commit-email)}
COMMIT_EMAIL=${COMMIT_EMAIL:-agents@nextbillion.ai}
DIST=${DIST:-https://raw.githubusercontent.com/nextbillion-ai/agents-dist/main/agents-gateway}

ACCOUNT=_$SERVICE
PREFIX=/usr/local/$SERVICE                 # bin/agents-gateway, libexec/{git,gh}: root-owned
STATE=/usr/local/var/lib/$SERVICE          # 0700, the account's: github-app-private-key.pem
RUN=/usr/local/var/run/$SERVICE            # 0755, the account's: gateway.sock
LOG=/usr/local/var/log/$SERVICE.log
KEY=$STATE/github-app-private-key.pem
SOCKET=$RUN/gateway.sock

say() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "run as root (sudo)"
[ "$(uname -s)/$(uname -m)" = Darwin/arm64 ] || die "this installer is for macOS on Apple silicon"
id "$AGENT_USER" >/dev/null 2>&1 || die "no account $AGENT_USER"
AGENT_HOME=$(dscl . -read "/Users/$AGENT_USER" NFSHomeDirectory | awk '{print $2}')

# The real programs the wrappers run.
REAL_GIT=/usr/bin/git
REAL_GH=""
for p in /opt/homebrew/bin/gh /usr/local/bin/gh; do
  if [ -x "$p" ]; then REAL_GH=$p; break; fi
done
[ -n "$REAL_GH" ] || die "gh not found (brew install gh)"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

say "Latest release"
curl -fsSL "$DIST/release.json" -o "$tmp/release.json"
field() { /usr/bin/plutil -extract "$1" raw -o - "$tmp/release.json"; }
version=$(field version)
url=$(field darwin_arm64.url)
want=$(field darwin_arm64.hash)
say "agents-gateway $version"

curl -fsSL "$url" -o "$tmp/agents-gateway"
got="sha256-$(openssl dgst -sha256 -binary "$tmp/agents-gateway" | base64)"
[ "$got" = "$want" ] || die "hash mismatch: got $got, release.json says $want"
chmod 755 "$tmp/agents-gateway"
"$tmp/agents-gateway" version >/dev/null || die "the downloaded binary does not run"

if ! id "$ACCOUNT" >/dev/null 2>&1; then
  # A hidden service account, like the system's _www: no login, no home,
  # not shown in System Settings. Take a free ID below 500.
  uid=400
  while dscl . -search /Users UniqueID "$uid" | grep -q . || dscl . -search /Groups PrimaryGroupID "$uid" | grep -q .; do
    uid=$((uid + 1))
  done
  [ "$uid" -lt 500 ] || die "no free ID below 500"
  say "Creating the service account $ACCOUNT ($uid)"
  dscl . -create "/Groups/$ACCOUNT"
  dscl . -create "/Groups/$ACCOUNT" PrimaryGroupID "$uid"
  dscl . -create "/Groups/$ACCOUNT" RealName "agents-gateway"
  dscl . -create "/Groups/$ACCOUNT" Password '*'
  dscl . -create "/Users/$ACCOUNT"
  dscl . -create "/Users/$ACCOUNT" UniqueID "$uid"
  dscl . -create "/Users/$ACCOUNT" PrimaryGroupID "$uid"
  dscl . -create "/Users/$ACCOUNT" RealName "agents-gateway"
  dscl . -create "/Users/$ACCOUNT" NFSHomeDirectory /var/empty
  dscl . -create "/Users/$ACCOUNT" UserShell /usr/bin/false
  dscl . -create "/Users/$ACCOUNT" Password '*'
  dscl . -create "/Users/$ACCOUNT" IsHidden 1
fi

say "Installing to $PREFIX"
install -d -m 755 -o root -g wheel "$PREFIX" "$PREFIX/bin" "$PREFIX/libexec" /usr/local/var /usr/local/var/lib /usr/local/var/run /usr/local/var/log
# Also when an earlier run (or another installer) made them with a stricter mode.
chmod 755 /usr/local/var /usr/local/var/lib /usr/local/var/run /usr/local/var/log
install -m 755 -o root -g wheel "$tmp/agents-gateway" "$PREFIX/bin/agents-gateway"
# On every account's PATH (/etc/paths), for `sudo agents-gateway update`.
# mkdir, not install -d: that resets the mode of an existing directory.
mkdir -p /usr/local/bin
ln -sfn "$PREFIX/bin/agents-gateway" /usr/local/bin/agents-gateway
install -d -m 700 -o "$ACCOUNT" -g "$ACCOUNT" "$STATE"
install -d -m 755 -o "$ACCOUNT" -g "$ACCOUNT" "$RUN"
touch "$LOG" && chown "$ACCOUNT:$ACCOUNT" "$LOG" && chmod 644 "$LOG"

# git and gh run the gateway under those names (it dispatches on argv[0]),
# telling it the daemon's socket (unless set, as the end-to-end tests do)
# and the real programs.
for name in git gh; do
  cat >"$tmp/$name" <<WRAPPER
#!/bin/bash
export AGENTS_GATEWAY_SOCKET=\${AGENTS_GATEWAY_SOCKET:-$SOCKET}
export AGENTS_GATEWAY_REAL_GIT=$REAL_GIT
export AGENTS_GATEWAY_REAL_GH=$REAL_GH
exec -a $name $PREFIX/bin/agents-gateway "\$@"
WRAPPER
  install -m 755 -o root -g wheel "$tmp/$name" "$PREFIX/libexec/$name"
done

# Both files: login shells (zsh -lc, as agents run commands) read ~/.zprofile
# after /etc/zprofile, whose path_helper moves /usr/bin and /opt/homebrew/bin
# first, and never read ~/.zshrc; interactive shells read ~/.zshrc last.
say "Putting the wrappers first on $AGENT_USER's PATH ($AGENT_HOME/.zprofile, .zshrc)"
begin="# >>> $SERVICE >>>"
end="# <<< $SERVICE <<<"
for rc in "$AGENT_HOME/.zprofile" "$AGENT_HOME/.zshrc"; do
  touch "$rc"
  # Last in the file, so nothing after it puts another git first.
  sed -i '' "/^$begin\$/,/^$end\$/d" "$rc"
  # The block starts on a line of its own even if the file doesn't end in one.
  [ -z "$(tail -c 1 "$rc")" ] || echo >>"$rc"
  cat >>"$rc" <<BLOCK
$begin
# git and gh through agents-gateway (GitHub App tokens, per-agent attribution).
# Written by its macOS installer; restart raft-computer after changing.
export PATH="$PREFIX/libexec:\$PATH"
$end
BLOCK
  chown "$AGENT_USER" "$rc"
done

say "launchd daemon $LABEL"
cat >"$tmp/plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>UserName</key><string>$ACCOUNT</string>
  <key>GroupName</key><string>$ACCOUNT</string>
  <key>ProgramArguments</key>
  <array>
    <string>$PREFIX/bin/agents-gateway</string>
    <string>serve</string>
    <string>--socket</string><string>$SOCKET</string>
    <string>--app-id</string><string>$APP_ID</string>
    <string>--installation</string><string>$INSTALLATION</string>
    <string>--private-key-file</string><string>$KEY</string>
    <string>--commit-email</string><string>$COMMIT_EMAIL</string>
    <string>--allow-user</string><string>$AGENT_USER</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>Umask</key><integer>63</integer>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
PLIST
plutil -lint "$tmp/plist" >/dev/null
install -m 644 -o root -g wheel "$tmp/plist" "$PLIST"

launchctl bootout "system/$LABEL" 2>/dev/null || true
# bootout returns before the old job is gone; bootstrapping it meanwhile
# fails with "Bootstrap failed: 5: Input/output error" (the first upgrade
# on macmini-singapore, 2026-11-19).
for _ in $(seq 1 20); do
  launchctl print "system/$LABEL" >/dev/null 2>&1 || break
  sleep 0.5
done
! launchctl print "system/$LABEL" >/dev/null 2>&1 ||
  die "the old daemon is still loaded; rerun the installer in a moment"
if [ ! -s "$KEY" ]; then
  cat <<NEXT

Installed agents-gateway $version, not started: the private key is missing.
Generate a new private key in the settings of the GitHub App nb-agents-gateway
(one per host), then:

  sudo install -m 600 -o $ACCOUNT -g $ACCOUNT ~/Downloads/<the downloaded>.pem $KEY
  sudo launchctl bootstrap system $PLIST

NEXT
  exit 0
fi
launchctl bootstrap system "$PLIST"
sleep 2
if launchctl print "system/$LABEL" | grep -q 'state = running'; then
  say "Running agents-gateway $version. Log: $LOG"
else
  tail -n 20 "$LOG" >&2 || true
  die "the daemon is not running; see $LOG"
fi
cat <<NEXT

As $AGENT_USER, open a new terminal (so the new PATH applies) and restart
raft-computer; then \`command -v git\` shows $PREFIX/libexec/git.
NEXT
