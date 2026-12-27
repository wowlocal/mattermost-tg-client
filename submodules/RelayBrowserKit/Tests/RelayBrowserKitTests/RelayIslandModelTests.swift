import Foundation
import CoreGraphics
import Testing
@testable import RelayBrowserKit

struct RelayIslandModelTests {
    let mfa = RelayIslandModel.Task(id: "vit/mfa", bot: "Виталик", title: "Запись МИД · Минск", site: "zapis.mfa.gov.by", state: .needsYou, icon: "👆", message: "Введи код с картинки и нажми Confirm.")
    let dns = RelayIslandModel.Task(id: "vit/dns", bot: "Виталик", title: "DNS · корзина", site: "dns-shop.ru", state: .working, icon: "⌨️")

    @Test func modes() {
        #expect(RelayIslandModel(tasks: []).mode == .hidden)
        #expect(RelayIslandModel(tasks: [], backgroundCount: 2).mode == .compact)
        #expect(RelayIslandModel(tasks: [dns]).mode == .compact)
        #expect(RelayIslandModel(tasks: [dns, mfa]).mode == .expanded)
        var swiped = mfa
        swiped.collapsed = true
        #expect(RelayIslandModel(tasks: [dns, swiped]).mode == .compact)
        // Swiped away, it still speaks for the request: ✋, no spinner.
        #expect(RelayIslandModel(tasks: [dns, swiped]).icon == "✋")
    }

    /// rec-mfa-3: «Нужны вы · Запись МИД · Минск», the message, «Открыть».
    @Test func expanded() {
        let model = RelayIslandModel(tasks: [dns, mfa], backgroundCount: 2)
        let ru = AgentStrings(.ru)
        #expect(model.front?.id == "vit/mfa")
        #expect(model.title(ru) == "Нужны вы · Запись МИД · Минск")
        #expect(model.message == "Введи код с картинки и нажми Confirm.")
        #expect(model.text(ru) == "expanded: Нужны вы · Запись МИД · Минск — Введи код с картинки и нажми Confirm. [Открыть]")
        #expect(model.avatarLetter == "В")
    }

    /// rec-dns-4 / rec-profi-3: the avatar spinning, the step's icon, ▶2.
    @Test func compact() {
        let ru = AgentStrings(.ru)
        let working = RelayIslandModel(tasks: [dns], backgroundCount: 2)
        #expect(working.spinning)
        #expect(working.icon == "⌨️")
        #expect(working.backgroundBadge == "▶2")
        #expect(working.text(ru) == "compact: В(spin) ⌨️ ▶2")
        var waiting = dns
        waiting.state = .waiting
        waiting.icon = ""
        #expect(RelayIslandModel(tasks: [waiting]).icon == "⏳")
        #expect(!RelayIslandModel(tasks: [waiting]).spinning)
        #expect(RelayIslandModel(tasks: [], backgroundCount: 1, backgroundIcon: "📻").text(ru) == "compact: 📻 ▶1")
        #expect(RelayIslandModel(tasks: []).text(ru) == "hidden")
        // A question swiped away before any page: the island stays with ❓.
        #expect(RelayIslandModel(tasks: [], pendingQuestion: true).mode == .compact)
        #expect(RelayIslandModel(tasks: [], pendingQuestion: true).text(ru) == "compact: 🌐 ❓")
    }

    @Test func accessibility() {
        #expect(RelayIslandModel(tasks: [dns], backgroundCount: 2).accessibilityLabel(AgentStrings(.ru)) == "Виталик · DNS · корзина, работает. 2 фоновые вкладки")
        #expect(RelayIslandModel(tasks: [], backgroundCount: 5).accessibilityLabel(AgentStrings(.ru)) == "5 фоновых вкладок")
        #expect(RelayIslandModel(tasks: [], backgroundCount: 1).accessibilityLabel(AgentStrings(.en)) == "1 background tab")
    }

    // MARK: Placement

    /// iPhone 17 Pro portrait: 402 wide, status bar 62, the Dynamic Island 126 × 37 at the top centre.
    let pro = RelayIslandLayout.Geometry(width: 402.0, statusHeight: 62.0, hasDynamicIsland: true)

    @Test func compactSitsUnderTheDynamicIsland() {
        let frame = RelayIslandLayout.compactFrame(pro, leading: 42.0, trailing: 52.0)
        // Under the status bar (62) and the hardware (11 + 37), centred.
        #expect(frame == CGRect(x: 154.0, y: 66.0, width: 94.0, height: 36.0))
        // A status height smaller than the hardware's bottom (an overlay's layout): still under the hardware.
        let short = RelayIslandLayout.Geometry(width: 402.0, statusHeight: 40.0, hasDynamicIsland: true)
        #expect(RelayIslandLayout.compactFrame(short, leading: 42.0, trailing: 52.0).minY == 52.0)
    }

    @Test func expandedKeepsClearOfTheNavigationBarsButtons() {
        let frame = RelayIslandLayout.expandedFrame(pro)
        // The back button (16…60) and the trailing button (342…386) stay free.
        #expect(frame.minX >= 64.0)
        #expect(frame.maxX <= 402.0 - 64.0)
        #expect(frame.minY == 66.0)
        #expect(frame.midX == 201.0)
        // Wider screens: the lab's 372 pt at most.
        let wide = RelayIslandLayout.expandedFrame(RelayIslandLayout.Geometry(width: 1024.0, statusHeight: 24.0, hasDynamicIsland: false))
        #expect(wide.width == 372.0)
    }

    @Test func otherScreens() {
        // A notch phone: under the status bar, centred.
        let notch = RelayIslandLayout.Geometry(width: 390.0, statusHeight: 47.0, hasDynamicIsland: false)
        #expect(RelayIslandLayout.compactFrame(notch, leading: 40.0, trailing: 40.0) == CGRect(x: 155.0, y: 51.0, width: 80.0, height: 36.0))
        // Expanded: just under the status bar too, clear of the button columns.
        let expanded = RelayIslandLayout.expandedFrame(notch)
        #expect(expanded.minY == 51.0)
        #expect(expanded.minX >= 64.0 && expanded.maxX <= 390.0 - 64.0)
        // Without reserved corners and with equal insets every frame is centred on the screen.
        #expect(expanded.midX == 195.0)
    }

    /// iPhone Duo (docs/iphone-duo-layout.md): the island keeps to the band beside the corner blocks.
    @Test func duo() {
        // Unfolded portrait: the navigation bar sits at 16 beside the 134 × 82 status island at the top right.
        let up = RelayIslandLayout.Geometry(width: 669.0, statusHeight: 16.0, topRightBlock: 134.0, hasDynamicIsland: false)
        #expect(up.band.maxX == 535.0)
        let expanded = RelayIslandLayout.expandedFrame(up)
        #expect(expanded.maxX <= 535.0 - 64.0)
        #expect(abs(expanded.midX - 535.0 / 2.0) <= 0.5)
        let compact = RelayIslandLayout.compactFrame(up, leading: 40.0, trailing: 40.0)
        #expect(compact.maxX <= 535.0)
        #expect(compact.minY == 20.0)
        // Folded portrait: the right strip (84) is out of the band.
        let fp = RelayIslandLayout.Geometry(width: 466.0, statusHeight: 0.0, safeRight: 84.0, topRightBlock: 84.0, hasDynamicIsland: false)
        let folded = RelayIslandLayout.expandedFrame(fp)
        #expect(folded.maxX <= 382.0 - 64.0)
        #expect(folded.minX >= 64.0)
    }
}
