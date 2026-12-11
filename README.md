<div align="center">
  <img src="./Resources/clipy_logo.png" width="400">
</div>

<br>

![CI](https://github.com/Clipy/Clipy/workflows/CI/badge.svg)
[![Release version](https://img.shields.io/github/release/Clipy/Clipy.svg)](https://github.com/Clipy/Clipy/releases/latest)
[![OpenCollective](https://opencollective.com/clipy/backers/badge.svg)](#backers)
[![OpenCollective](https://opencollective.com/clipy/sponsors/badge.svg)](#sponsors)

Clipy is a Clipboard extension app for macOS.

---

__Requirement__: macOS 13 Ventura or later

__Distribution Site__ : <https://clipy-app.com>

<img src="https://clipy-app.com/static/clipboard-history.png" width="400">

### Manage snippets with Git

This fork of Clipy 1.4.2 can use one JSON file as your snippet library. Quit the official app before opening the release build of this fork. It uses the same local library and settings so you can start with your existing snippets and folder shortcuts.

In **Settings → General → Snippet file**, choose **Create from current snippets…** to save your library in a Git working tree, or **Use existing file…** to replace the entire library with a file you already have. Choose the same tracked file on each Mac. Clipy applies external edits and branch switches while running and saves edits made in its snippet editor. Commit and synchronize the file with your usual Git tools.

~~~json
{
  "version": 1,
  "folders": [
    {
      "title": "Work",
      "snippets": [
        { "title": "Greeting", "content": "Hello!\nHow can I help?" }
      ]
    }
  ]
}
~~~

Array order sets the menu order. Add `"enabled": false` to hide a folder or snippet. You can omit identifiers when writing entries by hand. Keep the `id` Clipy adds to a folder with a shortcut so that the binding follows the folder when you rename or reorder it. Clipboard history and the actual keystrokes stay on each Mac.

A valid empty `folders` array clears the snippet library. If the file is missing, invalid, or larger than 16 MiB, Clipy keeps the last working library available. Resolve file errors in the editor or select another file in Settings.

### 同梱の開発用語集

このフォークの初回起動時に定型文が空で、外部ファイルとの連携設定がなければ、ソフトウェア開発とAI開発の用語84語が9フォルダに登録されます。★はAIへの開発指示に使いやすい33語です。登録後は通常の定型文として編集・削除でき、次の起動でも編集結果が保たれます。

初期用語や並び順は [DevelopmentGlossary.json](Clipy/Resources/DevelopmentGlossary.json) で変更できます。変更は、このソースからビルドしたアプリで初期登録するときに反映されます。

この用語集を起動後もGitで管理するには、「設定 → 一般 → 定型文ファイル → 既存のファイルを使う…」で、クローンしたリポジトリ内の同じファイルを選びます。選択すると定型文一覧全体がその内容に切り替わり、以降はClipyでの編集とファイルでの編集が双方向に反映されます。

### Keyboard Shortcuts

Use these default shortcuts while Clipy is running:

| Action | Default shortcut | Usage |
| --- | --- | --- |
| Main menu | ⇧⌘V (Shift + Command + V) | Open the main menu to access clipboard history, snippets, and settings. |
| History | ⌃⌘V (Control + Command + V) | Open clipboard history to select a previously copied item. |
| Snippets | ⇧⌘B (Shift + Command + B) | Open the snippets menu to select a saved snippet. |
| Settings | ⌃⌥⇧⌘V (Control + Option + Shift + Command + V) | Open Settings, including when the menu bar icon is hidden or you cannot open the menu. |

You can change these shortcuts in **Settings > Shortcuts**. The Settings shortcut can be changed but cannot be removed, so you can still access Settings after removing the other shortcuts.

### Development Environment
* macOS 26.6 Tahoe or later
* Xcode 27.0

### How to Build
macOS checks Accessibility permission by the app's code signature. If Clipy is built without a stable signing certificate, macOS may ask for Accessibility permission again for every build.

For this reason, the default signing settings use the Clipy signing certificate. This certificate is available only to the maintainer, so local builds require switching to ad-hoc signing before building.

#### Build for ad-hoc usage
1. Open `Clipy.xcodeproj` in Xcode.
2. Switch to ad-hoc build mode:
    1. Open `Configurations/CodeSigning.xcconfig`.
    2. Uncomment `#include "Configurations/CodeSigning-AdHoc.xcconfig"`.
3. Build the `Clipy` scheme.

If you want to use Firebase features, place your own `GoogleService-Info.plist` in `Clipy/GoogleService`. This file is not required for local builds without Firebase.

### Localization Contributors
Clipy is looking for localization contributors.  
If you can contribute, please see [CONTRIBUTING.md](https://github.com/Clipy/Clipy/blob/master/.github/CONTRIBUTING.md)

### Distribution
If you distribute derived work, especially in the Mac App Store, I ask you to follow two rules:

1. Don't use `Clipy` and `ClipMenu` as your product name.
2. Follow the MIT license terms.

Thank you for your cooperation.

### Privacy Policy
Please see [PRIVACY.md](./PRIVACY.md) for information about local data storage,
network communication, analytics, and crash reporting.

### Backers
Support us with a monthly donation and help us continue our activities. [[Become a backer](https://opencollective.com/clipy#backer)]

<a href="https://opencollective.com/clipy#backers"><img src="https://opencollective.com/clipy/backers.svg?avatarHeight=36&width=600" /></a>

### Sponsors
Become a sponsor and get your logo on our README on Github with a link to your site. [[Become a sponsor](https://opencollective.com/clipy#sponsor)]

<a href="https://opencollective.com/clipy#sponsors"><img src="https://opencollective.com/clipy/sponsors.svg?avatarHeight=36&width=600" /></a>

### Licence
Clipy is available under the MIT license. See the LICENSE file for more info.

Icons are copyrighted by their respective authors.

### Special Thanks
__Thank you for [@naotaka](https://github.com/naotaka) who have published [ClipMenu](https://github.com/naotaka/ClipMenu) as OSS.__
