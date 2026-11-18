#!/bin/sh
# Sets up rar2fs-dock mounts on a Linux machine (e.g. a Plex server).
#
#   sudo sh install.sh
#
# It asks for the server's address and login, lists the folders the server has, and
# lets you pick some of them by number, or all of them. Each is mounted under one
# place (/mnt/media/<folder> unless you choose another). Run it again any time to add
# more. It never edits /etc/fstab and never mounts over a folder that is in use.
#
# Without prompts (for scripts):
#   sudo sh install.sh --url https://192.168.1.10:8765 --user rar2fs --pass 'secret' \
#        --add tv=/mnt/media/tv --add films=/mnt/media/films
#   sudo sh install.sh --url ... --user ... --pass ... --all [--base /mnt/media]
#
# To start fresh: --reset removes every mount this script set up, then offers to
# unmount any other rclone mounts too. It asks first (--yes skips the questions), keeps
# the server address and login, and then carries on as usual - leave the folder
# question empty to stop there.
#   sudo sh install.sh --reset
set -e

CONF_DIR=/etc/rar2fs
UNIT=/etc/systemd/system/rar2fs@.service
here=$(cd "$(dirname "$0")" && pwd)

url=""; user=""; pass=""; adds=""; all=0; base=/mnt/media; reset=0; yes=0
while [ $# -gt 0 ]; do
  case "$1" in
    --url)  url=$2; shift 2 ;;
    --user) user=$2; shift 2 ;;
    --pass) pass=$2; shift 2 ;;
    --add)  adds="$adds
$2"; shift 2 ;;
    --all)  all=1; shift ;;
    --base) base=${2%/}; shift 2 ;;
    --reset) reset=1; shift ;;
    --yes)  yes=1; shift ;;
    -h|--help) sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1 (try --help)"; exit 1 ;;
  esac
done

say()  { printf '%s\n' "$*"; }
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
ask()  { printf '%s' "$1" >&2; read -r reply; printf '%s' "$reply"; }

[ "$(id -u)" = "0" ] || fail "run this with sudo"
[ -f "$here/rar2fs@.service" ] || fail "rar2fs@.service must be in the same folder as this script"
command -v systemctl >/dev/null || fail "this needs systemd (systemctl not found)"

# ---- rclone + FUSE ----
have_fuse=0; { command -v fusermount3 >/dev/null || command -v fusermount >/dev/null; } && have_fuse=1
if ! command -v rclone >/dev/null || [ "$have_fuse" = 0 ]; then
  if command -v apt-get >/dev/null; then
    say "Installing rclone and fuse3..."
    apt-get update -qq && apt-get install -y -qq rclone fuse3 >/dev/null
  else
    fail "install rclone and fuse3 with your package manager, then run this again"
  fi
fi

mkdir -p "$CONF_DIR/mounts"
cp "$here/rar2fs@.service" "$UNIT"
systemctl daemon-reload

