import AppKit
import Dependencies

struct PrivateClipboardMenu {
    @Dependency(\.privateClipboardStore)
    private var privateClipboardStore
    private let privateClipboard = PrivateClipboardRepository()

    func addItems(to menu: NSMenu, makeSubmenuItem: (String) -> NSMenuItem) {
        if let message = privateClipboardStore.status.message {
            menu.addItem(NSMenuItem(title: message, action: nil))
            menu.addItem(.separator())
            return
        }
        do {
            let skipped = try DatabaseMigration().skippedRealmHistories()
            if skipped > 0 {
                let warning = String(localized: "Skipped older history with missing or unreadable files.")
                menu.addItem(NSMenuItem(title: "\(warning) (\(skipped))", action: nil))
            }
            let tabs = try privateClipboard.tabs()
            let snippets = try privateClipboard.snippets()
            let tabsMenu = makeSubmenuItem(String(localized: "Saved Tabs"))
            guard let tabMenu = tabsMenu.submenu else { return }
            tabMenu.addItem(NSMenuItem(title: String(localized: "New Tab…"), action: #selector(AppDelegate.createPrivateTab)))
            if !tabs.isEmpty {
                tabMenu.addItem(privateAction(
                    String(localized: "Save History to Tab…"), #selector(AppDelegate.saveHistoryToPrivateTab), nil
                ))
                tabMenu.addItem(.separator())
            }
            for tab in tabs {
                let tabItem = makeSubmenuItem(tab.name)
                let items = try privateClipboard.savedItems(tabID: tab.id)
                for item in items {
                    let saved = makeSubmenuItem(item.title.trimmedMenuTitle)
                    saved.submenu?.addItem(privateAction(String(localized: "Paste"), #selector(AppDelegate.pasteSavedItem), item.id))
                    saved.submenu?.addItem(privateAction(String(localized: "Delete"), #selector(AppDelegate.deleteSavedItem), item.id))
                    tabItem.submenu?.addItem(saved)
                }
                if !items.isEmpty { tabItem.submenu?.addItem(.separator()) }
                tabItem.submenu?.addItem(privateAction(
                    String(localized: "Delete Tab…"), #selector(AppDelegate.deletePrivateTab), tab.id
                ))
                tabMenu.addItem(tabItem)
            }
            menu.addItem(tabsMenu)

            let snippetsItem = makeSubmenuItem(String(localized: "Private Snippets"))
            snippetsItem.submenu?.addItem(NSMenuItem(
                title: String(localized: "New Private Snippet…"), action: #selector(AppDelegate.createPrivateSnippet)
            ))
            if !snippets.isEmpty { snippetsItem.submenu?.addItem(.separator()) }
            for snippet in snippets {
                let item = makeSubmenuItem(snippet.title)
                item.submenu?.addItem(privateAction(String(localized: "Paste"), #selector(AppDelegate.pastePrivateSnippet), snippet.id))
                item.submenu?.addItem(privateAction(String(localized: "Edit…"), #selector(AppDelegate.editPrivateSnippet), snippet.id))
                item.submenu?.addItem(privateAction(String(localized: "Delete"), #selector(AppDelegate.deletePrivateSnippet), snippet.id))
                snippetsItem.submenu?.addItem(item)
            }
            menu.addItem(snippetsItem)
        } catch {
            let message = privateClipboardStore.status.message ?? String(localized: "Private clipboard unavailable.")
            menu.addItem(NSMenuItem(title: message, action: nil))
        }
        menu.addItem(.separator())
    }

    private func privateAction(_ title: String, _ action: Selector, _ id: String?) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action)
        item.representedObject = id
        return item
    }
}
