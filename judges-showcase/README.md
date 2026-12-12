# LinkUp judge showcase

From the repository root, run `python3 -m http.server 4173 --bind 127.0.0.1` and open [the showcase](http://127.0.0.1:4173/judges-showcase/). You can also open `judges-showcase/index.html` directly from the checkout. The page uses local assets and system fonts and needs no install or internet access.

Use the page’s judge checklist with two prepared demo phones. The detailed stage setup and the optional relay scenario are in [the demo runbook](../docs/DEMO.md).

## Evidence and assets

The copy was checked against main at `bd687c2`. The two-scan QR instructions follow the main-branch flow documented in the runbook. The offline map meeting preview is on main for both platforms (`53a4d4c`, `5d7367c`; iOS follow-up `bd687c2`). The radar and messaging assets come from [physical iPhone 15 Pro Max captures](../docs/ui-ref/ios/README.md) at iOS 26, using `docs/ui-ref/ios/radar.png` and `messages_compose.png`. They are earlier app captures, so wording on demo phones can differ.
