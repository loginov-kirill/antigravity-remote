# Monetization and Distribution

Where the money can come from, in what order, and what has to change in the repo first.
Written 2026-12-30 against `main` at `2b60141`.

## Where the project stands today

| Fact | Value | Why it matters |
| --- | --- | --- |
| Repo | Public, MIT, sole author, 2 stars, 1 fork, 24 days old | Relicensing is still free: there is nobody else's copyright in the tree |
| Code | ~98.6k lines of Swift, ~66.5k lines of TypeScript | A year of work for a team, and the native Watch and notch surfaces have no competitor |
| Apple Developer Program | **Not connected** (`asc_list_apps` -> `pending_account_setup`) | No App Store, no TestFlight, no notarized download. This is the single hard gate |
| Mac apps | Built from source, ad-hoc signed (`codesign --sign -`) | Works for whoever builds it. A *downloaded* ad-hoc bundle is blocked by Gatekeeper |
| iPhone/Watch app | Xcode, 5 targets to sign by hand | On a free personal team the build dies after 7 days. Effectively unusable for anyone who is not a Swift developer |
| Install path | `git clone` + `make install` + Xcode | Every single person who sees a video has to be a Mac developer to get past minute one |

The product is finished. The distribution is not. Nothing is being sold because nothing can
currently be downloaded and opened by a normal person.

## Who actually buys this

People who already pay $100-200 a month for Claude Max or Google AI Ultra and run several agents
at once. They are few, maybe tens of thousands worldwide, and they are the least price-sensitive
software buyers alive. They do not need convincing that agents are worth money; they need the
thing that answers an `ask_question` prompt from a bus in Da Nang.

Competitors in the "drive Claude Code from your phone" niche (Omnara, Happy Coder, Conductor,
Vibe Kanban) are mostly free and mostly a web page in a mobile browser tab. None of them has a
native Watch app, a Live Activity, a notch strip, or Antigravity support. That is the whole pitch,
and it is defensible because it is 98k lines of Swift nobody wants to write.

## The model: free core, paid phone

Keep the Mac HUD, the bridge, Pod and the cloud bridge MIT and free. They are the trust anchor
("no third-party relay carries your prompts" only means something if the code is readable), and
they are what earns GitHub stars and Hacker News front pages.

Sell the thing that is genuinely hard to replace and costs you nothing to run: the iOS and Apple
Watch app.

- Free to download, and fully usable for one paired Mac and one project.
- One non-consumable in-app purchase, **$39**, unlocks unlimited projects, the Watch app,
  Live Activities, Walk-and-Talk voice, and the cloud bridge failover.
- One-time, not a subscription. No churn to manage from a motorbike, no server bill, no refund
  queue, no RevenueCat needed for a single non-consumable (StoreKit 2 is about 200 lines).
- The source stays MIT, so a developer can still build it for free. That is fine. The people who
  would rather pay $39 than configure five signing targets are the people with money.

### What not to do yet

- **Do not sell a hosted cloud bridge.** It directly contradicts the zero-relay promise that makes
  this project trustworthy, and it puts a 24/7 on-call pager on someone who is travelling. The
  `cloud-hetzner` module stays free and self-hosted.
- **Do not relicense to AGPL for dual-licensing.** That model sells to companies with a legal
  department. The buyer here is one developer with an iPhone.
- **Do not build a subscription.** Recurring revenue needs recurring server value. There is none
  here: every byte flows between the buyer's own Mac and their own phone.

## Sequence

### Step 0: turn the build badge green (blocking, and nothing else matters first)

The README's first visual element is a GitHub Actions badge, and it has read **failing** all day.
Every visitor arriving from a video or a Show HN sees a broken build before they read a word of the
pitch. The Python job passes; the Swift job does not.

The cause is not a real bug. CI runs Xcode 16.4 while the Mac runs Xcode 27.2, and the older type
checker gives up on two SwiftUI expressions it considers too big:

- `antigravity-watch/AntigravityRemote/iOSContentView.swift:3905` (`var body` of the composer view)
- `antigravity-watch/AntigravityRemote/iOSContentView.swift:5025` (`var body` of the live chat view)

Both say *"the compiler is unable to type-check this expression in reasonable time"*. The fix is
mechanical and behaviour-preserving: pull the big nested `VStack`/`HStack` branches out of those two
`body` properties into separate computed properties or small `View` structs until the older checker
copes. It has to be verified on CI rather than locally, because the local toolchain compiles both
files happily.

