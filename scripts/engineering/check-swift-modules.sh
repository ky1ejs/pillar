#!/usr/bin/env bash
# Source: https://raw.githubusercontent.com/ky1ejs/kstack/main/plugins/engineering/checks/check-swift-modules.sh. check-copies.sh compares a repo's copy with it.
# Checks an iOS or macOS repo's local Swift package of modules against the
# apple-modules.md rules that a script can see:
#   - an extension-safe module (one whose Swift settings pass
#     -application-extension) depends only on extension-safe modules
#   - no module depends on a feature module (a name ending in Feature) except
#     a Root module (a name ending in Root), a Testing module and test targets
#   - no module depends on a Testing module (a name ending in Testing) except
#     test targets and other Testing modules
#   - every app extension target in an XcodeGen project.yml (a type containing
#     "extension") links only products of the package whose modules are
#     extension-safe
# Macro, plugin, binary and system targets aren't modules here: a macro runs
# in the compiler, and a binary or system target can't take the flag.
# It also prints notes, which don't fail: a module with no <Name>Tests test
# target, an extension-safe module that depends on a binary or system target,
# an extension that links a product the package doesn't declare, a target
# whose links the reader can't see (a flow-style dependency, templates:, or an
# extension with no package link read), and a project.yml with include:
# (included files aren't read) or with packages: but no path it could read. It can't read which
# products a Tuist project links; review covers those, and dependencies on
# other packages' products.
#
# Usage: check-swift-modules.sh [package folder ...]   (default: the folder of
# every tracked Package.swift in the repo the current folder is in). It reads
# each manifest with `swift package dump-package`, which runs the manifest's
# code, so run it only on a checkout you'd build anyway. Needs git, swift, jq
# and awk; pin the swift version in CI, as the template's job does. Exits 0
# when every check passes, 1 when any fails, 2 when it can't run.
#
# A flag counts wherever the target's Swift settings name it, including under
# a platform or configuration condition; review checks conditions.

set -u

ROOT=$(git rev-parse --show-toplevel 2>/dev/null) \
  || { echo "check-swift-modules: not in a git checkout" >&2; exit 2; }
for tool in swift jq awk; do
  command -v "$tool" >/dev/null 2>&1 \
    || { echo "check-swift-modules: needs $tool" >&2; exit 2; }
done
WORK=$(mktemp -d) || exit 2
trap 'rm -rf "$WORK"' EXIT
TAB=$(printf '\t')

abspath() { (cd "$1" 2>/dev/null && pwd -P); }
ROOTABS=$(abspath "$ROOT")

