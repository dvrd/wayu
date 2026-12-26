#!/usr/bin/env bash
# Odin has no macOS Intel release. Cross-build the candidate and the test
# executables via the same macOS arm64 toolchain as the release workflow.
# Compile only. The native Intel job runs every executable.
set -euo pipefail
output=bin/intel
mkdir -p "$output"
odin build build -out:build_it
./build_it build --target=darwin_amd64
cp bin/wayu "$output/wayu"
odin version >"$output/compiler.txt"
flags=(-target:darwin_amd64 "-minimum-os-version:$(cat .github/macos-minimum-version)")
test_flags=(-build-mode:test -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -ignore-unused-defineables)
odin build tests/unit "${flags[@]}" "${test_flags[@]}" -o:speed -out:"$output/unit"
odin build tests/integration "${flags[@]}" "${test_flags[@]}" -out:"$output/integration"
odin build src "${flags[@]}" -define:WAYU_TEST_PUBLICATION_PHASES=true -out:"$output/wayu-phase"
odin build src "${flags[@]}" -define:WAYU_TEST_KEYSTORE=true -out:"$output/wayu-keystore"
odin build src "${flags[@]}" -define:WAYU_ALLOC_FAULT=true -o:speed -out:"$output/wayu-fault"
for binary in wayu unit integration wayu-phase wayu-keystore wayu-fault; do
  file "$output/$binary" | grep -F 'Mach-O 64-bit executable x86_64'
done
