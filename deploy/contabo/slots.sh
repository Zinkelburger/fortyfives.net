#!/usr/bin/env bash
# Blue/green switching, run in the compose project directory on the host
# (/home/fortyfives; release.sh sends this script over ssh). The local test
# (deploy/contabo/test/run.sh) runs it against a copy of the project.
#
#   slots.sh state               live and draining slot, image and games of each
#   slots.sh live                "<live slot> <its image>"
#   slots.sh start IMAGE         run IMAGE in the idle slot; wait until it answers
#                                and nginx reaches it. Refuses if the idle slot
#                                already runs another image (someone else's deploy)
#   slots.sh probe SLOT [PATH..] GET each path through nginx with X-FF-Slot: SLOT,
#                                one line per path, "FAIL" in front of a bad one
#   slots.sh switch [IMAGE]      nginx sends new visitors to the other running slot;
#                                the old one drains (its games go on, its other
#                                pages reload onto the new slot). With IMAGE, only
#                                if the other slot runs that image
#   slots.sh wait MINUTES        until the draining slot has no games (exit 3 if not)
#   slots.sh retire [--force]    stop the draining slot (or an idle running one);
#                                a draining slot must answer that it has no games,
#                                unless --force
#   slots.sh take-compose FILE   install FILE as docker-compose.yml, keeping the
#                                current images and scales of the slots and db_backup
#   slots.sh rpc SLOT EXPR       run Elixir in a slot
#
# The live slot is the default in nginx/slot/live.conf; a slot is idle when
# it is not running (scale 0). Environment: COMPOSE (default "docker compose").
#
# Commands that change anything take .slots.lock first, so two deploys (two
# terminals, an agent and a person) cannot interleave their steps on the host;
# the second one waits up to 10 minutes, then gives up without changing anything.
set -euo pipefail

COMPOSE=${COMPOSE:-docker compose}
file=docker-compose.yml
map=nginx/slot/live.conf

die() { echo "slots.sh: $*" >&2; exit 1; }
compose() { $COMPOSE "$@" </dev/null; }
other() { if [ "$1" = blue ]; then echo green; else echo blue; fi; }

# --- state -----------------------------------------------------------------

