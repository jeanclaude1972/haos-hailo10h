#!/usr/bin/with-contenv bash
# (with-contenv: the base image's s6 init hands CMD a scrubbed environment; this restores
#  the container env, including SUPERVISOR_TOKEN for the Supervisor/Core API calls.)
# Hailo-10H (Raspberry Pi AI HAT+ 2) driver loader for Home Assistant OS.
#
# HAOS has no Hailo-10H driver, and a kernel module only loads on the exact kernel it
# was built for, so every HAOS release needs its own build of hailo1x_pci. This add-on:
#   1. works out the running HAOS version and kernel;
#   2. picks a module for the chosen Hailo version (option hailo_version): cached download
#      -> fresh download from the GitHub release "haos-<version>" (Hailo 5.1.1) or
#      "haos-<version>-hailo<hailo_version>" (sha256, kernel string and driver version
#      verified) -> bundled module (5.1.1 only);
#   3. points the kernel's firmware search path at the firmware of that Hailo version, which
#      it publishes to /share,
#      swaps out the stock hailo_pci (Hailo-8 driver that grabs the device and fails),
#      resets the Hailo PCIe device (so the chip boots the firmware matching the driver,
#      not whatever an earlier driver loaded), and loads hailo1x_pci, which creates
#      /dev/hailo0 (5.1.1) or /dev/h1x-0 (5.3+);
#   4. if no module fits yet (new HAOS release not built), tells you in Home Assistant
#      and retries until one is published.
# Switching hailo_version unloads the running driver first, which only works while nothing
# uses the Hailo device: stop the Hailo Ollama add-on, change the option, restart this add-on.
# Stopping the add-on leaves the driver loaded; a reboot fully reverts.

set -uo pipefail

