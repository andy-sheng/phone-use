#!/bin/sh
# The Android client's protocol checks against the Mac's own code: a RemoteServer built from
# Sources/PhoneUseRemote (linked into this package).
#
#   Mobile/Android/interop/run.sh test     pairs, connects and exchanges every message with the server
#   Mobile/Android/interop/run.sh vectors  regenerates remote/src/test/resources/swift-vectors.json
#   Mobile/Android/interop/run.sh serve    runs the server for trying the app; set INTEROP_VIDEO to an
#                                          Annex B .h264 file and INTEROP_VIDEO_SIZE=<w>x<h> to stream it
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
project=$(cd "$here/.." && pwd)
out="$root/.build/android-client/interop"
mkdir -p "$out"

CLANG_MODULE_CACHE_PATH="$root/.build/clang-module-cache" \
SWIFTPM_MODULECACHE_OVERRIDE="$root/.build/swift-module-cache" \
swift build --package-path "$here" --scratch-path "$out/swift" \
    --cache-path "$root/.build/swift-cache" --config-path "$root/.build/swift-config" \
    --security-path "$root/.build/swift-security" >&2
harness="$out/swift/debug/interop"

case "${1:-test}" in
vectors)
    "$harness" vectors > "$project/remote/src/test/resources/swift-vectors.json"
    ;;
serve)
    window="$out/window.txt"
    rm -f "$window"
    echo "Pairing port and code are written to $window" >&2
    exec "$harness" serve "$window"
    ;;
test)
    window="$out/window.txt"
    rm -f "$window"
    "$harness" serve "$window" > "$out/harness.log" 2>&1 &
    server=$!
    trap 'kill $server 2>/dev/null || true' EXIT INT TERM
    tries=0
    until [ -s "$window" ]; do
        tries=$((tries + 1))
        if [ $tries -gt 100 ]; then echo "The server did not start; see $out/harness.log" >&2; exit 1; fi
        sleep 0.1
    done
    cd "$project"
    PHONEUSE_REMOTE_INTEROP="$window" ./gradlew :remote:test --tests '*RemoteInteropTest*' --rerun-tasks --console=plain
    ;;
*)
    echo "usage: $0 [test|vectors|serve]" >&2
    exit 2
    ;;
esac