# The package rules over one dump-package manifest. Prints
# "FAIL|ok|note<TAB>text" lines.
# shellcheck disable=SC2016 # jq's variables, not the shell's
RULES='
def deps: [.dependencies[]? | (.byName // .target // empty) | .[0]];
def safe: any(.settings[]? | select(.tool == "swift") | .. | strings; . == "-application-extension");
([.targets[] | select(.type == "regular" or .type == "executable") | .name]) as $names
| ([.targets[] | select(.type == "binary" or .type == "system") | .name]) as $opaque
| ([.targets[] | select(safe) | .name]) as $safe
| ([.targets[] | select(.type == "test") | .name]) as $tests
| .targets[] | select(.type == "regular" or .type == "executable") as $t
| ($t | deps | map(. as $d | select($names | index($d)))) as $local
| (if ($t | safe) then
     ($local | map(. as $d | select($safe | index($d) | not))) as $bad
     | ($t | deps | map(. as $d | select($opaque | index($d)))) as $o
     | (if ($bad | length) > 0
        then "FAIL\textension-safe module \($t.name) depends on \($bad | join(", ")), not compiled with -application-extension"
        else "ok\t\($t.name) is extension-safe, and so is every module it depends on in the package" end),
       (if ($o | length) > 0
        then "note\textension-safe module \($t.name) depends on \($o | join(", ")), a binary or system target this check can'"'"'t read; review what it calls"
        else empty end)
   else empty end),
  ($local | map(select(endswith("Feature")))) as $f
  | (if ($f | length) > 0 and ($t.name | (endswith("Root") or endswith("Testing")) | not)
     then "FAIL\t\($t.name) depends on feature module \($f | join(", ")); only app targets, a Root module, Testing modules and tests depend on features"
     else empty end),
  ($local | map(select(endswith("Testing")))) as $g
  | (if ($g | length) > 0 and ($t.name | endswith("Testing") | not)
     then "FAIL\t\($t.name) depends on \($g | join(", ")), which only tests and other Testing modules depend on"
     else empty end),
  (if $t.type == "regular" and ($t.name | endswith("Testing") | not)
      and ($tests | index($t.name + "Tests") | not)
   then "note\t\($t.name) has no test target named \($t.name)Tests"
   else empty end)
'

# The products of the package that a product's modules leave unsafe, or
# MISSING when the package has no such product.
# shellcheck disable=SC2016
PRODUCT_RULE='
def safe: any(.settings[]? | select(.tool == "swift") | .. | strings; . == "-application-extension");
(.products | map(select(.name == $p))) as $prod
| if ($prod | length) == 0 then "MISSING"
  else [$prod[0].targets[] as $n | .targets[] | select(.name == $n) | select(safe | not) | .name] | join(", ") end
'

# Reads an XcodeGen spec. Prints "pkg<TAB>name<TAB>path" for each package with
# a path, "link<TAB>target<TAB>type<TAB>package<TAB>products" for each package
# dependency of a target (products comma-separated, empty when the spec names
# none), "include" when the spec includes other files, "pkgsect" when it has a
# packages: section, "flowtargets" when targets: is in flow style, and
# "unread", "flowtarget", "templated", "notype" or "nolink" with a target's name
# when the reader can't see all of that target's links.
xcodegen_links() {
  tr -d '\r' <"$1" | awk '
    function indent(s) { match(s, /^ */); return RLENGTH }
    function strip(s) { gsub(/["\047]/, "", s); sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    function val(s) { sub(/^[^:]*:/, "", s); sub(/[ \t]+#.*$/, "", s); return strip(s) }
    function keyof(s) { sub(/^ *(- *)?/, "", s); sub(/:.*$/, "", s); return strip(s) }
    function flushpkg() { if (pkg != "" && pkgpath != "") print "pkg\t" pkg "\t" pkgpath; pkg = ""; pkgpath = "" }
    function flushdep() {
      if (deppkg != "") { nl++; links[nl] = deppkg "\t" depprods }
      deppkg = ""; depprods = ""; inprods = 0; inflow = 0
    }
    function flushtarget() {
      flushdep()
      if (target != "" && type == "" && !tunread && !templated) print "notype\t" target
      if (target != "" && type ~ /extension/ && nl == 0 && !tunread) print "nolink\t" target
      for (i = 1; i <= nl; i++) {
        split(links[i], parts, "\t")
        print "link\t" target "\t" type "\t" parts[1] "\t" parts[2]
      }
      nl = 0; target = ""; tunread = 0; templated = 0
    }
    function unread() { if (!tunread) print "unread\t" target; tunread = 1 }
    function nocomment(s) { sub(/[ \t]+#.*$/, "", s); return s }
    function addprods(v) { gsub(/[\[\]]/, "", v); n = split(v, ps, ","); for (j = 1; j <= n; j++) addprod(ps[j]) }
    function addprod(p) { p = strip(p); if (p == "") return; depprods = (depprods == "" ? p : depprods "," p) }
    /^[ \t]*#/ || /^[ \t]*$/ { next }
    {
      line = $0; ind = indent(line)
      if (ind == 0) {
        flushpkg(); flushtarget()
        sect = keyof(line); secind = -1
        if (sect == "include") print "include"
        if (sect == "packages" && val(line) != "") print "pkgsect"
        if (sect == "targets" && val(line) != "") print "flowtargets"
        next
      }
      if (sect == "packages") {
        if (secind < 0) { secind = ind; print "pkgsect" }
        if (ind == secind) {
          flushpkg(); pkg = keyof(line); v = val(line)
          if (v ~ /^\{/ && match(v, /path:[ \t]*[^,}]+/)) {
            pkgpath = substr(v, RSTART, RLENGTH); sub(/^path:[ \t]*/, "", pkgpath); pkgpath = strip(pkgpath)
          }
          next
        }
        if (keyof(line) == "path") pkgpath = val(line)
        next
      }
      if (sect != "targets") next
      if (secind < 0) secind = ind
      if (ind == secind) {
        flushtarget(); target = keyof(line)
        type = ""; propind = -1; indeps = 0; tunread = 0
        if (val(line) ~ /^\{/) { print "flowtarget\t" target; tunread = 1 }
        next
      }
      if (propind < 0) propind = ind
      if (ind == propind && indeps && line ~ /^ *- /) depdash = (depdash < 0 ? ind : depdash)
      else if (ind == propind) {
        flushdep(); indeps = 0
        k = keyof(line)
        if (k == "type") type = val(line)
        if (k == "templates") { print "templated\t" target; templated = 1 }
        if (k == "dependencies") {
          indeps = 1; depdash = -1
          if (val(line) != "" && val(line) != "[]") unread()
        }
        next
      }
      if (!indeps) next
      # A trailing comment goes before the test for ], so a bracket in it
      # cannot end the list.
      if (inflow) { line = nocomment(line); addprods(line); if (line ~ /\]/) inflow = 0; next }
      if (inprods && line ~ /^ *\[/) { line = nocomment(line); addprods(line); if (line !~ /\]/) inflow = 1; next }
      isdash = (line ~ /^ *- /)
      if (isdash && (depdash < 0 || ind == depdash)) {
        flushdep(); depdash = ind
        if (line ~ /^ *- *\{/) { unread(); next }
      }
      else if (isdash && inprods) { item = line; sub(/^ *- */, "", item); sub(/[ \t]+#.*$/, "", item); addprod(item); next }
      k = keyof(line)
      if (k == "package") deppkg = val(line)
      else if (k == "product") { depprods = ""; addprod(val(line)) }
      else if (k == "products") {
        v = val(line); addprods(v)
        if (v ~ /^\[/ && v !~ /\]/) inflow = 1
        inprods = 1
      }
      else inprods = 0
    }
    END { flushpkg(); flushtarget() }
  '
}

check_package() { # check_package <folder>
  local pkgdir rel manifest specs spec specdir links names name path p target type pkg products product unsafe kind
  local -a prods
  pkgdir=$(abspath "$1") || { echo "FAIL: $1 isn't a folder"; return; }
  rel=${pkgdir#"$ROOTABS"/}
  [ "$pkgdir" = "$ROOTABS" ] && rel=.
  if ! manifest=$(cd "$pkgdir" && swift package dump-package 2>"$WORK/err"); then
    echo "FAIL: $rel/Package.swift: swift package dump-package failed: $(head -n 3 "$WORK/err" | tr '\n' ' ')"
    return
  fi
  if ! echo "$manifest" | jq -r "$RULES" >"$WORK/rules" 2>"$WORK/err"; then
    echo "FAIL: $rel/Package.swift: couldn't read the manifest's JSON: $(head -n 1 "$WORK/err")"
    return
  fi
  while IFS="$TAB" read -r kind text; do
    [ -n "$kind" ] && echo "$kind: $rel: $text"
  done <"$WORK/rules"

  # App extensions in XcodeGen specs that link this package.
  specs=$(git -C "$ROOT" ls-files -- 'project.yml' '*/project.yml' 'project.yaml' '*/project.yaml')
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    specdir=$(dirname "$ROOT/$spec")
    links=$(xcodegen_links "$ROOT/$spec")
    if echo "$links" | grep -qx include; then
      echo "note: $spec includes other files, which this check doesn't read"
    fi
    names=""
    while IFS="$TAB" read -r _ name path; do
      [ -n "$name" ] || continue
      case "$path" in /*) p=$path ;; *) p="$specdir/$path" ;; esac
      [ "$(abspath "$p")" = "$pkgdir" ] && names="$names$name$TAB"
    done <<EOF_PKG
$(echo "$links" | grep "^pkg$TAB")
EOF_PKG
    if [ -z "$names" ]; then
      if echo "$links" | grep -qx pkgsect && ! echo "$links" | grep -q "^pkg$TAB"; then
        echo "note: $spec has packages: but no entry with a path this check could read"
      fi
      continue
    fi
    if echo "$links" | grep -qx flowtargets; then
      echo "note: $spec lists targets: in flow style, which this check doesn't read"
    fi
    echo "$links" | grep -E "^(unread|flowtarget|templated|notype|nolink)$TAB" | while IFS="$TAB" read -r kind target; do
      case "$kind" in
        flowtarget) echo "note: $spec: $target is written in flow style, which this check doesn't read" ;;
        notype) echo "note: $spec: $target has no type this check could read, so it isn't checked as an app extension" ;;
        unread) echo "note: $spec: $target has a dependency in flow style, which this check doesn't read" ;;
        templated) echo "note: $spec: $target uses templates:, which this check doesn't read" ;;
        nolink) echo "note: $spec: app extension $target links no package this check could read; check its dependencies" ;;
      esac
    done
    while IFS="$TAB" read -r _ target type pkg products; do
      [ -n "$target" ] || continue
      case "$TAB$names" in *"$TAB$pkg$TAB"*) ;; *) continue ;; esac
      case "$type" in *extension*) ;; *) continue ;; esac
      [ -n "$products" ] || products=$pkg
      IFS=, read -r -a prods <<<"$products"
      for product in "${prods[@]}"; do
        unsafe=$(echo "$manifest" | jq -r --arg p "$product" "$PRODUCT_RULE")
        if [ "$unsafe" = MISSING ]; then
          echo "note: $spec: $target links $product, which $rel/Package.swift doesn't declare as a product"
        elif [ -n "$unsafe" ]; then
          echo "FAIL: $spec: app extension $target links $product, whose module $unsafe isn't compiled with -application-extension"
        else
          echo "ok: $spec: app extension $target links $product, which is extension-safe"
        fi
      done
    done <<EOF_LINK
$(echo "$links" | grep "^link$TAB")
EOF_LINK
  done <<EOF_SPECS
$specs
EOF_SPECS
}

if [ "$#" -gt 0 ]; then
  packages=$(printf '%s\n' "$@")
else
  packages=$(git -C "$ROOT" ls-files -- 'Package.swift' '*/Package.swift' \
    | while IFS= read -r f; do dirname "$ROOT/$f"; done)
fi
if [ -z "$packages" ]; then
  echo "FAIL: no Package.swift found; apple-modules.md keeps the modules in a local Swift package"
  exit 1
fi

while IFS= read -r dir; do
  [ -n "$dir" ] && check_package "$dir"
done <<EOF_PKGS >"$WORK/out"
$packages
EOF_PKGS
cat "$WORK/out"
if grep -q '^FAIL' "$WORK/out"; then exit 1; fi
exit 0
