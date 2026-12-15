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
fail() {
    print -u2 -- "$1"
    exit 1
}

bundle_identifier="com.clipy-app.ClipyContext"
identifier_requirement="identifier \"$bundle_identifier\""
signing_identity="-"
fingerprint_pattern='^[0-9A-Fa-f]{40}$'
if git_dir="$(git -C "$source_dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; then
    identity_file="$git_dir/clipy-context-signing-identity"
    if [[ -e "$identity_file" || -L "$identity_file" ]]; then
        [[ -f "$identity_file" && ! -L "$identity_file" ]] ||
            fail "Clipy Context signing configuration must be a regular file."
        bytes="$(/usr/bin/wc -c < "$identity_file")" ||
            fail "Could not read the Clipy Context signing configuration."
        (( bytes == 40 || bytes == 41 )) ||
            fail "Expected one 40-digit hexadecimal signing fingerprint."
        fingerprint="$(< "$identity_file")"
        [[ "$fingerprint" =~ $fingerprint_pattern ]] ||
            fail "Expected one 40-digit hexadecimal signing fingerprint."
        signing_identity="${(U)fingerprint}"

        identities="$(LC_ALL=C /usr/bin/security find-identity -v -p codesigning 2>/dev/null)" ||
            fail "Could not check the configured Clipy Context signing identity."
        valid_identity=false
        while IFS=$' \t' read -r entry candidate _; do
            if [[ "$entry" =~ '^[0-9]+\)$' && "$candidate" == "$signing_identity" ]]; then
                valid_identity=true
                break
            fi
        done <<< "$identities"
        [[ "$valid_identity" == true ]] ||
            fail "The configured Clipy Context signing identity is not available."
    fi
elif git -C "$source_dir" rev-parse --git-dir >/dev/null 2>&1; then
    fail "Could not resolve the Clipy Context signing configuration directory."
fi

signature_requirement="$identifier_requirement"
if [[ "$signing_identity" != "-" ]]; then
    signature_requirement+=" and certificate leaf = H\"$signing_identity\""
fi

verify_bundle() {
    /usr/bin/codesign --verify --strict --test-requirement "=$2" "$1"
}

validate_destination() {
    [[ -e "$bundle" || -L "$bundle" ]] || return 0
    [[ -d "$bundle" && ! -L "$bundle" ]] ||
        fail "The output path already exists and is not a Clipy Context app bundle."
    verify_bundle "$bundle" "$identifier_requirement" >/dev/null 2>&1 ||
        fail "The existing output is not a verifiable Clipy Context app. Choose a different .app path."

    if [[ "$signing_identity" != "-" ]] &&
        verify_bundle "$bundle" "$signature_requirement" >/dev/null 2>&1; then
        return 0
    fi

    # The helper's own builds contain only the native architecture.
    architectures="$(/usr/bin/lipo -archs "$bundle/Contents/MacOS/ClipyContext" 2>/dev/null)" ||
        fail "Could not identify the existing Clipy Context signature."
    [[ "$architectures" == arm64 || "$architectures" == x86_64 ]] ||
        fail "Could not identify the existing Clipy Context signature."
    signature="$(LC_ALL=C /usr/bin/codesign --display --verbose=4 "$bundle" 2>&1)" ||
        fail "Could not identify the existing Clipy Context signature."
    /usr/bin/grep -Fxq 'Signature=adhoc' <<< "$signature" ||
        fail "Refusing to replace an existing Clipy Context app with a different signing identity."
}

validate_destination
mkdir -p "${bundle:h}"
bundle_dir="$(cd -P "${bundle:h}" && pwd -P)"
bundle="$bundle_dir/${bundle:t}"
stage_dir="$(mktemp -d "$bundle_dir/.clipy-context-build.XXXXXXXX")"
lock_dir="$bundle_dir/.${bundle:t}.clipy-context-lock"
lock_identity=""
keep_stage=false

directory_identity() {
    /usr/bin/stat -f '%d:%i' "$1" 2>/dev/null
}

clean_build() {
    if [[ "$keep_stage" == true ]]; then
        print -u2 -- "Preserving the staging directory: $stage_dir"
    else
        rm -rf -- "$stage_dir" ||
            print -u2 -- "Could not remove the staging directory: $stage_dir"
    fi
    if [[ -n "$lock_identity" && "$(directory_identity "$lock_dir")" == "$lock_identity" ]]; then
        rmdir -- "$lock_dir" ||
            print -u2 -- "Could not release the Clipy Context build lock: $lock_dir"
    fi
}
trap clean_build EXIT
stage_bundle="$stage_dir/${bundle:t}"
contents="${stage_bundle}/Contents"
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
/usr/bin/codesign --force --sign "$signing_identity" --timestamp=none "$stage_bundle"
verify_bundle "$stage_bundle" "$signature_requirement"

mkdir -- "$lock_dir" 2>/dev/null ||
    fail "Could not lock the Clipy Context output. Another build may be replacing it."
lock_identity="$(directory_identity "$lock_dir")" ||
    fail "Could not identify the Clipy Context build lock."

if [[ -e "$bundle" || -L "$bundle" ]]; then
    previous_identity="$(directory_identity "$bundle")" ||
        fail "Could not identify the existing Clipy Context output."
    validate_destination
    # Once a swap is attempted, the staging path may contain the old app.
    keep_stage=true
else
    previous_identity=""
fi

# Stage on the same volume and replace in one operation, leaving the installed
# bundle available if the filesystem rejects the replacement.
swift - "$stage_bundle" "$bundle" "$previous_identity" <<'SWIFT'
import Darwin

func directoryIdentity(_ path: String) -> String? {
    var info = stat()
    guard lstat(path, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else { return nil }
    return "\(info.st_dev):\(info.st_ino)"
}

let arguments = CommandLine.arguments
let previousIdentity = arguments[3]
let swapping = !previousIdentity.isEmpty
if swapping && directoryIdentity(arguments[2]) != previousIdentity {
    print("The existing Clipy Context app changed during verification.")
    exit(EXIT_FAILURE)
}
let flags = UInt32(swapping ? RENAME_SWAP : RENAME_EXCL) | UInt32(RENAME_NOFOLLOW_ANY)
if renamex_np(arguments[1], arguments[2], flags) != 0 {
    perror("Could not replace the Clipy Context app")
    exit(EXIT_FAILURE)
}
if swapping && directoryIdentity(arguments[1]) != previousIdentity {
    print("The retired app does not match the verified Clipy Context app.")
    exit(EXIT_FAILURE)
}
SWIFT
keep_stage=false