OPTS=/data/options.json
REPO=$(jq -r '.repo // "jeanclaude1972/haos-hailo10h"' "$OPTS" 2>/dev/null || echo jeanclaude1972/haos-hailo10h)
RETRY_MIN=$(jq -r '.retry_minutes // 30' "$OPTS" 2>/dev/null || echo 30)
NOTIFY_SERVICE=$(jq -r '.notify_service // ""' "$OPTS" 2>/dev/null || echo "")
NOTIFY_SERVICE=${NOTIFY_SERVICE#notify.}
HV=$(jq -r '.hailo_version // "5.1.1"' "$OPTS" 2>/dev/null || echo 5.1.1)

CACHE=/data/modules
BUNDLED=/opt/hailo/bundled
SUP=http://supervisor
AUTH="Authorization: Bearer ${SUPERVISOR_TOKEN:-}"

log() { echo "[hailo10h] $*"; }

# Status goes to one rolling persistent notification (and optionally a notify service).
# Core may not be up yet at system startup, so retry in the background. If a marker
# file is given, it is created only once Core has accepted the notification.
notify() {
  local title="$1" msg="$2" marker="${3:-}"
  (
    for _ in $(seq 1 40); do
      if curl -sf -m 10 -X POST -H "$AUTH" -H "Content-Type: application/json" \
          -d "$(jq -nc --arg t "$title" --arg m "$msg" '{title:$t, message:$m, notification_id:"hailo10h_driver"}')" \
          "$SUP/core/api/services/persistent_notification/create" >/dev/null; then
        if [ -n "$NOTIFY_SERVICE" ]; then
          curl -sf -m 10 -X POST -H "$AUTH" -H "Content-Type: application/json" \
            -d "$(jq -nc --arg t "$title" --arg m "$msg" '{title:$t, message:$m}')" \
            "$SUP/core/api/services/notify/$NOTIFY_SERVICE" >/dev/null || true
        fi
        [ -n "$marker" ] && touch "$marker"
        exit 0
      fi
      sleep 30
    done
  ) &
}

haos_version() {
  local v
  v=$(curl -sf -m 10 -H "$AUTH" "$SUP/os/info" | jq -r '.data.version // empty')
  [ -n "$v" ] || v=$(curl -sf -m 10 -H "$AUTH" "$SUP/info" | jq -r '.data.operating_system // empty' | awk '{print $NF}')
  echo "$v"
}

# Device node: hailo1x_pci 5.1.1 creates /dev/hailo0; from 5.3 it is /dev/h1x-<n>.
if [ "$HV" = "5.1.1" ]; then DEV=/dev/hailo0; else DEV=/dev/h1x-0; fi

loaded_version() { cat /sys/module/hailo1x_pci/version 2>/dev/null; }
loaded() { grep -q '^hailo1x_pci ' /proc/modules && [ -e "$DEV" ] && [ "$(loaded_version)" = "$HV" ]; }

# The Hailo-10H keeps its firmware running until it is reset, and a driver refuses a chip
# running another version's firmware ("Mismatch Driver version"). Reset the PCIe device
# (no driver bound) so the driver about to load boots the chip with its own firmware.
reset_chip() {
  local d
  for d in /sys/bus/pci/devices/*; do
    [ "$(cat "$d/vendor" 2>/dev/null)" = "0x1e60" ] || continue
    [ -e "$d/driver" ] && { log "not resetting $(basename "$d"): a driver is bound"; return 1; }
    if echo 1 > "$d/reset" 2>/dev/null; then
      log "reset Hailo device $(basename "$d") ($(cat "$d/reset_method" 2>/dev/null))"; sleep 2; return 0
    fi
    log "could not reset Hailo device $(basename "$d")"; return 1
  done
  return 1
}

# Release and cache name for a HAOS version (5.1.1 keeps the original naming).
relname() { if [ "$HV" = "5.1.1" ]; then echo "haos-$1"; else echo "haos-$1-hailo$HV"; fi; }

# Download haos-<ver>/{manifest.json,hailo1x_pci.ko} into the cache, verifying the
# checksum and that the module was built for the running kernel.
fetch() {
  local ver="$1" kr="$2" rel; rel=$(relname "$1")
  local dir="$CACHE/$rel" tmp="$CACHE/.$rel.tmp"
  local base="https://github.com/$REPO/releases/download/$rel"
  rm -rf "$tmp"; mkdir -p "$tmp"
  curl -sfL -m 120 -o "$tmp/manifest.json" "$base/manifest.json" || { rm -rf "$tmp"; return 1; }
  curl -sfL -m 300 -o "$tmp/hailo1x_pci.ko" "$base/hailo1x_pci.ko" || { rm -rf "$tmp"; return 1; }
  local want_sha want_kr want_drv got_sha
  want_sha=$(jq -r .sha256 "$tmp/manifest.json"); want_kr=$(jq -r .kernel_release "$tmp/manifest.json")
  want_drv=$(jq -r '.driver_tag // "v5.1.1"' "$tmp/manifest.json")
  got_sha=$(sha256sum "$tmp/hailo1x_pci.ko" | cut -d' ' -f1)
  if [ "$want_sha" != "$got_sha" ]; then log "$rel: checksum mismatch, ignoring"; rm -rf "$tmp"; return 1; fi
  if [ "$want_kr" != "$kr" ]; then log "$rel: built for kernel $want_kr, running $kr"; rm -rf "$tmp"; return 1; fi
  if [ "$want_drv" != "v$HV" ]; then log "$rel: driver $want_drv, wanted v$HV"; rm -rf "$tmp"; return 1; fi
  touch "$tmp/.fresh"   # marks "downloaded, not yet loaded" -> worth telling the user once
  rm -rf "$dir"; mv "$tmp" "$dir"
  log "downloaded $rel (Hailo $HV, sha256 ${got_sha:0:12})"
}

# Module candidates for this HAOS version + kernel, best first.
candidates() {
  local ver="$1" kr="$2" rel; rel=$(relname "$1")
  [ -n "$ver" ] && [ ! -f "$CACHE/$rel/hailo1x_pci.ko" ] && fetch "$ver" "$kr" >&2
  [ -n "$ver" ] && [ -f "$CACHE/$rel/hailo1x_pci.ko" ] && echo "$CACHE/$rel/hailo1x_pci.ko"
  [ "$HV" = "5.1.1" ] && [ -f "$BUNDLED/hailo1x_pci.ko" ] && [ "$(cat "$BUNDLED/kernel.release" 2>/dev/null)" = "$kr" ] && echo "$BUNDLED/hailo1x_pci.ko"
}

# Firmware search path must be the HOST path of /share (the kernel resolves it in the
# host mount namespace). The supervisor mounts /sys read-only, so remount it first.
prepare_firmware() {
  local src="/opt/hailo/firmware/$HV"
  [ -f "$src/hailo/hailo10h/customer_certificate.bin" ] || {
    log "firmware $HV missing from the add-on image (see firmware/README.md)"; return 1; }
  mkdir -p /share/hailo-firmware
  if ! diff -rq "$src" /share/hailo-firmware >/dev/null 2>&1; then
    rm -rf /share/hailo-firmware/hailo; cp -a "$src/." /share/hailo-firmware/
    log "published firmware $HV to /share/hailo-firmware"
  fi
  local root host
  root=$(awk '$5=="/share"{print $4}' /proc/self/mountinfo | head -1)
  host="/mnt/data${root:-/supervisor/share}/hailo-firmware"
  touch /sys/module/firmware_class/parameters/path 2>/dev/null || mount -o remount,rw /sys || return 1
  echo -n "$host" > /sys/module/firmware_class/parameters/path
  log "firmware search path: $host"
}

load() {
  local ko="$1" err
  grep -q '^hailo_pci ' /proc/modules && rmmod hailo_pci && log "unloaded stock hailo_pci"
  if grep -q '^hailo1x_pci ' /proc/modules; then
    if ! err=$(rmmod hailo1x_pci 2>&1); then
      LAST_ERR="hailo1x_pci $(loaded_version) is in use, cannot switch to $HV (stop the Hailo Ollama add-on first): $err"
      log "$LAST_ERR"; return 2
    fi
    log "unloaded hailo1x_pci (switching to $HV)"
  fi
  reset_chip
  if ! err=$(insmod "$ko" 2>&1); then
    log "insmod $ko failed: $err"; LAST_ERR="$err"; return 1
  fi
  for _ in $(seq 1 30); do [ -e "$DEV" ] && return 0; sleep 1; done
  LAST_ERR="module loaded but $DEV did not appear"
  if dmesg | tail -40 | grep -q 'Mismatch Driver version'; then
    LAST_ERR="$LAST_ERR: the chip is still running another version's firmware; reboot the host"
  fi
  log "$LAST_ERR"
  rmmod hailo1x_pci 2>/dev/null   # so the next candidate can load
  return 1
}

STATE=""        # last state we notified about: waiting | failed | online
LAST_ERR=""
LOGGED_CACHE=""
log "starting: HAOS $(haos_version), kernel $(uname -r), Hailo $HV, modules from github.com/$REPO"
if [ ! -f /data/.autoupdate_announced_v2 ]; then
  notify "AI HAT+2 driver: auto-update enabled" "The Hailo-10H Driver add-on now fetches the module built for each HAOS release, so OS updates need no manual rebuild. You'll be told here if the HAT is ever waiting for a new build." \
    /data/.autoupdate_announced_v2
fi
while true; do
  KR=$(uname -r); VER=$(haos_version)

  if loaded; then
    if [ "$STATE" = waiting ] || [ "$STATE" = failed ]; then
      notify "AI HAT+2 online" "Hailo-10H driver $HV loaded for HAOS $VER (kernel $KR). $DEV is up."
    fi
    STATE=online
    # Keep the module for this release cached, so a later reboot needs no download.
    # (Not "fresh": it isn't the one running, so loading it later is routine.)
    REL=$(relname "$VER")
    if [ -n "$VER" ] && [ ! -f "$CACHE/$REL/hailo1x_pci.ko" ] && fetch "$VER" "$KR"; then
      rm -f "$CACHE/$REL/.fresh"
    fi
    if [ "$LOGGED_CACHE" != "$VER" ]; then
      if [ -f "$CACHE/$REL/hailo1x_pci.ko" ]; then
        log "driver $HV loaded; module for HAOS $VER cached ($(sha256sum "$CACHE/$REL/hailo1x_pci.ko" | cut -c1-12))"
      else
        log "driver loaded; no published module for HAOS $VER yet (bundled one in use)"
      fi
      LOGGED_CACHE="$VER"
    fi
    sleep 3600; continue
  fi

  log "HAOS $VER, kernel $KR: looking for a matching hailo1x_pci"
  OK=""
  if prepare_firmware; then
    for ko in $(candidates "$VER" "$KR"); do
      log "trying $ko"
      load "$ko"; rc=$?
      if [ $rc -eq 0 ]; then OK="$ko"; break; fi
      [ $rc -eq 2 ] && break                                   # device busy: not the module's fault
      [[ "$ko" == "$CACHE"/* ]] && rm -rf "$(dirname "$ko")"   # bad cached module: refetch next time
    done
  else
    LAST_ERR="could not set the firmware search path"
  fi

  if [ -n "$OK" ]; then
    log "OK: $DEV is up ($OK)"
    dmesg | grep -iE 'hailo1x' | tail -4
    FRESH="$(dirname "$OK")/.fresh"
    if [ "$STATE" = waiting ] || [ "$STATE" = failed ] || [ -f "$FRESH" ]; then
      notify "AI HAT+2 online" "Hailo-10H driver $HV loaded for HAOS $VER (kernel $KR). $DEV is up."
    fi
    rm -f "$FRESH"
    STATE=online
    continue
  fi

  if [ -z "$LAST_ERR" ]; then
    log "no Hailo $HV module published yet for HAOS $VER (kernel $KR); retrying in $RETRY_MIN min"
    if [ "$STATE" != waiting ]; then
      notify "AI HAT+2 waiting for driver" "HAOS $VER (kernel $KR) is new. The Hailo-10H module for it is being built at github.com/$REPO and will load automatically when published (checking every $RETRY_MIN min)."
    fi
    STATE=waiting
  else
    log "load failed: $LAST_ERR; retrying in $RETRY_MIN min"
    if [ "$STATE" != failed ]; then
      notify "AI HAT+2 driver failed" "Could not load the Hailo-10H driver on HAOS $VER (kernel $KR): $LAST_ERR. Retrying every $RETRY_MIN min."
    fi
    STATE=failed
  fi
  LAST_ERR=""
  sleep $((RETRY_MIN * 60))
done
