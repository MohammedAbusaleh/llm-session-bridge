# Claude Session Bridge (Windows, desktop app)

A tray icon for switching between your Claude accounts in one click. Your **Code tab sidebar and history stay the same** in every account.

- **Shared sessions:** every account sees the same local Code sessions (copied at each switch and every 7 minutes).
- **One-click switching:** sign in with Google once per account. After that, click the tray icon and pick an account. Claude restarts in that account in a few seconds, with no sign-in screen.

## Setup (once)

1. Quit Claude completely: tray icon (bottom-right) → **Quit**.
2. Double-click **`Install.cmd`**. It backs up, copies the sessions into every account folder and adds the **Claude Accounts** tray icon near the clock. (If you don't see it, check the **^** overflow arrow and drag it out.)
3. For **each** account:
   - Sign in to it in Claude the normal way. This is the last time you'll need to.
   - Click the Claude Accounts tray icon → **Save current account...** → type a name (`Personal`, `Team`...). Claude restarts once.

### One login with several organizations

If your personal and team plans use the **same email**, Claude treats them as one account with two organizations.
Save each one separately:
1. In Claude, pick the organization (for example Team) from Claude's account menu. Click the tray icon → **Save current account as...** → `Team`.
2. Pick the other organization in Claude. Click the tray icon → **Save current account as...** → `Personal`.

The tray works out which organization Claude is in from the usage checks Claude records in `plan-usage-history.json`.
If you change organization inside Claude yourself, the check mark follows after Claude's next usage check (it checks right away when you switch).
Entries that share a login share its sign-in tokens, so when one is refreshed, they're all updated.

## Tray menu

```
Signed in as Team
──────────────
  Personal
✓ Team
  Personal2
──────────────
Save current account as...
Update saved sign-in for Team
Rename saved account        ▸
Remove saved account        ▸
──────────────
Connectors                  ▸
Open Claude
Session sharing status
Open backups folder
──────────────
Quit tray icon
```

- Click an account to switch to it. Clicking the account you're already in just opens Claude.
- Double-click the icon to open Claude.
- The icon shows the current account's initials in its own color (Claude's logo when you're on an account that isn't saved).
- **Always show this icon on the taskbar** keeps it next to the network and volume icons, instead of behind the **^** arrow. Windows lists it as "Windows PowerShell" in Settings > Personalization > Taskbar > Other system tray icons, because PowerShell is what runs it.
- Notifications come from **Claude Accounts** (person logo) and show the account's badge. The connector question has buttons. These use a `claudeaccounts:` link that only acts on connectors the tool has seen in your own accounts, so links from anywhere else are refused.
- If Claude still asks you to sign in after a switch, the tray tells you. Sign in once; it's saved when you switch away.
- The icon starts by itself when you sign in to Windows. If you quit it, start it again from Start → **Claude Accounts**.
- A brand-new account you sign in to gets your sessions at the next copy (tray switch or the 7-minute timer).

## Files

| File | What it does |
|---|---|
| `Install.cmd` | Copies sessions across accounts and installs the tray icon. |
| `Status.cmd` | Lists each account folder and its session count, and flags any leftover link. |
| `Uninstall.cmd` | Removes the tray icon. Each account keeps its own copy of all sessions. |
| `ClaudeSessionBridge.ps1` | Does the work. Commands: `install`, `status`, `repair`, `sync`, `uninstall`, `save <Name>`, `switch <Name>`, `accounts`, `rename <Old> <New>`, `forget <Name>`, `connectors`, `share-connector <Name> <Url>`, `keep-connector <Name> <Url>`, `tray`. |
| `ClaudeAccountsTray.ps1` | The tray icon. It runs `ClaudeSessionBridge.ps1` hidden for each action. |

