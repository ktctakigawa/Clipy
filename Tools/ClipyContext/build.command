#!/bin/zsh
set -eu

source_dir="${0:A:h}"
if (( $# > 1 )); then
    print -u2 "Usage: build.command [absolute-app-path]"
    exit 2
fi
bundle="${1:-${source_dir:h}/ClipyContext.app}"
if [[ "${bundle}" != /*.app ]]; then
    print -u2 "The output must be an absolute .app path."
    exit 2
fi
contents="${bundle}/Contents"
binary="${contents}/MacOS/ClipyContext"

mkdir -p "${contents}/MacOS" "${contents}/Resources"
swiftc -swift-version 6 -parse-as-library -O \
    -target "$(uname -m)-apple-macosx26.0" \
    "${source_dir}/Glossary.swift" "${source_dir}/ContextModel.swift" "${source_dir}/SemanticRanker.swift" \
    "${source_dir}/CodexRewrite.swift" "${source_dir}/CodexProcess.swift" "${source_dir}/SupplementDiagnostic.swift" \
    "${source_dir}/RewriteBackend.swift" "${source_dir}/RewriteModel.swift" "${source_dir}/AppleRewrite.swift" "${source_dir}/ExternalRewrite.swift" \
    "${source_dir}/SnippetGlossarySelection.swift" "${source_dir}/SnippetRewriteTest.swift" \
    "${source_dir}/RewriteService.swift" "${source_dir}/RewritePanel.swift" "${source_dir}/RewriteHotKey.swift" "${source_dir}/FocusedRewriteTarget.swift" \
    "${source_dir}/App.swift" "${source_dir}/Main.swift" -o "${binary}"
cp "${source_dir}/Info.plist" "${contents}/Info.plist"
cp "${source_dir}/SemanticExamples.json" "${contents}/Resources/SemanticExamples.json"
cp "${source_dir}/RewriteSchema.json" "${contents}/Resources/RewriteSchema.json"
plutil -lint "${contents}/Info.plist"
codesign --force --sign - "${bundle}"
codesign --verify --strict "${bundle}"
