# 開発用語集の使い方と出典

[用語集の原本](../Clipy/Resources/DevelopmentGlossary.json)には、既存の10フォルダに合計150語を収録しています。今回追加した54語は、画面の見た目や操作を伝える29語と、ゲームの動きや仕組みを伝える25語です。専門用語を知らなくても、やりたいことを日本語で説明し、合う用語を選べるようにしました。

今回の24語に付けた **★** は、まず使う候補を探すための目印です。既存の35語と合わせて59語に付いています。必ず使うという指定や、効果を測った順位ではありません。

## 使い始めるには

標準ファイルがまだなく、定型文もファイル連携も未設定なら、初回起動時に用語集が初期内容として登録されます。既存の管理ファイルには、新しい同梱語は自動で追加されません。

すでに使っている場合は、リポジトリを取得し、**既存のファイルを使う…** から `Clipy/Resources/DevelopmentGlossary.json` を選ぶと、定型文一覧全体が原本の内容に切り替わります。自分の管理ファイルを使い続ける場合は、必要な項目だけ原本から追加してください。原本を直接使う場合も、アプリのビルドし直しは不要です。

## 定義の書き方

タイトルは英語の用語名とし、目印を付ける場合は先頭に `★ ` を置きます。本文には目印を入れず、用語名と全角の「：」に続けて、次の内容を一行で書きます。

```text
用語名：短い定義。【適用】役立つ場面。【除外】使わない場面。【区別】似た用語との違い。
```