### Step 1: the $99 that unlocks everything (blocked on Kirill)

Join the Apple Developer Program. Without it there is no App Store, no TestFlight, and no
notarized Mac download, which means no distribution channel wider than "clone this and run make".
Every other item below assumes this is done.

Once the account exists, add the ASC API key as described by
`mcp__stores_monetization__asc_list_apps` so releases can be driven from here.

### Step 2: make it openable by a non-developer

1. **One-command install for the Mac side.** `scripts/install.sh`, runnable as a single
   `curl | bash` line, with preflight checks that explain what is missing instead of failing with
   a compiler error. Done, see the README Quick Start.
2. **Notarized DMG, built by CI.** A `release` workflow that signs with Developer ID, notarizes,
   staples, and attaches the DMG to the GitHub release. Needs step 1.
3. **Homebrew cask** pointing at that DMG, so the install line becomes `brew install --cask
   antigravity-hud`.

### Step 3: demo mode (the highest-leverage single feature)

Ship a demo mode in the iOS app: canned conversations, a fake running agent, a fake waiting
question, real UI, no Mac required.

It pays for itself three times.
- **App Store review.** A companion app that does nothing without a paired Mac is the classic
  guideline 4.2 rejection. A reviewer who can open the app and see the whole product never files
  one.
- **Marketing.** Every screenshot, every Reel, every App Store preview video comes out of demo
  mode instead of out of a live session full of private project names.
- **Conversion.** People can feel the app before they decide to install a HUD on their Mac.

### Step 4: TestFlight, then ship

Public TestFlight link first, posted to the audience built in step 5. Collect a month of crash
reports and first-run confusion, fix it, then submit. Paid unlock switches on at 1.0.

### Step 5: the audience, which is the actual bottleneck

2 stars is the number that matters, not the price. The product is already better than the
competition; nobody knows it exists. The content already being shot (travelling, living, building)
is exactly the right vehicle, because the story is not "here is an app", it is "here is how I ship
software from wherever I am".

- The repeatable shot: a question arrives on the Apple Watch, gets answered by voice, the agent
  keeps going, all while walking somewhere that obviously is not an office. That is the whole
  product in nine seconds and no competitor can film it.
- The written version, once, on Hacker News as a Show HN, aimed at the engineering story (kernel
  file-system events instead of polling, zero-QR AES-256-GCM rendezvous, 120Hz native instead of
  a browser tab). That audience buys developer tools and the README is already written for them.
- Sponsorship and affiliate income from a dev-tool audience will realistically outearn the app
  itself for the first year. Price that in: the app is the proof, the audience is the asset.

## Keeping Kirill's setup exactly as it is

Nothing in this plan removes a single personal convenience. The rule is that personal
configuration moves into gitignored local overlays, never into deletions.

| Personal thing | Stays how | 
| --- | --- |
| `make phone-ship` / `phone-ota` / `phone-watch` | Untouched. Still the fastest path to his own iPhone, and still faster than TestFlight |
| `agy-profiles` multi-account routing | Stays. It becomes a documented power feature, not a personal hack |
| His own `~/Projects` convention, HUD hotkeys, voice wake, Cognee and MCP wiring | Untouched. None of it is in the shipped product's path |
| `cloud-hetzner` personal cron list (`personal-cfo`, `vocaai-daily-diagnostics`) | Moves out of the public tree into a local config file read at runtime. Same behaviour on his server, and buyers stop reading his private automation inventory in a public repo |
| The private remote | Keeps carrying anything that should not be public |

One genuine cleanup is worth doing regardless of monetization: `cloud-hetzner/README.md`
currently lists his entire private automation surface (Telegram, Zalo, WhatsApp, personal finance,
travel, customs) in a public repository. It is not a secret leak, but it is both an OpSec smell and
confusing for a buyer trying to understand what the product does.

## Honest numbers

A strong Hacker News day is a few thousand stars. Historically a repo like that converts on the
order of 1-3% of engaged users into a paid unlock, so $39 times a few hundred buyers is somewhere
between $5k and $20k in the first year, not a salary. The compounding asset is the audience and
the proof that the author ships native software alone, which is worth more than the app revenue in
consulting, sponsorship, and leverage.

Plan for that honestly rather than for a hit, and the $99 is still the best trade in the list.
