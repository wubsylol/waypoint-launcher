# Experimental Friends window

Branch: `experiment/friends-panel`. Mainline and the installed live app are unchanged.
Based on personal mainline 748e79f plus the separately saved social experiment.

The Friends toolbar button beside Account opens one reusable AppKit window.
The library does not change size. The window has search, online/away/busy rows,
game/activity subtitles, a collapsible offline group, a separate unavailable
status group, and refresh on opening, plus a refresh button and explicit snapshot time/partial label.
Monograms and status dots are local drawing, not guessed Blizzard friend avatars.
Unknown public game codes remain marked as other titles. No messaging controls.

The refresh button loads a one-time snapshot when the live connection is
unavailable. It uses the saved Americas WoW login to obtain a temporary
owner-verified App credential, then checks the App session lifecycle and
reads friends and presence. This fallback sends no replacement login,
messages, status publication or subscription.
Close Blizzard games and the official launcher on all devices before refreshing.
Only local conflicting processes can be checked by the app.

Rows stay in memory and are cleared on account change. Previous rows remain
explicitly dated while refreshing or on a normal connection failure. Nothing is
logged, exported or persisted. Core returns private rows only after verified
Destroy acknowledgment and matching callback. Unconfirmed cleanup locks further
refreshes for that run and shows a warning, including after account changes.
Safe pre-creation refusal is shown separately. Normal quit waits for refresh;
closing the Friends window allows the bounded cleanup to finish.

Friends refresh shares the existing sign-in/launch busy state. Updates/downloads
can continue. Visible Friends counts for Dock visibility without causing Settings
notification/login-service reads. The bundle ID remains io.wubs.waypoint-review.
Friends has its own frame key; the library retains its existing frame key.

## Live updates in the Friends window

Opening the pop-out now tries a read-only subscription on a single authenticated
connection. The listener loads the roster, follows friend accounts and their
active game accounts, and applies server updates in memory. It closes on window
close, minimize, app hide, account change, or a game launch from Waypoint. A
dropped connection retains the last confirmed list with its snapshot time.
Reconnect or reopening the window starts a fresh subscription. After a
transport drop on an established feed, Waypoint also retries with delays of
2, 5, and 15 seconds while the window remains open. A server-directed
disconnect or refusal ends automatic retries. The read-only connection
answers server echoes and sends a keepalive after 60 seconds without outgoing
traffic. The log reports connection stages and counts without friend data.

The live listener uses the existing saved-login checks and creates no explicit
desktop presence session. It does not publish the signed-in user's status. If
the server refuses the subscription, the refresh button still offers the
existing one-time snapshot, with its original session cleanup checks. Live
account compatibility and coexistence with the official launcher remain
untested.

## Verification

- Independent source review covered mainline merge, shared sign-in/profile/platform
  preservation, lifecycle safety, account changes, normal quit and Dock policy.
- 394 core tests passed, including native profile/cross-game credentials and social
  identity, bounded sampling, malformed replies and cleanup-gated private rows.
- AppKit build passes. Fictional debug preview verified toolbar -> separate window,
  top-aligned untruncated rows, search by game, offline expansion and close/reopen.
- `--friends-demo` is debug-only and prevents social refresh. Normal builds do not
  populate fictional friends. No real friend list was captured during visual QA.
- Prior local viewer: user confirmed statuses and games look correct. Integrated
  window live refresh has not yet been validated; snapshot coverage, continuous
  updates, reconnect/coexistence and messaging remain unverified.

The bundled experimental build is ad-hoc signed, Apple silicon only, with no
self-update feed. It is separate from ~/Applications/Waypoint.app and retains the
live build's resource/runtime descriptors. It is a debug test build, not a release.

## Game-first artwork refinement

BSAp is identified as the Battle.net mobile app (user-confirmed). Within online
friends, in-game rows lead app-only rows, alphabetically within each group.
A game row hides desktop/mobile client handles, retains its real game titles,
and uses the same AppModel artwork lookup, BannerView strength0.75 and
ProductIconView as Available Games. The game icon is on the right. Missing or
disabled artwork falls back to the existing product-initial tile; refresh of
catalog/artwork revisions redraws the rows. Overwatch uses product code pro,
not installation UID prometheus. The protocol does not distinguish WoW editions,
so WoW uses the existing generic World of Warcraft catalog art.

Repeated online/away/busy text is removed from rows. Color dots, status tooltips
and accessibility labels preserve that information. Offline/unavailable grouping
is unchanged. Game activity appears only on game rows. Client-only rows name the
Battle.net desktop/mobile apps. All existing authentication and cleanup controls
remain unchanged. 84 targeted checks passed, including mobile-handle decoding,
game-first ordering, mixed game/client filtering and Overwatch artwork lookup.

Visual verification of friends.2: synthetic game friends precede client-only
friends; WoW plus desktop/mobile handles displays only WoW; backgrounds and
right-side game icons render correctly using cached Hearthstone/WoW/Diablo IV
artwork. App-only rows have no game artwork or repeated status text. Demo exited
before replacing the experimental output app; real friend data was not captured.

Earlier snapshot refresh-on-open refinement: first open, reopen after closing, deminiaturize, or
show while the app was hidden requests a refresh through the same guarded path.
Repeated toolbar clicks while visible do not duplicate it. No focus observer,
polling timer, queued retry or background refresh is introduced. Game-running
checks still occur before Keychain access and before native connection creation.
The existing dated snapshot stays visible during refresh or normal failure.

The refresh-on-open source change is saved for offline review only. It has not
been live-tested, packaged or deployed after the user's account-safety concern.
The current friends.2 test build remains manual-refresh. Local conflict checks
also use the existing Wine matcher for known installed Windows titles; this does
not detect games on other machines or establish cross-client coexistence. No
claim of Blizzard authorization or account safety follows from functional tests.
