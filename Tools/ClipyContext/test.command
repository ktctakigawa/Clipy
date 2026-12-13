#!/bin/zsh
set -eu

source_dir="${0:A:h}"
glossary="${source_dir:h:h}/Clipy/Resources/DevelopmentGlossary.json"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/clipy-context-tests.XXXXXXXX")"
trap 'rm -f "$test_dir/tests"; rmdir "$test_dir"' EXIT

sources=("$source_dir"/*.swift)
swiftc -swift-version 6 -parse-as-library -target "$(uname -m)-apple-macosx26.0" \
    "${(@)sources:#*/Main.swift}" -o "$test_dir/tests"
"$test_dir/tests" "$glossary"