# ---- --reset: remove the mounts, to start fresh ----
confirm() { [ "$yes" = 1 ] && return 0; case "$(ask "$1 [y/N] ")" in y|Y|yes) return 0 ;; esac; return 1; }
if [ "$reset" = 1 ]; then
  ours=$(for c in "$CONF_DIR"/mounts/*.conf; do [ -f "$c" ] && printf '%s\n' "$c"; done; true)
  if [ -n "$ours" ]; then
    say "The mounts this script set up:"
    printf '%s\n' "$ours" | while IFS= read -r c; do
      say "  $(sed -n 's/^MOUNTPOINT=//p' "$c")  <-  $(sed -n 's/^REMOTE=//p' "$c")"
    done
    if confirm "Stop and remove all of them?"; then
      printf '%s\n' "$ours" | while IFS= read -r c; do
        n=$(basename "$c" .conf); mp=$(sed -n 's/^MOUNTPOINT=//p' "$c")
        systemctl disable --now "rar2fs@$n" >/dev/null 2>&1 || true
        rm -f "$c"
        if findmnt -n "$mp" >/dev/null 2>&1; then
          # In use (a Plex scan?): detach it now; it goes once nothing has it open
          umount -l "$mp" 2>/dev/null || true
          say "  removed: $mp (it was in use, so it disappears once that finishes)"
        else
          rmdir "$mp" 2>/dev/null || true   # only if empty: never removes anything else
          say "  removed: $mp"
        fi
      done
    else
      say "  kept them."
    fi
  else
    say "This script has no mounts set up."
  fi

  # Other rclone mounts (set up by hand, another tool, an older setup...)
  others=$(findmnt -rn -t fuse.rclone -o TARGET 2>/dev/null | sed 's/\\x20/ /g') || true
  if [ -n "$others" ]; then
    say ""
    say "Other rclone mounts on this machine (not set up by this script):"
    printf '%s\n' "$others" | sed 's/^/  /'
    if confirm "Unmount these too?"; then
      printf '%s\n' "$others" | while IFS= read -r mp; do
        if fusermount3 -u "$mp" 2>/dev/null || fusermount -u "$mp" 2>/dev/null || umount "$mp" 2>/dev/null; then
          say "  unmounted: $mp"
        elif umount -l "$mp" 2>/dev/null; then
          say "  unmounted: $mp (it was in use, so it disappears once that finishes)"
        else
          say "  could not unmount $mp"
        fi
      done
      say "  Whatever mounted these (a systemd service, /etc/fstab, a script) may mount them"
      say "  again at the next restart. This script doesn't change those."
    fi
  fi
  say ""
fi

# ---- server address and login ----
if [ -f "$CONF_DIR/common.conf" ] && [ -z "$url" ]; then
  say "Using the server settings already in $CONF_DIR/common.conf"
else
  [ -n "$url" ]  || url=$(ask "Server address (e.g. https://192.168.1.10:8765): ")
  [ -n "$user" ] || user=$(ask "User name: ")
  if [ -z "$pass" ]; then
    printf 'Password: ' >&2; stty -echo 2>/dev/null || true; read -r pass; stty echo 2>/dev/null || true; printf '\n' >&2
  fi
  url=${url%/}
  ca_line=""
  case "$url" in
    https://*)
      hostport=${url#https://}; hostport=${hostport%%/*}
      case "$hostport" in *:*) ;; *) hostport="$hostport:443" ;; esac
      command -v openssl >/dev/null || fail "https needs openssl installed"
      openssl s_client -connect "$hostport" </dev/null 2>/dev/null | openssl x509 -outform PEM > "$CONF_DIR/cert.pem.new" \
        || fail "could not read the server's certificate from $hostport"
      say "The server's certificate fingerprint is:"
      say "  $(openssl x509 -in "$CONF_DIR/cert.pem.new" -noout -fingerprint -sha256 | sed 's/.*=//')"
      say "Compare it with the 'tls:' line in 'docker logs rar2fs' on the server."
      if [ -z "$adds" ] && [ "$all" = 0 ]; then
        case "$(ask "Trust this certificate? [y/N] ")" in y|Y|yes) ;; *) rm -f "$CONF_DIR/cert.pem.new"; fail "certificate not trusted - nothing changed" ;; esac
      fi
      mv "$CONF_DIR/cert.pem.new" "$CONF_DIR/cert.pem"
      ca_line="RCLONE_CA_CERT=$CONF_DIR/cert.pem"
      ;;
  esac
  umask 077
  {
    echo "RCLONE_WEBDAV_URL=$url"
    echo "RCLONE_WEBDAV_USER=$user"
    echo "RCLONE_WEBDAV_PASS=$(printf '%s' "$pass" | rclone obscure -)"
    [ -n "$ca_line" ] && echo "$ca_line"
  } > "$CONF_DIR/common.conf"
  chmod 600 "$CONF_DIR/common.conf"
fi

# rclone with the server settings loaded
server() { ( set -a; . "$CONF_DIR/common.conf"; set +a; rclone "$@" ); }

say "Connecting to the server..."
err=$(mktemp); trap 'rm -f "$err"' EXIT
folders=$(server lsf --dirs-only --contimeout 10s --timeout 30s --retries 1 :webdav: 2>"$err") \
  || fail "could not connect: $(tail -1 "$err")
Check the address, the login, and that port 8765 is allowed through the server's firewall."
if [ -n "$adds" ] || [ "$all" = 1 ]; then   # (asking, it lists them with numbers below)
  say "Folders on the server:"
  printf '%s\n' "$folders" | sed 's|/$||; s/^/  /'
fi

# ---- one mount ----
add_mount() {  # remote, mountpoint
  remote=${1%/}; mp=${2%/}
  [ -n "$remote" ] && [ -n "$mp" ] || { say "  skipped: need both a folder and a path"; return 1; }
  case "$mp" in /*) ;; *) say "  skipped: $mp is not an absolute path"; return 1 ;; esac
  name=$(printf '%s' "$remote" | tr '/ ' '--' | tr -cd 'A-Za-z0-9._-')

  # A folder inside one that is already mounted is already there, and a mount of its
  # own inside that (read-only) mount can't work. The other way round, a new mount
  # would hide one already inside it.
  up=$remote
  while case "$up" in */*) true ;; *) false ;; esac; do
    up=${up%/*}
    if c=$(mounted "$up"); then
      say "  skipped: $remote is already there, inside the $up mount:"
      say "    $(sed -n 's/^MOUNTPOINT=//p' "$c")/${remote#"$up"/}"
      return 1
    fi
  done
  for c in "$CONF_DIR"/mounts/*.conf; do
    [ -f "$c" ] || continue
    case "$(sed -n 's/^REMOTE=//p' "$c")" in
      "$remote"/*)
        say "  skipped: $(sed -n 's/^REMOTE=//p' "$c") is mounted on its own, and $remote would cover it."
        say "    To mount all of $remote instead, remove that one first:"
        say "    sudo systemctl disable --now rar2fs@$(basename "$c" .conf); sudo rm $c"
        return 1 ;;
    esac
  done

  server lsf --max-depth 1 --contimeout 10s --retries 1 ":webdav:$remote" >/dev/null 2>&1 \
    || { say "  skipped: the server has no folder '$remote'"; return 1; }

  if systemctl is-active --quiet "rar2fs@$name" 2>/dev/null; then
    systemctl stop "rar2fs@$name"
  elif findmnt -n "$mp" >/dev/null 2>&1; then
    say "  skipped: $mp already has something mounted on it:"
    say "    $(findmnt -n -o SOURCE,FSTYPE "$mp")"
    say "    Unmount it first (sudo umount $mp). If it is in /etc/fstab, put a # in front"
    say "    of its line so it doesn't come back at boot. Then run this again."
    return 1
  fi
  if [ -d "$mp" ] && [ -n "$(ls -A "$mp" 2>/dev/null)" ]; then
    say "  skipped: $mp is not empty. Choose an empty folder (or one that doesn't exist yet)."
    return 1
  fi

  printf 'REMOTE=%s\nMOUNTPOINT=%s\n' "$remote" "$mp" > "$CONF_DIR/mounts/$name.conf"
  systemctl enable --now "rar2fs@$name" >/dev/null 2>&1 || true
  if systemctl is-active --quiet "rar2fs@$name"; then
    say "  OK: $remote -> $mp   (service: rar2fs@$name)"
  else
    say "  FAILED to start rar2fs@$name - see: journalctl -u rar2fs@$name -e"
    return 1
  fi
}

# Prints the config file of the mount for a server folder, if there is one
mounted() {
  for c in "$CONF_DIR"/mounts/*.conf; do
    [ -f "$c" ] && [ "$(sed -n 's/^REMOTE=//p' "$c")" = "$1" ] && { printf '%s' "$c"; return 0; }
  done
  return 1
}

# ---- choose mounts ----
if [ -n "$adds" ]; then
  printf '%s\n' "$adds" | while IFS= read -r pair; do
    [ -n "$pair" ] || continue
    add_mount "${pair%%=*}" "${pair#*=}" || true
  done
elif [ "$all" = 1 ]; then
  printf '%s\n' "$folders" | sed 's|/$||' | while IFS= read -r f; do
    [ -n "$f" ] || continue
    if mounted "$f" >/dev/null; then say "  already mounted: $f"; else add_mount "$f" "${base%/}/$f" || true; fi
  done
else
  say ""
  say "Which folders should this machine mount?"
  i=0
  printf '%s\n' "$folders" | sed 's|/$||' | while IFS= read -r f; do
    [ -n "$f" ] || continue
    i=$((i + 1))
    if mounted "$f" >/dev/null; then say "  $i) $f   (already mounted at $(sed -n 's/^MOUNTPOINT=//p' "$(mounted "$f")"))"
    else say "  $i) $f"; fi
  done
  say ""
  say "Type their numbers (e.g. 1 3), a for all of them, or a folder's name for a"
  say "sub-folder (e.g. tv/tv-1). Leave it empty to change nothing."
  picks=$(ask "Folders: ")
  if [ -n "$picks" ]; then
    chosen=""
    case "$picks" in a|A|all) chosen=$(printf '%s\n' "$folders" | sed 's|/$||'); picks="" ;; esac
    set -f   # so a * typed in picks stays a *
    for p in $picks; do
      case "$p" in
        *[!0-9]*) chosen="$chosen
${p%/}" ;;
        *) f=$(printf '%s\n' "$folders" | sed 's|/$||' | sed -n "${p}p")
           if [ -n "$f" ]; then chosen="$chosen
$f"; else say "  no folder number $p - skipped"; fi ;;
      esac
    done
    set +f
    say ""
    say "Each folder is mounted in a folder of the same name under one place, e.g."
    say "$base/tv. Press Enter for $base, type another place, or c to choose a path"
    say "for each folder separately."
    where=$(ask "Mount them under [$base]: ")
    # sorted, so tv comes before tv/tv-1 and the second is then skipped as already there
    printf '%s\n' "$chosen" | sort -u | while IFS= read -r f; do
      [ -n "$f" ] || continue
      if mounted "$f" >/dev/null; then say "  already mounted: $f"; continue; fi
      case "$where" in
        c|C) mp=$(ask "  Mount $f at [$base/$f]: " </dev/tty); [ -n "$mp" ] || mp="$base/$f" ;;
        "")  mp="$base/$f" ;;
        *)   mp="${where%/}/$f" ;;
      esac
      add_mount "$f" "$mp" || true
    done
  fi
fi

say ""
say "Mounts now set up:"
found=0
for f in "$CONF_DIR"/mounts/*.conf; do
  [ -f "$f" ] || continue
  found=1; n=$(basename "$f" .conf)
  say "  $(sed -n 's/^MOUNTPOINT=//p' "$f")  <-  $(sed -n 's/^REMOTE=//p' "$f")   [$(systemctl is-active "rar2fs@$n" 2>/dev/null || true)]"
done
[ "$found" = 1 ] || say "  (none)"
say ""
say "For Plex: turn OFF Settings > Library > 'Empty trash automatically after every scan',"
say "then add these paths to your libraries and scan."
say ""
say "If something stops working later, run:  sudo sh doctor.sh"
