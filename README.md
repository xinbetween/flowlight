<div align="center">

<a href="https://flowlight.xinbetween.com">
  <img src="docs/assets/icon.png" width="112" alt="Flowlight app icon">
</a>

# Flowlight

### See where your AI agents send your data.

Flowlight is a native network monitor for macOS. It traces observed traffic from apps and coding agents through tools,
MCP servers, and gateways to their destinations. History stays in SQLite on your Mac.

[![Latest release](https://img.shields.io/github/v/release/xinbetween/flowlight?label=release)](https://github.com/xinbetween/flowlight/releases/latest)
[![GitHub stars](https://img.shields.io/github/stars/xinbetween/flowlight?style=flat)](https://github.com/xinbetween/flowlight/stargazers)
[![CI](https://github.com/xinbetween/flowlight/actions/workflows/ci.yml/badge.svg)](https://github.com/xinbetween/flowlight/actions/workflows/ci.yml)
![macOS 15+](https://img.shields.io/badge/macOS-15%2B-111?logo=apple)
![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)
[![GPL-3.0](https://img.shields.io/badge/license-GPL--3.0-4a3aa7)](LICENSE)
![No usage telemetry](https://img.shields.io/badge/Usage%20telemetry-none-1baf7a)

[**Download**](https://github.com/xinbetween/flowlight/releases/latest/download/Flowlight.dmg) ·
[Website](https://flowlight.xinbetween.com) ·
[Documentation](https://flowlight.xinbetween.com/docs/) ·
[Privacy](https://flowlight.xinbetween.com/privacy/) ·
[Threat model](https://flowlight.xinbetween.com/threat-model/)

<img src="docs/assets/screenshots/visualize.png" width="920" alt="Flowlight Connections map showing applications, AI agents, gateways, inspection routes, and destinations">

</div>

## Is Flowlight for you?

Flowlight is for people who want a precise answer to a simple question:

> **What is this application—or the agent and tools behind it—talking to?**

It is a good fit when you want to:

- **See application traffic, not an anonymous interface total.** Flowlight attributes observed TCP and UDP activity to
  apps, command-line tools, background services, hostnames, IP owners, ports, protocols, and network channels.
- **Understand agent relationships.** It connects known agents to the tools and MCP servers they start, the local
  gateways they are configured to use, Flowlight's optional inspection proxy, and the final observed destination.
- **Turn evidence into a policy.** Rules, agent allowlists, and signed managed packs can report or refuse connections;
  every row says whether it is enforcing, waiting, reporting only, or unavailable in the current capture mode.
- **Keep the evidence on your Mac.** History lives in a local SQLite database. Flowlight requires no account and has no cloud sync, usage telemetry, or automatic app crash reporting.

Flowlight is a monitor and policy tool for software you choose to run. It is not a sandbox or a defence against an
attacker who already controls the Mac; the [threat model](https://flowlight.xinbetween.com/threat-model/) describes that
boundary precisely.

## Quick start

### 1. Install

With Homebrew:

```sh
brew install --cask xinbetween/tap/flowlight
```

Or download **[Flowlight.dmg](https://github.com/xinbetween/flowlight/releases/latest/download/Flowlight.dmg)**, open it,
and drag Flowlight to Applications. Starting with 0.19.4, the signed and notarized Developer ID DMG is the only installer;
Homebrew uses that same DMG. If you tested the retired Mac App Store or TestFlight build,
[export your traffic History before switching](https://flowlight.xinbetween.com/docs/#switching-from-store).

### 2. Choose how to capture

Launch Flowlight and open **Sources › Collector**:

| Source | Setup | Best for | Tradeoff |
|---|---|---|---|
| **nettop sampler** | None | Trying Flowlight immediately | Can miss a connection that opens and closes between one-second readings |
| **Network Extension** | Approve the content filter in System Settings | Every flow, exact app identity, and blocking | Only one macOS content filter can be active at a time |

The first-run **Name Your Traffic** step can install the optional hostname helper. It reads DNS answers and TLS server
names; packet bodies are not stored.

### 3. Explore safely with demo data

```sh
open /Applications/Flowlight.app --args -FLDemo YES
```

The isolated demo contains synthetic traffic, policies, alerts, AI agents, tool calls, and inspection records. It does
not read your normal Flowlight history.

## Supported AI agents

Flowlight recognizes these clients by stable application or process identity:

**Claude · Claude Code · ChatGPT · Codex · Cursor · Windsurf · Zed · GitHub Copilot · Gemini CLI · Aider · Goose ·
OpenCode · Pi Coding Agent · Ollama · LM Studio · Perplexity · ZCode**

It can also classify a non-browser process that contacts a known LLM API provider. That is a visibility heuristic—not a
claim that the process is autonomous or unsafe. Browsers are excluded so opening a chat website does not turn the browser
into an “agent.”

For supported agent configurations, Flowlight can name local MCP servers and show configured proxy or model-gateway
relationships. Capture-time process evidence keeps child tools such as `curl`, `git`, or `npm` attached to the agent that
started them instead of inventing relationships later from names alone.

## How it fits together

[Open the animated architecture diagram](https://flowlight.xinbetween.com/docs/architecture/) to follow each path from capture to the Mac app.

```mermaid
flowchart TD
    C[nettop sampler or approved Network Extension] -->|per-second batches| A[Normalize traffic and attribute child tools]
    A -->|current rates| V[Live]
    A -->|retained traffic and refusals| D[(Local SQLite)]
    D -->|scoped traffic and route context| H[History · Connections · AI Agents]
    D -->|traffic baselines and refusals| L[Alerts]
    P[Policies] -.->|eligible enabled rules| C
    P -.->|eligible request and response controls| X[Local Inspect proxy]
    C -->|recorded decisions| P
    R[Explicitly routed apps] -.->|opt-in HTTP or HTTPS| X
    X -->|retains exchanges| I[Inspect]
    X -->|records policy effects| P
    F[Approved local agent recordings] -->|indexed metadata and on-demand excerpts| S[AI Agents · Sessions · Replay]
    S -.->|nearby traffic| H
    S -.->|nearby or verified exchange| I
    Q[Ask] -->|model requests bounded local queries| D
    N[Collector state and optional device signals] -->|coverage and device evidence| U[Sources]
    G[Local config and version evidence plus signed catalog] -->|local checks| J[Advisories]

    classDef source fill:#e8f3ff,stroke:#1d76bb,color:#172032
    classDef processing fill:#fff3df,stroke:#a45f00,color:#172032
    classDef storage fill:#e4f5ed,stroke:#087f5d,color:#172032
    classDef view fill:#f0ebfb,stroke:#4a3aa7,color:#172032
    class C,R,F,N,G source
    class A,X processing
    class D storage
    class V,H,L,P,I,S,Q,U,J view
```

Observed traffic is counted once. Process lineage, configured gateways, and verified proxy hops explain the route.
Replay’s nearby links provide time context. A verified provider tool reference can identify a specific Inspect exchange.

Two capture engines feed the same storage and UI model:

| | **nettop sampler** | **Network Extension** |
|---|---|---|
| Attribution | Process and app metadata | Audit token and signing identity |
| Hostnames | DNS/TLS helper, reverse DNS, optional IP owner | SNI, HTTP host, DNS, optional IP owner |
| Short-lived flows | May be missed between samples | Observed when the connection is opened |
| Byte counts | Running-counter deltas for surviving flows | Filter statistics |
| Blocking | Observe only | Can refuse before connection establishment |

History rolls from seconds into minute, hour, and day tables so long ranges stay responsive.

## What it does

### Connections you can explain

The Connections map has ordinary Traffic and focused AI activity modes. Cards preserve exact underlying members for
History, Inspect, and Policies navigation while grouping busy graphs into readable application and destination families.
Configured gateway and proxy support legs stay distinct from observed traffic, and unrelated localhost services remain
visible.

<table>
<tr>
<td width="50%"><img src="docs/assets/screenshots/live.png" alt="Live application traffic in Flowlight"></td>
<td width="50%"><img src="docs/assets/screenshots/agents.png" alt="Flowlight AI Agents inventory"></td>
</tr>
<tr>
<td align="center"><sub>Live: application, destination, protocol, and current rate</sub></td>
<td align="center"><sub>AI Agents: providers, tools, destinations, and explainable risk</sub></td>
</tr>
</table>

### Agent tools, MCP servers, and allowlists

Flowlight walks capture-time process lineage back to the nearest proved agent. A child process appears as a tool or named
MCP server under that agent, with its own exact destinations. Per-agent allowlists can warn on anything outside the list,
or refuse it when the Network Extension is healthy. AI-provider traffic and local-network traffic remain explicit in the
policy model.

Recognized signals include sensitive protocols, unfamiliar destinations, raw-IP traffic, large uploads, and activity
while you are away. Every alert names the evidence and threshold that caused it.

### Agent and Software Advisories

**Agent** checks supported configuration files for settings worth reviewing, such as broad tool permissions or disabled
approval prompts. Each finding shows the affected setting, its severity, and a suggested action. Scanning runs locally
without executing configured tools.

**Software** inventories apps, executables, and packages, then compares observed versions with a signed advisory catalog.
You can see how Flowlight identified a version, which sources it checked, and where the evidence was incomplete.

<table>
<tr>
<td width="50%"><img src="docs/assets/screenshots/advisories-agent.png" alt="Agent Advisories dashboard showing findings from sample agent settings"></td>
<td width="50%"><img src="docs/assets/screenshots/advisories-software.png" alt="Software Advisories dashboard showing sample software versions and catalog matches"></td>
</tr>
</table>

[See both Advisories views on the website](https://flowlight.xinbetween.com/#advisories).

### Policies that say what they can enforce

**Policies** brings together network rules, agent allowlists, managed packs, guardrails, mocks, and request rewrites. The
three network inventories are collapsible, retain their expansion state, and summarize enforcing, reporting, waiting,
and review-needed items while collapsed.

- The most specific matching rule wins; an equally specific block beats an allow.
- Rules can be permanent, temporary, session-bound, or scheduled.
- Global **Pause Blocking** and scoped allow-once actions remain visible escape hatches.
- New installs select three signed official packs for every app: Balanced Advertising, Privacy and telemetry, and
  Cross-site tracking. Aggressive Advertising remains opt-in, and upgrades keep existing choices and exceptions.
  Blocking requires the Network Extension, and changed pack content requires review before it can enforce.
- Collection endpoints can be blocked without making analytics dashboards, login, billing, or administration disappear.

### Optional HTTPS inspection

Inspection is off by default. When enabled, Flowlight runs a loopback proxy with a certificate authority created on your
Mac and records supported HTTP requests routed through it.

It can show headers, structured bodies, timing, model/tool declarations, tool calls, MCP traffic, and the request caused
by a tool call. Known credential header values are never stored. Applications with certificate pinning may reject
inspection and are not silently described as inspected.

Inspection also powers:

- **Guardrails** that remove refused tools from supported model requests or return protocol-shaped MCP errors.
- **Mock responses** for a chosen host, path, and method without sending that request to the origin.
- **Request rules and rewrites** with explicit scope and effect provenance.

<img src="docs/assets/screenshots/inspect.png" width="920" alt="Flowlight Inspect view showing decrypted requests and a tool call linked to network activity">

### History, reports, and “Worth a look”

Choose ranges from 15 minutes through all retained history, pan or resize the native time navigator, switch among app,
destination, and IP breakdowns, and export CSV. “Worth a look” compares applications in the selected report and surfaces
unusual destination counts, unnamed hosts, generated-looking names, upload imbalance, and uncommon protocols without
labelling them malicious.

<table>
<tr>
<td width="50%"><img src="docs/assets/screenshots/reports.png" alt="Flowlight History report with traffic charts"></td>
<td width="50%"><img src="docs/assets/screenshots/alerts.png" alt="Flowlight explainable alerts"></td>
</tr>
<tr>
<td align="center"><sub>History: ranges, groupings, charts, and exact drill-down</sub></td>
<td align="center"><sub>Alerts: evidence and remediation per application</sub></td>
</tr>
</table>

### Ask without handing over the database

Ask questions such as “What did Claude Code upload yesterday?” or “Which application contacted a new destination?” The
model receives a fixed set of bounded, read-only query tools—not SQL and not the history database. Flowlight executes each
query locally and shows the query and result beneath the answer.

Use an on-device model, a local Ollama/LM Studio/llama.cpp endpoint, or your own Anthropic, OpenAI, Gemini, or compatible
API key. Remote use is disclosed before the request leaves the Mac, and keys live in the login Keychain.

### Channels beyond ordinary internet traffic

Every flow records whether it used ordinary IP, peer-to-peer Wi-Fi, loopback, or a tunnel. Sources can also report camera
activity without opening a capture session or reading frames, Bluetooth connection state without pretending to know
per-app bytes, and attached USB/external-storage state without inventing throughput macOS does not expose.

### Save History as CSV

Use History's export control to save a CSV file to a location you choose.

Flowlight 0.18.13 removes automatic collector export. Earlier builds with export enabled can still send traffic rollups
and alerts to their configured collector.

### Also

- **Focus mode** filters every screen and menu-bar rate to chosen applications or destinations without changing storage.
- **Background mode** keeps capture running from the menu bar with the Dock icon hidden.
- **Filter updates** use the embedded filter’s version and build. Developer ID app-only releases can keep that identity
  unchanged. When the running identity differs, enforcement fails open and Flowlight offers reinstall or restart guidance.
- **108 protocols in 13 families** cover web, email, transfer, remote access, DNS, tunnels, databases, messaging,
  voice/video, peer-to-peer, and more.
- **Local ownership lookup** can name public-IP networks; it is independently switchable and never sends private IPs.

## Documentation

<table>
<tr>
<td><strong>Use Flowlight</strong></td>
<td><a href="https://flowlight.xinbetween.com/docs/">Product documentation</a></td>
<td>Capture, inspection, policies, agents, Advisories, Ask, and troubleshooting</td>
</tr>
<tr>
<td><strong>Monitor Claude Code</strong></td>
<td><a href="https://flowlight.xinbetween.com/for/claude-code/">Claude Code monitoring guide</a></td>
<td>Agent destinations, exact attribution, and optional HTTPS inspection</td>
</tr>
<tr>
<td><strong>Understand the boundary</strong></td>
<td><a href="https://flowlight.xinbetween.com/threat-model/">Threat model</a></td>
<td>What Flowlight can defend, what it cannot, and why</td>
</tr>
<tr>
<td><strong>Build and release</strong></td>
<td><a href="docs/DEVELOPMENT.md">Developer guide</a></td>
<td>Architecture, project generation, signing, CI, and release mechanics</td>
</tr>
<tr>
<td><strong>Contribute</strong></td>
<td><a href="CONTRIBUTING.md">Contribution guide</a></td>
<td>Setup, branch discipline, tests, review, and release boundaries</td>
</tr>
<tr>
<td><strong>Report a vulnerability</strong></td>
<td><a href="SECURITY.md">Security policy</a></td>
<td>Supported versions and private reporting</td>
</tr>
</table>

### Build from source

```sh
brew install xcodegen  # project regeneration supports 2.46.0 and 2.47.0
git clone https://github.com/xinbetween/flowlight.git
cd flowlight
scripts/check_xcode_project.sh --write
scripts/check_xcode_project.sh
scripts/build-local.sh
open build/Build/Products/Release/Flowlight.app
```

Requirements are macOS 15 or later and Xcode 16 or later. Use `scripts/build-dmg.sh` to package a local disk image.
The protected Network Extension entitlement requires a Developer ID build with Apple's provisioning profiles.

## Privacy

Flowlight has no account, usage telemetry, product analytics, or automatic app crash reporting. The app does not upload
its traffic database. Traffic history, alert evidence, agent attribution, configuration
inventory, and optional inspection records stay in Flowlight's local database.

Flowlight makes ordinary network requests for features including app updates, signed catalogs, network lookups, and Ask.

- Flowlight can check GitHub for updates and download them when requested.
- Managed packs can check a fixed HTTPS catalog source.
- Software Advisories can fetch a separate signed catalog when you refresh manually or enable automatic refresh. Matching stays on your Mac.
- The sampler uses your configured DNS resolver for reverse DNS. Public-IP owner lookup can query Team Cymru DNS and never sends private addresses.
- Ask can send your question and bounded query results to the hosted model provider or compatible endpoint you configure.

The privacy page lists what each request sends and when. Packet capture stores DNS answers and TLS server
names, not packet bodies. HTTPS inspection is separate, explicit, scoped, and removable. Read the full
[privacy explanation](https://flowlight.xinbetween.com/privacy/) and
[threat model](https://flowlight.xinbetween.com/threat-model/).

## Roadmap

Shipped:

- [x] Application-aware Traffic and AI relationship maps with exact drill-down and accessible list presentation (0.16.0)
- [x] Native time navigation, atomic graph loading, and persistent filter visibility (0.17.0)
- [x] Explainable agent inventory, durable alert triage, responsive layouts, and hardened release provenance (0.17.9)
- [x] Optional HTTPS inspection ([introduced in 0.18.0](https://github.com/xinbetween/flowlight/releases/tag/v0.18.0))
- [x] Per-agent allowlists, Network Extension blocking, ordinary rules, managed packs, guardrails, mocks, rewrites,
  Focus, Ask, local model support, and manual History CSV export

Planned, in order:

- **1.0 — Relate off-network agent actions to network evidence.** The long-term goal is to explain a sequence such as
  “this agent read a sensitive file, then sent data to a new destination,” subject to Apple's Endpoint Security
  entitlement review and a substantially stricter local data budget. It is not planned as a generic CPU or resource
  monitor.

Later, with no committed version: investigate Linux capture with eBPF/nfnetlink and Windows capture with WFP/ETW while
keeping the local storage, protocol, attribution, and policy semantics portable.

## Community

Issues, discussions, and pull requests are welcome. Adding a known agent, provider, or protocol is usually a small source
change plus a focused test; larger work should start with an issue so product and privacy boundaries are explicit.

- [Open an issue](https://github.com/xinbetween/flowlight/issues)
- [Read the contribution guide](CONTRIBUTING.md)
- [Review recent releases](https://flowlight.xinbetween.com/releases/)
- Star the repository if Flowlight is useful—it helps other people find an independent macOS network monitor.

### Release workflow

Published software follows this sequence:

```text
release branch → reviewed green PR → immutable tag → signed preparation → publish exact bytes → verify on a Mac → merge
```

`main` represents publicly released source. Release branches are rebased, never refreshed by merging `main`; tags never
move; and a bad immutable release becomes the next patch version. The full signed-release and evidence contract is in
[CONTRIBUTING.md](CONTRIBUTING.md#branches-and-releases) and
[docs/DEVELOPMENT.md](docs/DEVELOPMENT.md#release-branches).

## License

Flowlight is free software under the [GNU General Public License v3.0](LICENSE). You may use, study, share, and modify it;
if you distribute a modified version, you must release its source under the same license.

Flowlight is not affiliated with Apple or with any AI provider or agent named here. Product names are trademarks of
their respective owners.
