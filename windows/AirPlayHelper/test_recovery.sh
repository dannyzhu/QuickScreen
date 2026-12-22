#!/usr/bin/env bash
# macOS host regression for the Windows supervisor and its real Go / C pipes.
# Only the platform loader is overlaid. No user receiver or display is used.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${QS_TEST_AIRPLAY_EXIT_HOST:?Specify the private IPv4 address of the test interface}"
: "${QS_TEST_MPV:?Specify the full path to libmpv}"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
bash AirPlayHelper/build.sh mac-test "$stage" >"$stage/compile.log" 2>&1 || { tail -20 "$stage/compile.log"; exit 1; }
mv "$stage/quickscreen-airplay.exe" "$stage/helper"
cat > "$stage/quickscreen-airplay.exe" <<'STUB'
#!/bin/sh
if mkdir first-run 2>/dev/null || [ "$QS_TEST_EXIT_STAGE" = TestRepeatedAirPlayFailureStopsRetrying ]; then
  printf 'N\000\000\000\004\003a=bD\000\000\000\004\003c=dR\000\000\000\00550005'
  case "$QS_TEST_EXIT_STAGE" in TestAirPlayRejectsHalfOpenControlPipe|TestRepeatedAirPlayFailureStopsRetrying) exit 19 ;; esac
  IFS= read -r query && [ "$query" = Q ] && printf 'K\000\000\000\000'
  sleep 0.2
  exit 17
fi
exec ./helper "$@"
STUB
chmod +x "$stage/quickscreen-airplay.exe"
cat > "$stage/loader.go" <<'GO'
package player
import ("github.com/ebitengine/purego"; "os")
func newEngine(uintptr)(engine,error){
 h,e:=purego.Dlopen(os.Getenv("QS_TEST_MPV"),purego.RTLD_NOW|purego.RTLD_LOCAL);if e!=nil{return nil,e}
 fn:=map[string]uintptr{}
 for _,k:=range mpvSymbols {fn[k],e=purego.Dlsym(h,"mpv_"+k);if e!=nil{return nil,e}}
 return openMPV(0,fn)
}
func newSound(int,int)(sound,error){return nil,errPlayer}
GO
python3 - "$stage" <<'PY'
import json, sys
from pathlib import Path
out = Path(sys.argv[1])
src = Path('internal/player/platform_other.go').absolute()
(out / 'overlay.json').write_text(json.dumps({'Replace': {str(src): str(out/'loader.go')}}))
PY
go test -overlay="$stage/overlay.json" -race -c -o "$stage/check" ./internal/receiver
for test in TestAirPlayRejectsHalfOpenControlPipe TestAirPlayRecoversAfterReadyExit TestRefreshRetriesOnlyFailedAirPlay TestRepeatedAirPlayFailureStopsRetrying; do
  QS_TEST_EXIT_STAGE="$test" DYLD_LIBRARY_PATH="$(dirname "$QS_TEST_MPV")" "$stage/check" -test.run "^$test$" -test.v
  rmdir "$stage/first-run"
done

cp internal/direct/probe.h264 "$stage/"
cp AirPlayHelper/mirror_fixture.py "$stage/quickscreen-airplay.exe"
chmod +x "$stage/quickscreen-airplay.exe"
QS_TEST_MIRROR_HOST="$QS_TEST_AIRPLAY_EXIT_HOST" DYLD_LIBRARY_PATH="$(dirname "$QS_TEST_MPV")" \
  "$stage/check" -test.run '^TestAirPlayMirror' -test.v -test.timeout 15s