定義は用語の意味を、後ろの三項目は使うかどうかの判断材料を示します。従来の定義だけの項目も使えます。Clipy本体では本文全体を貼り付け、Clipy Contextでは元の依頼に合う用語を選ぶために使います。詳しい操作は[README](../README.md#用語を使う場面を伝える)を参照してください。

## 既存語の見直し

既存の `Coyote time`、`Input buffering`、`Hitstop`、`Easing`、`Focus management`、`Nine-patch` も、今回の追加語と混同しないよう、使う場面や似た用語との違いを整えています。

`Coyote time` と `Input buffering` の使い分けは、下表にも掲載した [Celeste & Forgiveness](https://maddymakesgames.com/articles/celeste_and_forgiveness/index.html) で確認できます。`Nine-patch` は [Android公式の9-patchファイル作成ガイド](https://developer.android.com/studio/write/draw9patch) を参考に、Androidの画像形式と他のエンジンの画像形式を区別しました。定義全文は原本を参照してください。

## 今回追加した語と出典

定義の正本は上の原本です。ここには意味や使い方を確認した資料だけを記録します。同じ資料を使う語はまとめ、複数の資料を使う語は各行に記載しています。★は今回優先して選んだ24語です。出典の確認日は2026年12月13日です。

見た目の呼び方だけでは、寸法や動作は決まりません。GlassmorphismやBento gridも、求める見た目を具体的に指定する場合に使います。適用・除外の条件は、出典を踏まえてこの用語集向けに整理しています。

### 画面の見た目と操作：29語

| 追加した語 | 出典 |
| --- | --- |
| ★ `Modal dialog` | [W3C Dialog Modal Pattern](https://www.w3.org/WAI/ARIA/apg/patterns/dialog-modal/) |
| ★ `Drawer` | [Fluent React Drawer](https://fluent2.microsoft.design/components/web/react/core/drawer/usage) |
| `Bottom sheet` | [Bottom sheets — Android Developers](https://developer.android.com/develop/ui/compose/components/bottom-sheets) |
| ★ `Popover` | [Carbon Popover](https://www.carbondesignsystem.com/building-blocks/core/components/popover/guidelines) |
| ★ `Tooltip` | [Carbon Tooltip](https://www.carbondesignsystem.com/building-blocks/core/components/tooltip/guidelines) |
| `Accordion` | [W3C Accordion Pattern](https://www.w3.org/WAI/ARIA/apg/patterns/accordion/) |
| `Tabs` | [W3C Tabs Pattern](https://www.w3.org/WAI/ARIA/apg/patterns/tabs/) |
| `Combobox` | [W3C Combobox Pattern](https://www.w3.org/WAI/ARIA/apg/patterns/combobox/) |
| `Command palette` | [Visual Studio Code Command Palette](https://code.visualstudio.com/docs/editing/getting-started/userinterface#_command-palette) |
| `Segmented control` | [Apple Human Interface Guidelines Segmented controls](https://developer.apple.com/design/human-interface-guidelines/segmented-controls.md) |
| `Button states` | [Figma Understanding Button States in UI Design](https://www.figma.com/resource-library/button-states/) |
| ★ `Empty state` | [Carbon Empty states](https://www.carbondesignsystem.com/building-blocks/core/patterns/empty-states) |
| `Toast notification` | [Carbon Notification](https://www.carbondesignsystem.com/building-blocks/core/components/notification/guidelines) |
| `Inline validation` | [W3C Validating Input](https://www.w3.org/WAI/tutorials/forms/validation/) |
| `Responsive grid` | [Carbon 2x Grid](https://www.carbondesignsystem.com/building-blocks/foundations/2x-grid/overview) |
| `Split view` | [Apple Human Interface Guidelines Split views](https://developer.apple.com/design/human-interface-guidelines/split-views.md) |
| ★ `Spacing scale` | [Carbon Spacing](https://www.carbondesignsystem.com/building-blocks/foundations/spacing/overview) |
| ★ `Visual hierarchy` | [Figma What is Visual Hierarchy](https://www.figma.com/resource-library/what-is-visual-hierarchy/) |
| `Sticky positioning` | [MDN position CSS property](https://developer.mozilla.org/en-US/docs/Web/CSS/Reference/Properties/position) |
| `Aspect ratio` | [MDN aspect-ratio CSS property](https://developer.mozilla.org/en-US/docs/Web/CSS/Reference/Properties/aspect-ratio) |
| `Object fit` | [MDN object-fit CSS property](https://developer.mozilla.org/en-US/docs/Web/CSS/Reference/Properties/object-fit) |
| ★ `Elevation` | [Android Material 3 Elevation](https://developer.android.com/develop/ui/compose/designsystems/material3#elevation) |
| ★ `Glassmorphism` | [Figma Glassmorphism in Design](https://www.figma.com/resource-library/glassmorphism/) |
| `Bento grid` | [Figma Use the grid auto layout flow](https://help.figma.com/hc/en-us/articles/31289469907863-Use-the-grid-auto-layout-flow) |
| ★ `Shared element transition` | [Motion Layout Animation and Shared Element Transitions](https://motion.dev/docs/react-layout-animations) |
| ★ `Staggered animation` | [Motion stagger](https://motion.dev/docs/stagger) |
| ★ `Spring animation` | [Motion spring](https://motion.dev/docs/spring) |
| `Scroll snap` | [MDN CSS scroll snap](https://developer.mozilla.org/en-US/docs/Web/CSS/Guides/Scroll_snap) |
| `Drag and drop` | [MDN HTML Drag and Drop API](https://developer.mozilla.org/en-US/docs/Web/API/HTML_Drag_and_Drop_API) |

### ゲーム制作：25語

| 追加した語 | 出典 |
| --- | --- |
| ★ `Variable jump height`、`Air control`、`Acceleration and deceleration`、★ `Knockback`、★ `Invulnerability frames`、`Checkpoint` | [2D ゲームキットリファレンスガイド — Unity Learn](https://learn.unity.com/tutorial/2d-game-kit-reference-guide-jp?language=ja) |
| `Jump corner correction` | [Celeste & Forgiveness — Maddy Thorson](https://maddymakesgames.com/articles/celeste_and_forgiveness/index.html) |
| ★ `Hitbox`、★ `Hurtbox`、★ `Hitstun` | [Your first character — Castagne Engine](https://castagneengine.com/docs-dev/getting-started/first-character/) |
| ★ `Hitbox` | [ヒットボックス — Epic Games Fortnite](https://dev.epicgames.com/documentation/fortnite/hitbox?lang=ja) |
| ★ `Hitstun`、★ `Knockback` | [2XKO: Live Balance Philosophy — Riot Games](https://2xko.riotgames.com/en-us/news/dev/2xko-live-balance-philosophy/) |
| ★ `Camera dead zone`、★ `Camera look-ahead`、★ `Camera damping` | [Position Composer — Unity Cinemachine](https://docs.unity3d.com/Packages/com.unity.cinemachine@3.1/manual/CinemachinePositionComposer.html) |
| `Camera bounds` | [Camera2D — Godot Engine](https://docs.godotengine.org/en/stable/classes/class_camera2d.html) |
| ★ `Parallax scrolling` | [2D Parallax — Godot Engine](https://docs.godotengine.org/en/stable/tutorials/2d/2d_parallax.html) |
| `One-way platform` | [CollisionShape2D — Godot Engine](https://docs.godotengine.org/en/stable/classes/class_collisionshape2d.html) |
| `Moving platform` | [CharacterBody2D — Godot Engine](https://docs.godotengine.org/en/stable/classes/class_characterbody2d.html) |
| ★ `Tilemap` | [Using TileMaps — Godot Engine](https://docs.godotengine.org/en/stable/tutorials/2d/using_tilemaps.html) |
| ★ `Autotiling` | [Using TileSets — Godot Engine](https://docs.godotengine.org/en/stable/tutorials/2d/using_tilesets.html) |
| `Grid snapping` | [グリッドスナップ — Unity Manual](https://docs.unity3d.com/ja/2022.1/Manual/GridSnapping.html) |
| `Collision layers and masks` | [Physics introduction — Godot Engine](https://docs.godotengine.org/en/stable/tutorials/physics/physics_introduction.html) |
| `State machine` | [AnimationNodeStateMachine — Godot Engine](https://docs.godotengine.org/en/stable/classes/class_animationnodestatemachine.html) |
| `Pathfinding` | [Using NavigationAgents — Godot Engine](https://docs.godotengine.org/en/stable/tutorials/navigation/navigation_using_navigationagents.html) |
| `Animation blending` | [Using AnimationTree — Godot Engine](https://docs.godotengine.org/en/stable/tutorials/animation/animation_tree.html) |
| `Animation events` | [アニメーションイベントの使用 — Unity Manual](https://docs.unity3d.com/ja/2022.1/Manual/script-AnimationWindowEvent.html) |
