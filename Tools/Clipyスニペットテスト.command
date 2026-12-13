#!/bin/zsh
set -eu

script_dir="${0:A:h}"
app="${script_dir}/ClipyContext.app"
cli="${app}/Contents/MacOS/ClipyContext"
if [[ ! -x "${cli}" ]]; then
    print -u2 "同じフォルダにClipyContext.appが見つかりません。"
    exit 1
fi

build="$(/usr/bin/plutil -extract CFBundleVersion raw -o - "${app}/Contents/Info.plist" 2>/dev/null || true)"
if [[ "${build}" != <5-> ]]; then
    print -u2 "Clipy Context 0.5以降を同じフォルダに置いてください。"
    exit 1
fi

exec "${cli}" --test-snippets
