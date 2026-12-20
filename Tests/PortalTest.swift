import AppKit
import WebKit

@MainActor
final class PortalTest: NSObject, NSApplicationDelegate, WKNavigationDelegate {
    private let web = makeWebView()
    private var window: NSWindow!
    private var index = 0

    private struct Scenario {
        let name: String
        let amount: String
        let unit: String
        let disabled: Bool
        let modal: String
        let next: String
    }

    private let scenarios = [
        Scenario(name: "Domestic instead of EU; inverse disabled", amount: "1,01 GB", unit: "1.01 GB",
                 disabled: true, modal: "", next: "ok"),
        Scenario(name: "Shadow DOM; free 1 GB; no second click", amount: "750 MB", unit: "750 MB",
                 disabled: false, modal: "1 GB kostenlos hinzubuchen", next: "submitted"),
        Scenario(name: "Direct booking raises balance without modal or second click", amount: "906 MB",
                 unit: "906 MB", disabled: false, modal: "", next: "noDialog"),
        Scenario(name: "A positive price blocks confirmation", amount: "0,60 GB", unit: "0.60 GB",
                 disabled: false, modal: "1 GB – 4,99 €", next: "unverified"),
        Scenario(name: "Ambiguous confirmation is refused", amount: "0,25 GB", unit: "0.25 GB",
                 disabled: false, modal: "1 GB hinzubuchen", next: "unverified"),
        Scenario(name: "An already open modal prevents the first click", amount: "302 MB", unit: "302 MB",
                 disabled: false, modal: "", next: "blocked"),
        Scenario(name: "Generic euro amount is not a data reading", amount: "0,01 €", unit: "",
                 disabled: true, modal: "", next: "loading")
    ]

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 735),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = web  // Deliberately never order the window onscreen.
        web.navigationDelegate = self
        _ = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { _ in
            fputs("FAIL: hidden WebKit timed out\n", stderr)
            exit(1)
        }
        runNext()
    }

    private func runNext() {
        if index == scenarios.count { print("All hidden WebKit cases passed."); exit(0) }
        let s = scenarios[index]
        web.loadHTMLString("""
        <!doctype html>
        <meta charset="utf-8">
        <style>
        button,one-button { display:inline-block; width:80px; height:36px; }
        section { margin: 20px; }
        </style>
        <main>
          <one-modal style="display:block;width:60px;height:40px"></one-modal>
          <div role="dialog" style="position:fixed;top:15px;left:15px;width:50px;height:50px;opacity:0"></div>
          <div class="carousel">
            <section id="germany"></section>
            <section><h3>16,8 GB</h3><button>Roaming EU</button></section>
            <section><h3>Unbegrenzt</h3><button>Inland &amp; EU</button></section>
          </div>
          <button>Buchungsübersicht</button>
        </main>
        <script>
        const card = document.querySelector('#germany').attachShadow({mode:'open'});
        card.innerHTML = '<div><section><p>Noch</p><h3>\(s.amount)</h3><p>von 25 GB</p>' +
            '<button>Inland</button><one-button id="plus" \(s.disabled ? "inverse" : "")>1 GB</one-button></section></div>';
        const plus = card.querySelector('#plus');
        const btn = plus.attachShadow({mode:'open'});
        btn.innerHTML = '<button style="width:72px;height:34px"><slot></slot></button>';
        window.opens = 0; window.confirms = 0;
        if (\(s.next == "blocked")) {
          const blocker = document.createElement('dialog');
          blocker.innerHTML = '<p>A preexisting portal dialog</p>';
          document.body.append(blocker);
          blocker.showModal();
        }
        btn.querySelector('button').onclick = () => {
          window.opens++;
          if (\(s.next == "noDialog")) {
            card.querySelector('h3').textContent = '1,9 GB';
            return;
          }
          const dialog = document.createElement('dialog');
          dialog.innerHTML = '<h2>\(s.modal)</h2><button id="accept">Jetzt buchen</button>';
          document.body.append(dialog);
          dialog.querySelector('#accept').onclick = () => { window.confirms++; dialog.close(); };
          dialog.showModal();
        };
        </script>
        """, baseURL: nil)
    }

    private func require(_ yes: Bool, _ why: String) {
        if !yes { fputs("FAIL: \(scenarios[index].name): \(why)\n", stderr); exit(1) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let s = scenarios[index]
        inspect(web, "read", fixture: true) { [self] reading in
            if s.next == "loading" {
                require(reading?.state == "loading", "non-data value was parsed")
                finish()
                return
            }
            require(reading?.state == "ok", "no data reading")
            require(reading?.display == s.unit, "wrong reading")
            require(reading?.eligible == !s.disabled, "wrong eligibility")
            require(reading?.refreshSafe == (s.next != "blocked"), "overview refresh did not respect dialog state")
            require(reading?.dialogOpen == (s.next == "blocked"), "incorrect dialog detection")
            inspect(web, "open", fixture: true) { [self] action in
                if s.next == "blocked" {
                    require(action?.state == "notOpened" && action?.diagnostic == "dialog already open",
                            "an actual modal did not block the first click")
                    web.evaluateJavaScript("window.opens") { [self] count, _ in
                        require(count as? Int == 0, "button clicked through a dialog")
                        finish()
                    }
                    return
                }
                require(action?.state == (s.disabled ? "notOpened" : "opened"), "unexpected open")
                inspect(web, "confirm", fixture: true) { [self] confirm in
                    require(confirm?.state == (s.disabled ? "unverified" : s.next), "unexpected confirmation")
                    inspect(web, "confirm", fixture: true) { [self] second in
                        require(second?.state == (s.next == "noDialog" ? "noDialog" : "unverified"), "second confirmation allowed")
                        inspect(web, "open", fixture: true) { [self] retry in
                            require(retry?.state == "notOpened", "second booking allowed")
                            inspect(web, "read", fixture: true) { [self] after in
                                require(after?.display == (s.next == "noDialog" ? "1.9 GB" : s.unit), "post-click data mismatch")
                                require(after?.refreshSafe == (s.next != "unverified"), "overview refresh failed to respect the open confirmation dialog")
                                web.evaluateJavaScript("[window.opens, window.confirms]") { [self] value, _ in
                                    let clicks = value as? [Int]
                                    require(clicks == [s.disabled ? 0 : 1, s.next == "submitted" ? 1 : 0], "unexpected click count")
                                    finish()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func finish() {
        print("PASS: \(scenarios[index].name)")
        index += 1
        runNext()
    }
}

let automaticFixture = """
<!doctype html>
<meta charset="utf-8">
<style>button { width:80px; height:36px; }</style>
<main>
  <one-modal style="display:block;width:60px;height:40px"></one-modal>
  <div class="carousel">
    <section>
      <h3 id="domestic">…</h3>
      <button>Inland</button>
      <button id="booking">+1 GB</button>
    </section>
    <section><h3>16,8 GB</h3><button>Roaming EU</button></section>
  </div>
</main>
<script>
window.bookingClicks = 0;
setTimeout(() => { document.querySelector('#domestic').textContent = '302 MB'; }, 1400);
document.querySelector('#booking').onclick = () => {
    window.bookingClicks++;
    setTimeout(() => {
        document.querySelector('#domestic').textContent = '1,3 GB';
        document.querySelector('#booking').setAttribute('inverse', '');
    }, 75);
};
</script>
"""