Installed copies live in `%LOCALAPPDATA%\ClaudeSessionBridge\`, so you can move or delete this download folder after installing.

## How it works

**Sessions.** The desktop app keeps each sidebar entry in one folder per account and organization, under
`%LOCALAPPDATA%\Claude-Data\claude_<id>\claude-code-sessions\<account>\<org>\`. The chat transcripts live in
`%USERPROFILE%\.claude\projects`, which all accounts already share. The tool keeps those folders in step by copying:

- **When you switch from the tray:** Claude is closed, so the tool merges every folder into one pool
  (`%LOCALAPPDATA%\ClaudeSessionBridge\pool`) and copies the result into every folder. The newest copy of each session wins.
  Deleted and archived states carry over.
- **Every 7 minutes while Claude is open:** the same merge, but the result is copied only into the folders Claude
  is *not* using, so the tool never writes where Claude is saving. If it can't tell which folder Claude has open,
  it leaves every folder of that login alone.

Switching from the tray is always fully up to date. Switching organization inside Claude (for example Pro to Team) should
show chats up to about 7 minutes old, but that path has not been tested yet.

Earlier versions linked every folder to the pool (a junction). Since Claude's December 2026 update, Claude refuses to save
into a linked folder, so sessions made while linked disappeared after a restart. The tool now turns any leftover link back
into a real folder by itself.

**Old sessions with no transcript are hidden.** That means none of the session's transcript files exist anymore (usually removed by Claude Code's 30-day cleanup) and it has been idle for 2+ days. Such sessions are left out of the shared sidebar, and a copy is kept in `backups\<date>\hidden-no-transcript\`.

**Accounts.** The app keeps its sign-in in `config.json` (the `oauth:*` entries) and in its cookie and storage files.
Windows encrypts them for your user on this PC. Saving an account copies exactly those, and switching puts another account's copy back.
Nothing is decrypted, and the saved copies only work for your Windows user on this PC. Before each switch, the account you're
leaving is saved again, so its sign-in stays fresh.

## Good to know

- **Switching restarts Claude** (it takes a few seconds). Any session that's running stops, as it would if you quit.
- **Claude is closed the way Windows closes apps before an update**, so it saves its sign-in to disk first. (Forcing it closed loses a sign-in made in the last moments, and then the saved copy no longer works.) If Claude ever doesn't respond, the tool forces it closed as a last resort.
- **If an account ever shows the sign-in screen** (the session expired or you signed out on the web), sign in once, then choose **Update saved sign-in** in the tray.
- **Cloud and remote sessions** are stored on Anthropic's servers per account. They can't be shared this way.
- **Connectors (MCP) added on claude.ai belong to each account** and live on Anthropic's servers, so they don't follow you. Plugins and MCP servers installed on this PC are shared by every account. See *Connectors* below.

## Connectors

The same service can be added to Claude in two ways:

| | Stored | Follows you between accounts? |
|---|---|---|
| **Connector** (added on claude.ai / Settings → Connectors) | in that Claude account, on Anthropic's servers | No |
| **MCP server on this PC** (plugin, or `claude mcp add --scope user`) | on your computer | Yes (Code tab) |

The tray learns which connectors each account uses. It reads the session records Claude writes, plus the per-account history kept from before the install. It skips Anthropic's built-ins and anything a plugin or your PC already provides. When you switch to an account that doesn't have a connector you just used, it asks **once**:

> *ClickUp is only connected in Personal. Click to choose…*

- **Add to all accounts:** adds it on this PC (`claude mcp add --scope user --transport http …`). In a Code session, type `/mcp` and sign in to the service once.
- **Keep only in <account>:** for things meant for one account, like a work tool. You won't be asked again.
- **Ask later:** you'll be asked again after the tray restarts.

You can change your mind any time in the tray menu → **Connectors**. Sharing only affects the Code tab; Claude's Chat tab always uses each account's own connectors.
- **A brand-new account** shows your sessions after one restart of Claude.
- **A future app update could change these file layouts.** If that happens, run `Uninstall.cmd`; your backups are in `%LOCALAPPDATA%\ClaudeSessionBridge\backups\`.
