# Product Vision

> This document is the single source of truth for what Feeder *is* and what it is *not*. Every agent reads it on every issue. It is human-owned: agents must not modify this file without an explicit user request.

---

## Vision *(REQUIRED)*

Feeder is a native RSS reader for macOS and iPhone that gives one person a calm, beautiful, high-trust reading experience. Every incoming article is classified into the user's own main categories by local or user-chosen cloud intelligence, while strict chronological order is always preserved — the reader trusts that nothing is hidden, reordered, or ranked for them.

---

## Goal *(REQUIRED)*

Help the user read their feeds calmly every day: articles arrive already sorted into their own taxonomy, in strict newest-first order, in an app that feels like Apple built it.

---

## Audience and environment *(REQUIRED)*

This section states the ordinary use of Feeder. The ordinary path of `DOCTRINE.md` → What to build starts from it.

- One person, the owner, uses this product.
- The owner uses one Mac and one iPhone. The owner does not use the two devices at the same time.
- The owner has one iCloud account. Both devices are signed in to it.
- The owner has one Feedbin account.
- The devices are usually online. A period offline is ordinary.
- A sign-out, an account switch, and Start Over are rare.

---

## Core Principles *(REQUIRED)*

- **Chronology is canonical.**
  Timeline order is always canonical timestamp descending, within and across categories. AI processing never changes an article's timeline position.

- **Every article gets exactly one main category.**
  Classification into the user-defined taxonomy is always on (no off-toggle in MVP), with an explicit fallback path when nothing matches. Multi-label assignment is out of scope.

- **Local intelligence, user's choice of engine.**
  Classification runs on Apple Foundation Models (zero-config, fully on-device) or a third-party cloud API with a user-supplied key. Both local and cloud classification are first-class options. The user chooses the provider, including any API gateway that routes the request to a model provider.

- **Keyboard-first on the Mac, touch-first on the iPhone, vanilla on each.**
  On the Mac, every core action is operable from the keyboard alone, with predictable focus and shortcuts discoverable in menus. On the iPhone, every core action is operable by touch, with the same calm, native rules. Each app uses the native components, system colors, and system fonts of its platform — it looks and feels like Apple built it. Accessibility is product quality, not post-processing.

- **Reading comfort over feature count.**
  This is a reader: premium, modern, harmonious, calm. Clear information hierarchy at a glance, good contrast, comfortable font sizes. Fewer, better, polished capabilities; one opinionated way to use it. (Benchmark: Current Reader, https://www.currentreader.app/)

- **Evidence over opinion, reversibly delivered.**
  Key decisions require linked artifacts and gate outcomes (benchmarks, tests, measurements). Work ships in small, reversible milestones with safe rollback as the default.

---

## Product Shape *(REQUIRED)*

1. The user connects their Feedbin account on each device (credentials stored in the Keychain of that device).
2. Feeder syncs subscriptions and full-content articles through the Feedbin API.
3. Feeder classifies each ingested article into exactly one user-defined main category (or the explicit fallback) without changing its timeline position. Both devices use the same folder and category definitions. The device that classifies an article first shares the category with the other device, and the other device uses that category. Both devices show the same category for each article.
4. The user browses category timelines and the unified timeline — always newest first — on the Mac from the sidebar with the keyboard, and on the iPhone by touch.
5. The user reads articles in the article view; read state syncs through Feedbin, so both devices show the same read state after a sync.

---

## Non-Goals & Drift Guardrails *(REQUIRED)*

The product must not become:

- A cross-platform or generic feed client — Feeder runs on macOS and iPhone only, native on each platform; no iPad, visionOS, or watchOS app; no Catalyst-style lowest common denominator.
- A recommendation or engagement product — no algorithmic ranking, popularity sorting, "for you" surfaces, or unread-anxiety mechanics. Chronology only.
- A read-later / knowledge-management system — no highlights, annotations, tagging pipelines, or archive workflows beyond read state.
- A feed-fetching engine — ingest comes from Feedbin only; no built-in crawler or parser farm.

Drift signals to flag when proposing UX, copy, or features — do not:

- reorder, group, or collapse the timeline by anything other than canonical timestamp;
- add modes, toggles, or preference matrices where one opinionated way suffices (including a categorization off-switch);
- add custom chrome, custom controls, or a design language where a standard macOS or iOS component exists;
- add a Mac surface that requires the mouse or is not keyboard-reachable.

If a feature makes the product feel more like a news recommendation app, a social reader, or a read-it-later knowledge base, it is the wrong direction.

---

## Decision Filter *(REQUIRED)*

A proposed change should only be accepted if it clearly supports the core experience.

Ask:

1. Does every ingested article still get exactly one main category assignment (user-defined taxonomy, explicit fallback, always on)?
2. Is timeline order still canonical timestamp descending, with AI processing leaving timeline position unchanged?
3. Does the change keep the app calm and vanilla on each platform — keyboard-operable on the Mac, touch-first on the iPhone (native components, no custom chrome, no new modes)?
4. Is this the smallest polished capability that solves the problem — quality over feature count, one opinionated way, reversible to ship?

If not, it should not be added.

---

## Success Definition *(REQUIRED)*

The product succeeds when the user feels:

- "My articles are already sorted into my categories when I open the app — and I can verify the assignments are right."
- "I trust the timeline: newest first, always, nothing hidden or reordered for me."
- "On the Mac, I can do everything important without touching the mouse."
- "Reading here is calm and comfortable for long sessions — the app feels premium and quiet."

---

## Persistence and Privacy Posture *(REQUIRED)*

- **Persisted on-device:** each device keeps its own store. The store holds synced articles and their feeds; the user's own folders and categories; the category of each article; read state; the sync state that Feeder needs to continue syncing. Feedbin credentials and optional cloud API keys live in the Keychain of each device, never in files. These Keychain items are device-local and do not sync between devices.
- **Transmitted off-device:** Feedbin API traffic (credentials, subscriptions, entries, read-state updates). The feed name, feed site domain, article link domain, article title, content, and category definitions may be sent to a third-party cloud API for classification **only** when the user has selected that provider. Feeder provides the same source fields to local and cloud models. Source metadata excludes full URLs. The selected service may be an API gateway that routes these requests to the selected model provider. Cloud requests carry the API key for the selected service. A model-list request may carry that key, but never article data or category definitions, **only** while the user views classification settings with that cloud provider selected and a key stored. Feedbin credentials and reading history are never sent to classification providers. Apple Foundation Models classification stays fully on-device. An opened article may load its images from the original site, and these requests carry no Feeder data, cookies, or stored website data. Folder and category definitions, and the category assignment of each article, sync between the user's devices through the user's private iCloud. A category assignment carries only the Feedbin entry ID, the publication time of the article, and the category. This sync carries no article title or content, credential, or read state. The iPhone device backup may include the iPhone store. Nothing else leaves the device.
- **Never persisted:** telemetry or analytics data; reading-behavior profiles beyond read state; third-party tracking identifiers; secrets in the repo or in plain-text files.
- **Telemetry / analytics:** none. No crash reporters, no third-party analytics.

---

## Audience & Voice *(OPTIONAL)*

- **Primary audience:** the developer-owner (single-user MVP) — a daily heavy RSS reader who values chronology, keyboard flow on the Mac, and native quality on each platform.
- **Tone:** calm — quiet microcopy, no engagement nudges, no exclamation marks.
