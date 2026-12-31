# Quota Finch

Quota Finch is a macOS menu bar app that shows how much of your AI quota is left, for Claude, Codex and
Antigravity. Click the finch in the menu bar for each provider's windows, when each resets, and whether the last read
worked.

![Quota Finch's popover, with the quota left for Claude, Codex and Antigravity as percentages and bars.](docs/images/quota-finch-popover.png)

**Shared as is.** The author built Quota Finch for their own use and shares it as it is. There is no support. Pull
requests are not reviewed. Claude is tested on a Max account only, and Codex on Max and Plus. On another plan the app
may show a failure where you expect numbers.

## What it does differently

**It never starts a Claude session.** Claude's five-hour window starts at your first use. A tool that reads usage by
running `claude` starts a session, and so opens a window at whatever time the tool polls. Quota Finch reads the usage
figures over HTTP with the sign-in that Claude already stored.

**It never touches your sign-in.** It only reads what each provider's own app has stored. It never renews or replaces
a token.

**An honest number, or an honest failure.** When a read fails, the app withdraws its numbers and says which kind of
failure it was. It rejects a reply that does not match what the provider is known to send, rather than guess.

## When a limit runs low

The finch in the menu bar gets a badge when a five-hour window has 15% or less left, and when any window is used up.
It dims when a provider that is switched on and has read before has no current reading.

A notification says when a window has 15% or less left, weekly windows included, and again when it is used up. Each
comes once per reset cycle. Settings → General → Notifications turns them off.

## Quota left against time left

A bar whose window resets at a fixed time carries a short upright mark. The mark shows how much of the window's time is
left, on the same scale as the fill. At the start of a window it sits at the right end. It moves left as the reset
comes closer. When the fill reaches past the mark, you have more quota left than time. VoiceOver and the bar's tooltip
give the same figure in words, such as "40% of the window's time left".

A Codex window that nobody has used yet has not started, so Codex moves its reset forward on every read. The app shows
that window as waiting for use, with no reset time and no mark. Now and then a read still misses such a window and
shows it with a reset time and a mark, as if it had started.

## How each provider is read

**Claude.** Choose the source in Settings. From Claude Code, the app reads the `Claude Code-credentials` keychain item
and asks Anthropic's usage endpoint. From Claude Desktop, a small helper inside the app reads the session that Claude
Desktop keeps on this Mac and asks claude.ai. Either way, you must be signed in to that Claude app.

**Codex.** The app reads `~/.codex/auth.json`, which `codex login` writes, and asks ChatGPT's usage endpoint.

**Antigravity.** The app finds the port of the Antigravity language server that is already running and asks it for the
quota summary over loopback. When the editor is closed, it can start its own `agy` language server to ask instead. You
need the Antigravity editor running, or the `agy` CLI installed and signed in.

**Tokens.** The Tokens view counts the tokens that Claude Code, Codex and Antigravity used on this Mac, from each tool's
own logs. It reads only local files and sends nothing over the network.

## Install the download

The download runs on Apple silicon Macs only, with macOS 14 or later.

1. Download `Quota-Finch-<version>-arm64.zip` and its `.sha256` file from the release.
2. Check the zip: `shasum -a 256 -c Quota-Finch-<version>-arm64.zip.sha256`.
3. Unzip it, move `Quota Finch.app` to Applications, and open it.

The app is signed with a Developer ID and notarised by Apple. On its first run it adds itself to Login Items.
Settings → General → Open at login turns that off.

## Build from source

Building needs macOS 14 or later, Xcode 26 or later, and a code-signing certificate in your keychain. `build.sh` never
signs ad hoc. `security find-identity -v -p codesigning` lists the identities you have.

```
SIGN_IDENTITY="<your identity>" ./install.sh
```

`install.sh` builds the app, puts it in `~/Applications` and starts it. You can also put the identity on the first line
of a file named `.sign-identity.local` in the repository folder, which git ignores. `./build.sh` builds without
installing. `./uninstall.sh` removes an app that `install.sh` installed.

## Uninstall the download

1. In Settings → General, turn off Open at login.
2. Quit the app from the gear menu.
3. Move `Quota Finch.app` to the Bin.
4. If you want to remove its data too, delete the folder
   `~/Library/Application Support/dev.markma.quota-finch/` and run `defaults delete dev.markma.quota-finch`.

## Credit

[CodexBar](https://github.com/steipete/CodexBar), by Peter Steinberger, reads these providers and many more, with more
features. Quota Finch is narrower and stricter. It borrows from CodexBar how Antigravity's port is found without a
subprocess, and which way each provider's numbers run, remaining or used.

Codex's session logs are zstd-compressed. The Tokens view decodes them with the zstd 1.5.7 decoder from
[facebook/zstd](https://github.com/facebook/zstd), vendored in [`Sources/CZstd/`](Sources/CZstd/) with its
[licence](Sources/CZstd/LICENSE).

## More of my work

[markma.dev](https://markma.dev)

## Licence

MIT. See [LICENSE](LICENSE).
