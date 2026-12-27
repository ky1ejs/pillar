#!/bin/bash
# TEMPORARY: measurement only; this pull request is not for merging.
set -uo pipefail
B=$PWD/ios/build CAS=$PWD/ios/build/CompilationCache
say() { echo "MEASURE $*"; }
fresh() { git ls-files -z ios | xargs -0 touch; }
b() { # name, then extra settings
  local n="$1" s r; shift; s=$(date +%s)
  xcodebuild build-for-testing -project ios/Pillar.xcodeproj -scheme Pillar -destination 'generic/platform=iOS Simulator' ARCHS=arm64 \
    -derivedDataPath "$DD" -onlyUsePackageVersionsFromResolvedFile -disableAutomaticPackageResolution -showBuildTimingSummary "$@" >/tmp/m.log 2>&1
  r=$?
  say "$n: $(($(date +%s)-s)) s, exit $r, $(grep -ho '[0-9]* hits / [0-9]* cacheable tasks ([0-9]*%)' /tmp/m.log | tail -1)"
  [ $r = 0 ] || tail -30 /tmp/m.log
  sed -n '/Build Timing Summary/,$p' /tmp/m.log | grep -E '^Swift.*seconds' | head -3
}
xcrun simctl shutdown all
DD=$B/DerivedData
fresh; b "no compilation cache: first (other destination)"
fresh; b "no compilation cache: fresh checkout"
f=$(git ls-files 'ios/Pillar/Inbox/*.swift' 'ios/Pillar/*.swift' | head -1); s=$(git ls-files 'ios/PillarStore/*.swift' | head -1)
echo "// measure" >>"$f"; fresh; b "no compilation cache: one app file edited ($f)"
git checkout -q -- "$f"
DD=/tmp/dd-cas; cp -Rc "$B/DerivedData" "$DD" 2>/dev/null || cp -R "$B/DerivedData" "$DD"
c=(COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_CAS_PATH="$CAS")
fresh; b "compilation cache: empty" "${c[@]}"
say "store $(du -sh "$CAS" | cut -f1)"
fresh; b "compilation cache: fresh checkout, same code" "${c[@]}"
echo "// measure" >>"$f"; fresh; b "compilation cache: one app file edited" "${c[@]}"
echo "// measure" >>"$s"; fresh; b "compilation cache: one PillarStore file edited too ($s)" "${c[@]}"
exit 0