header() { sed -n 's/^# live=\([a-z]*\) draining=\([a-z-]*\)$/\1 \2/p' "$map"; }
live() { local h; h=$(header); [ -n "$h" ] || die "$map has no '# live=... draining=...' line"; echo "${h% *}"; }
draining() { local h; h=$(header); h=${h#* }; [ "$h" = - ] || echo "$h"; }

get_key() { # <service> <key>: the value in docker-compose.yml
  awk -v svc="  $1:" -v key="    $2:" '
    /^  [^ #][^:]*:/ { in_svc = ($0 == svc) }
    in_svc && index($0, key) == 1 { sub(/^ *[^:]*: */, ""); print; exit }' "${3:-$file}"
}

set_key() { # <service> <key> <value> [file]: rewrites one line in place
  local f=${4:-$file}
  awk -v svc="  $1:" -v key="    $2:" -v val="$3" '
    /^  [^ #][^:]*:/ { in_svc = ($0 == svc) }
    in_svc && index($0, key) == 1 { print key " " val; found = 1; next }
    { print }
    END { if (!found) exit 1 }' "$f" > "$f.tmp" || { rm -f "$f.tmp"; die "no '$2:' line under $1 in $f"; }
  cat "$f.tmp" > "$f"
  rm -f "$f.tmp"
}

running() { [ -n "$(compose ps -q --status running "web-$1" 2>/dev/null)" ]; }

running_image() { # <slot>: the image the slot's container was created from
  local id
  id=$(compose ps -q "web-$1" 2>/dev/null | head -1)
  [ -n "$id" ] || return 0
  docker inspect --format '{{.Config.Image}}' "$id" 2>/dev/null || podman inspect --format '{{.Config.Image}}' "$id" 2>/dev/null || true
}

lock() {
  exec 8> .slots.lock
  flock -w 600 8 || die "another slots.sh command has held .slots.lock for 10 minutes; nothing was changed"
}

rpc() { compose exec -T "web-$1" bin/website_45s_v3 rpc "$2"; }

answers() { [ "$(compose exec -T "web-$1" wget -qO- http://127.0.0.1:4000/healthz 2>/dev/null)" = ok ]; }

# X-FF-Slot is followed only on requests from 127.0.0.1 (site.conf), so
# these run curl inside the nginx container.
through_nginx() { # <slot>: nginx reaches that slot's container (X-FF-Slot picks it)
  compose exec -T nginx curl -sk -o /dev/null -D - --max-time 5 \
    --resolve fortyfives.net:443:127.0.0.1 -H "X-FF-Slot: $1" https://fortyfives.net/healthz 2>/dev/null |
    tr -d '\r' | grep -qix "x-ff-slot: $1"
}

cmd_probe() { # <slot> [path...]: release.sh's checks of a slot before it goes live
  local slot=${1:?slot} p raw code got body bad=0
  shift
  [ $# -gt 0 ] || set -- /healthz /healthz/auth / /play /analysis
  for p in "$@"; do
    raw=$(compose exec -T nginx curl -sk -i --max-time 10 --resolve fortyfives.net:443:127.0.0.1 \
      -H "X-FF-Slot: $slot" "https://fortyfives.net$p" 2>/dev/null | tr -d '\r' || true)
    code=$(sed -n '1s/^HTTP\/[0-9.]* \([0-9]*\).*/\1/p' <<<"$raw")
    got=$(sed '/^$/q' <<<"$raw" | awk 'tolower($1) == "x-ff-slot:" {print $2}')
    # No `| head`: it stops reading after 300 bytes, sed dies of the closed
    # pipe on a longer page, and pipefail ends the script without a word.
    body=$(sed '1,/^$/d' <<<"$raw")
    body=${body:0:300}
    if [ "$code" != 200 ] || [ "$got" != "$slot" ] ||
      { [ "$p" = /healthz ] && [ "$body" != ok ]; } ||
      { [ "$p" = /healthz/auth ] && ! grep -q '"status":"ok"' <<<"$body"; }; then
      echo "FAIL $p ${code:-no answer} from ${got:-no slot}${body:+: ${body:0:120}}"; bad=1
    else
      echo "$p 200 from $slot"
    fi
  done
  return $bad
}

slot_status() { # "<games> <queued> <live|draining>", empty if the slot does not answer
  local s
  s=$(rpc "$1" 'IO.write(Website45sV3.Slot.status())' 2>/dev/null) || return 0
  [[ $s =~ ^[0-9]+\ [0-9]+\ (live|draining)$ ]] && echo "$s"
}

write_map() { # <live> [draining]: rewrites live.conf and reloads nginx
  local before
  before=$(cat "$map")
  {
    echo "# Written by deploy/contabo/slots.sh. A browser that a draining slot"
    echo "# served stays there (ff_slot cookie); X-FF-Slot from the host picks a slot."
    echo "# live=$1 draining=${2:--}"
    echo 'map "$ff_slot_header:$cookie_ff_slot" $ff_upstream {'
    echo "    default web-$1;"
    echo '    "~^blue:" web-blue;'
    echo '    "~^green:" web-green;'
    [ -z "${2:-}" ] || echo "    \"~^:$2\$\" web-$2;"
    echo '}'
  } > "$map.tmp"
  cat "$map.tmp" > "$map"
  rm -f "$map.tmp"
  if ! out=$(compose exec -T nginx nginx -t 2>&1); then
    printf '%s\n' "$before" > "$map"
    die "nginx rejected the new $map (put the old one back): $out"
  fi
  reload_nginx
}

reload_nginx() {
  compose exec -T nginx nginx -s reload >/dev/null 2>&1 || die "nginx -s reload failed"
  # Workers from before the reload finish the requests they hold with the
  # old map; give them a moment before anything depends on the new one.
  sleep 2
}

# --- commands --------------------------------------------------------------

cmd_state() {
  local l d s img
  l=$(live); d=$(draining)
  echo "live=$l draining=${d:--}"
  for s in blue green; do
    img=$(get_key "web-$s" image)
    if running "$s"; then
      echo "$s: running ${img} ($(slot_status "$s" || true))"
    else
      echo "$s: stopped (last image ${img})"
    fi
  done
}

cmd_start() {
  local image=${1:?image} l idle start
  l=$(live); idle=$(other "$l")
  [ "$(draining)" != "$idle" ] || die "$idle is still draining; 'slots.sh wait' and 'slots.sh retire' first"
  running "$l" || die "the live slot $l is not running"
  # Another deploy's candidate, waiting for its switch: replacing it would
  # put this image live under that deploy's name.
  if running "$idle" && [ "$(running_image "$idle")" != "$image" ]; then
    die "$idle already runs $(running_image "$idle") (another deploy in progress?); 'slots.sh retire' it first if it is a leftover"
  fi
  cp -p "$file" "$file.before-start"
  set_key "web-$idle" image "$image"
  set_key "web-$idle" scale 1
  echo "starting $idle on $image"
  if ! out=$(compose up -d --no-deps "web-$idle" 2>&1); then
    echo "$out" | tail -15
    fail_start "$idle" "docker compose up failed"
  fi
  start=$(date +%s)
  until answers "$idle"; do
    if [ $(( $(date +%s) - start )) -ge 180 ]; then
      compose logs --tail 30 "web-$idle" || true
      fail_start "$idle" "$idle did not answer /healthz within 180 s"
    fi
    sleep 2
  done
  echo "$idle answers /healthz after $(( $(date +%s) - start )) s"
  # nginx looks a slot's address up when a request asks for the slot and
  # keeps it for 10 s, so it can still hold the address of a container that
  # stopped a moment ago: wait until it reaches the new one.
  start=$(date +%s)
  until through_nginx "$idle"; do
    [ $(( $(date +%s) - start )) -lt 60 ] || fail_start "$idle" "nginx did not reach $idle within 60 s"
    sleep 1
  done
  echo "nginx reaches $idle after $(( $(date +%s) - start )) s"
  rm -f "$file.before-start"
}

fail_start() { # <slot> <reason>: stops the slot and puts the compose file back
  compose stop "web-$1" >/dev/null 2>&1 || true
  compose rm -f "web-$1" >/dev/null 2>&1 || true
  mv "$file.before-start" "$file"
  die "$2; stopped $1 again, the live slot was not touched"
}

cmd_switch() {
  local want=${1:-} l new s
  l=$(live); new=$(other "$l")
  running "$new" && answers "$new" || die "$new is not running and answering; nothing switched"
  if [ -n "$want" ]; then
    [ "$(get_key "web-$new" image)" = "$want" ] && [ "$(running_image "$new")" = "$want" ] ||
      die "$new runs $(running_image "$new"), not $want; nothing switched"
  fi
  # A rollback flips back to a slot that was draining.
  s=$(rpc "$new" 'IO.write(Website45sV3.Slot.undrain())') || die "$new did not answer rpc; nothing switched"
  if running "$l"; then
    write_map "$new" "$l"
    echo "nginx: new visitors go to $new ($s); $l drains"
    if s=$(rpc "$l" 'IO.write(Website45sV3.Slot.drain())'); then
      echo "$l: $s"
    else
      echo "WARNING: $l did not take the drain call; its pages stay there until it is retired"
    fi
  else
    write_map "$new"
    echo "nginx: everyone goes to $new ($s); $l was not running"
  fi
}

cmd_wait() {
  local minutes=${1:?minutes} d start s last="" fails=0
  d=$(draining)
  [ -n "$d" ] || { echo "nothing is draining"; return; }
  running "$d" || { echo "$d is not running"; return; }
  start=$(date +%s)
  while :; do
    s=$(slot_status "$d")
    if [ -n "$s" ]; then
      fails=0
      # A switch cut off after nginx moved never told the old slot to drain:
      # it would go on starting games for the browsers its cookie holds.
      if [ "${s##* }" != draining ]; then
        echo "$d was not told to drain; telling it now"
        s=$(rpc "$d" 'IO.write(Website45sV3.Slot.drain())') || die "$d did not take the drain call"
      fi
      [ "${s%% *}" = 0 ] && { echo "$d has no games left"; return; }
      [ "${s%% *}" = "$last" ] || echo "$(date -u +%H:%M:%S) $d: ${s%% *} game(s) still running"
      last=${s%% *}
    else
      fails=$((fails + 1))
      [ $fails -lt 6 ] || die "$d does not answer rpc"
    fi
    if [ $(( $(date +%s) - start )) -ge $(( minutes * 60 )) ]; then
      echo "$d still has ${last:-?} game(s) after $minutes minutes"
      exit 3
    fi
    sleep 10
  done
}

cmd_retire() {
  local force=0 l d s img
  [ "${1:-}" != --force ] || force=1
  l=$(live); d=$(draining)
  [ -n "$d" ] || d=$(other "$l")
  # A draining slot had visitors: stop it only once it says it has no games
  # left. One that does not answer may still be holding tables.
  if running "$d" && [ $force = 0 ] && [ -n "$(draining)" ]; then
    s=$(slot_status "$d")
    [ -n "$s" ] || die "$d did not say how many games it has; nothing stopped. 'slots.sh retire --force' stops it anyway"
    [ "${s%% *}" = 0 ] || die "$d still has ${s%% *} game(s); 'slots.sh wait', or retire --force to end them"
  fi
  [ -z "$(draining)" ] || write_map "$l"
  set_key "web-$d" scale 0
  compose stop "web-$d" >/dev/null 2>&1 || true
  compose rm -f "web-$d" >/dev/null 2>&1 || true
  ! running "$d" || die "$d is still running after 'docker compose stop'; nginx no longer sends anyone to it"
  echo "$d stopped; $l serves everyone"
  img=$(get_key "web-$l" image)
  if [ "$(get_key db_backup image)" != "$img" ]; then
    set_key db_backup image "$img"
    compose up -d --no-deps db_backup >/dev/null 2>&1 || die "db_backup did not start on $img"
    echo "db_backup now on the live image"
  fi
}

cmd_take_compose() { # <file>: the repo's compose file, with the host's images and scales
  local new=${1:?file} svc key
  [ -s "$new" ] || die "$new is empty"
  for svc in web-blue web-green db_backup; do
    for key in image scale; do
      [ "$svc/$key" != db_backup/scale ] || continue
      set_key "$svc" "$key" "$(get_key "$svc" "$key")" "$new"
    done
  done
  compose -f "$new" config -q || die "$new does not pass 'docker compose config'"
  cat "$new" > "$file"
  rm -f "$new"
  echo "installed the new docker-compose.yml (images and scales kept)"
}

case ${1:-} in
  state) cmd_state ;;
  live) l=$(live); echo "$l $(get_key "web-$l" image)" ;;
  start) shift; lock; cmd_start "$@" ;;
  probe) shift; cmd_probe "$@" ;;
  switch) shift; lock; cmd_switch "$@" ;;
  wait) shift; cmd_wait "$@" ;;
  retire) shift; lock; cmd_retire "$@" ;;
  take-compose) shift; lock; cmd_take_compose "$@" ;;
  rpc) shift; rpc "$@" ;;
  *) sed -n '2,/^set /p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
