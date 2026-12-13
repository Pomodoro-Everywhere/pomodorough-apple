#!/usr/bin/env bash
# Boot an iOS Simulator fast on CI using a cached post-migration data container
# and disabling heavy unused background daemons that saturate 3-core runners.
set -euo pipefail

udid=""
cache_dir=""
no_wait=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --udid) udid="$2"; shift 2 ;;
    --cache-dir) cache_dir="$2"; shift 2 ;;
    --no-wait) no_wait=true; shift ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$udid" || -z "$cache_dir" ]]; then
  echo "Usage: $0 --udid <UDID> --cache-dir <DIR> [--no-wait]" >&2
  exit 2
fi

disabled_jobs=(
  com.apple.photoanalysisd
  com.apple.mediaanalysisd
  com.apple.assetsd
  com.apple.cloudphotod
  com.apple.cloudd
  com.apple.bird
  com.apple.corespotlightservice
  com.apple.healthd
  com.apple.homed
  com.apple.mobileassetd
  com.apple.intelligenceplatformd
  com.apple.intelligencecontextd
  com.apple.intelligenceflowd
  com.apple.biomed
  com.apple.biomesyncd
  com.apple.passd
  com.apple.calaccessd
  com.apple.contactsd
  com.apple.email.maild
  com.apple.findmy.findmylocated
  com.apple.itunescloudd
  com.apple.medialibraryd
)

boot_args=(--arch=arm64)
for job in "${disabled_jobs[@]}"; do
  boot_args+=("--disabledJob=$job")
done

dev_dir="$HOME/Library/Developer/CoreSimulator/Devices/$udid"
cache_zip="$cache_dir/sim-data.zip"

if [[ -f "$cache_zip" ]]; then
  echo "Restoring cached post-migration simulator data for $udid"
  xcrun simctl shutdown "$udid" 2>/dev/null || true
  rm -rf "$dev_dir/data"
  ditto -x -k "$cache_zip" "$dev_dir"
  killall com.apple.CoreSimulator.CoreSimulatorService 2>/dev/null || true
  sleep 1
  xcrun simctl boot "$udid" "${boot_args[@]}"
  if [[ "$no_wait" != true ]]; then
    xcrun simctl bootstatus "$udid" -b
  fi
else
  echo "No simulator cache found; performing one-time cold boot and caching data for $udid"
  xcrun simctl boot "$udid" "${boot_args[@]}"
  xcrun simctl bootstatus "$udid" -bd
  xcrun simctl shutdown "$udid"
  mkdir -p "$cache_dir"
  ditto -c -k --keepParent "$dev_dir/data" "$cache_zip"
  ls -lh "$cache_zip"
  xcrun simctl boot "$udid" "${boot_args[@]}"
  if [[ "$no_wait" != true ]]; then
    xcrun simctl bootstatus "$udid" -b
  fi
fi
