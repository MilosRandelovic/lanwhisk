#!/usr/bin/env bash
# Runs the whole suite once with coverage and measures these areas: the core, system and application libraries
# together, and the tooling library on its own. Fails when an area is below the floors passed to check-coverage.sh.
set -euo pipefail

script_directory="$(cd "$(dirname "$0")" && pwd)"
repository_root="$(dirname "$script_directory")"
cd "$repository_root"

swift test --parallel --enable-code-coverage --explicit-target-dependency-import-check error

coverage_json="$(swift test --show-codecov-path)"
coverage_directory="$(dirname "$coverage_json")"
build_directory="$(dirname "$coverage_directory")"
profile="$coverage_directory/default.profdata"
# SwiftPM's `swiftbuild` build system names the test bundle after the test target; its older `native` one
# names it after the package. Each has its own build directory, so only one of the two is here.
test_binary="$build_directory/LanWhiskTests.xctest/Contents/MacOS/LanWhiskTests"
package_test_binary="$build_directory/LanWhiskPackageTests.xctest/Contents/MacOS/LanWhiskPackageTests"
if [[ ! -e "$test_binary" && -e "$package_test_binary" ]]; then
  test_binary="$package_test_binary"
fi

for required_file in "$profile" "$test_binary"; do
  if [[ ! -e "$required_file" ]]; then
    echo "error: coverage input is missing: $required_file" >&2
    exit 1
  fi
done

coverage_temporary_directory="$(mktemp -d "${TMPDIR:-/tmp}/lanwhisk-coverage.XXXXXX")"
trap 'rm -rf "$coverage_temporary_directory"' EXIT

library_report="$coverage_temporary_directory/library.json"
tooling_report="$coverage_temporary_directory/tooling.json"

# The launcher executables and the SwiftUI views are left out: nothing in a test run instantiates them. The tooling
# library is left out of this report because the next one measures it as its own area.
xcrun llvm-cov export "$test_binary" \
  -instr-profile="$profile" \
  -summary-only \
  -ignore-filename-regex='(^|/)(Tests|\.build)/|/Sources/(LanWhisk|LanWhiskTool|LanWhiskTooling)/|/Sources/LanWhiskApplication/(ContentView|IdentificationSettingsView)\.swift' \
  > "$library_report"

xcrun llvm-cov export "$test_binary" \
  -instr-profile="$profile" \
  -summary-only \
  -ignore-filename-regex='(^|/)(Tests|\.build)/|/Sources/(LanWhisk|LanWhiskTool|LanWhiskCore|LanWhiskSystem|LanWhiskApplication)/' \
  > "$tooling_report"

"$script_directory/check-coverage.sh" "Core, system and application model" "$library_report" 90 90 90
"$script_directory/check-coverage.sh" "Maintenance tooling" "$tooling_report" 90 90 90
