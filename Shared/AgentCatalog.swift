import Foundation

/// How to route one agent through Flowlight by writing its own settings file, rather than by relaunching it with
/// environment variables. Persisting the proxy into the file the agent reads on every start is what makes routing
/// survive a restart the user did themselves — "always monitor" — instead of lasting only for a relaunched process.
///
/// Only agents whose documentation gives a settings-file way to set the proxy have a recipe. Following each agent's
/// own docs, that is a small set: Claude Code (a JSON `env` block macOS applies to the session), and the editors that
/// take a proxy URL as a JSON key (Cursor and Windsurf use VS Code's `http.proxy`; Zed uses `proxy`). The CLI agents
/// (Codex, Gemini CLI, Aider, Goose, OpenCode, ZCode) and GitHub Copilot document proxy as environment-variable only,
/// so they have no recipe and are routed by relaunching them with an environment instead (see `ProxyRelaunch`).
struct ConfigRecipe: Sendable, Equatable {
    /// The agent's settings file, relative to the user's home directory (e.g. `.claude/settings.json`).
    var homeRelativePath: String
    var shape: Shape

    enum Shape: Sendable, Equatable {
        /// Merge Flowlight's full proxy environment (proxy address *and* CA variables) into a nested `env` object —
        /// the block the agent applies to its process. Claude Code.
        case claudeEnvBlock
        /// Set VS Code's top-level `"http.proxy"` key to the proxy address. These apps trust the system keychain, so
        /// only the address is written; the CA is already trusted. Cursor, Windsurf.
        case vscodeHTTPProxy
        /// Set Zed's top-level `"proxy"` key to the proxy address; CA via the system keychain. Zed.
        case zedProxy
    }

    /// Where to write and what: the container key to nest the values under (nil = the JSON root), and the string
    /// keys/values themselves, resolved for a given proxy address and Flowlight environment.
    func resolve(proxyURL: String, env: [String: String]) -> (container: String?, values: [String: String]) {
        switch shape {
        case .claudeEnvBlock: return ("env", env)
        case .vscodeHTTPProxy: return (nil, ["http.proxy": proxyURL])
        case .zedProxy: return (nil, ["proxy": proxyURL])
        }
    }
}

/// An AI agent or assistant Flowlight recognizes by name.
struct KnownAgent: Sendable, Equatable {
    var name: String
    var vendor: String
    var bundleIDs: Set<String> = []
    var processNames: Set<String> = []
    /// Package coordinates that can identify a CLI when the executable's basename is ambiguous.
    var packageIDs: [String] = []
    var identifiers: [String] { packageIDs + bundleIDs.sorted() + processNames.sorted() }
    var canonicalID: String { identifiers.first ?? name.lowercased() }
    /// A documented settings-file proxy recipe, when supported.
    var configRecipe: ConfigRecipe? = nil
}

/// Recognizes AI agents and LLM API traffic.
///
/// An app counts as an agent when it is a known agent, or when it talks to an LLM API provider
/// (auto-discovered, e.g. a Python or Node script calling api.openai.com). Browsers are excluded
/// from auto-discovery: a person chatting on chatgpt.com is not an autonomous agent.
enum AgentCatalog {
    static let pi = KnownAgent(name: "Pi Coding Agent", vendor: "Earendil Works",
                               packageIDs: ["@earendil-works/pi-coding-agent", "@mariozechner/pi-coding-agent"])
    static let piUserSettings = ".pi/agent/settings.json"
    static let piUserMCPConfig = ".pi/agent/mcp.json"

    static let agents: [KnownAgent] = [
        KnownAgent(name: "Claude", vendor: "Anthropic", bundleIDs: ["com.anthropic.claudefordesktop"]),
        KnownAgent(name: "Claude Code", vendor: "Anthropic", processNames: ["claude", "claude-code"],
                   configRecipe: ConfigRecipe(homeRelativePath: ".claude/settings.json", shape: .claudeEnvBlock)),
        KnownAgent(name: "ChatGPT", vendor: "OpenAI", bundleIDs: ["com.openai.chat"]),
        KnownAgent(name: "Codex", vendor: "OpenAI", processNames: ["codex"]),
        KnownAgent(name: "Cursor", vendor: "Anysphere", bundleIDs: ["com.todesktop.230313mzl4w4u92"], processNames: ["cursor", "cursor-agent"],
                   configRecipe: ConfigRecipe(homeRelativePath: "Library/Application Support/Cursor/User/settings.json", shape: .vscodeHTTPProxy)),
        KnownAgent(name: "Windsurf", vendor: "Codeium", bundleIDs: ["com.exafunction.windsurf"], processNames: ["windsurf"],
                   configRecipe: ConfigRecipe(homeRelativePath: "Library/Application Support/Windsurf/User/settings.json", shape: .vscodeHTTPProxy)),
        KnownAgent(name: "Zed", vendor: "Zed Industries", bundleIDs: ["dev.zed.Zed"],
                   configRecipe: ConfigRecipe(homeRelativePath: ".config/zed/settings.json", shape: .zedProxy)),
        KnownAgent(name: "GitHub Copilot", vendor: "GitHub", processNames: ["copilot", "copilot-language-server"]),
        KnownAgent(name: "Gemini CLI", vendor: "Google", processNames: ["gemini"]),
        KnownAgent(name: "Aider", vendor: "Aider", processNames: ["aider"]),
        KnownAgent(name: "Goose", vendor: "Block", processNames: ["goose"]),
        KnownAgent(name: "OpenCode", vendor: "SST", processNames: ["opencode"]),
        pi,
        KnownAgent(name: "Ollama", vendor: "Ollama", bundleIDs: ["com.electron.ollama"], processNames: ["ollama"]),
        KnownAgent(name: "LM Studio", vendor: "Element Labs", bundleIDs: ["ai.elementlabs.lmstudio"]),
        KnownAgent(name: "Perplexity", vendor: "Perplexity", bundleIDs: ["ai.perplexity.mac"]),
        KnownAgent(name: "ZCode", vendor: "Zhipu AI", processNames: ["zcode"]),
    ]

    /// Hostname suffix → LLM API provider.
    static let providers: [(suffix: String, name: String)] = [
        ("anthropic.com", "Anthropic"), ("claude.ai", "Anthropic"), ("claude.com", "Anthropic"),
        ("openai.com", "OpenAI"), ("chatgpt.com", "OpenAI"), ("oaiusercontent.com", "OpenAI"), ("openai.azure.com", "Azure OpenAI"),
        ("generativelanguage.googleapis.com", "Google Gemini"), ("aiplatform.googleapis.com", "Google Vertex AI"),
        ("gemini.google.com", "Google Gemini"), ("mistral.ai", "Mistral"), ("cohere.ai", "Cohere"), ("cohere.com", "Cohere"),
        ("groq.com", "Groq"), ("together.xyz", "Together AI"), ("together.ai", "Together AI"), ("deepseek.com", "DeepSeek"),
        ("openrouter.ai", "OpenRouter"), ("perplexity.ai", "Perplexity"), ("x.ai", "xAI"), ("fireworks.ai", "Fireworks AI"),
        ("replicate.com", "Replicate"), ("huggingface.co", "Hugging Face"), ("githubcopilot.com", "GitHub Copilot"),
        ("copilot-proxy.githubusercontent.com", "GitHub Copilot"), ("cursor.sh", "Cursor"), ("cursor.com", "Cursor"),
        ("codeium.com", "Codeium"), ("windsurf.com", "Codeium"), ("ollama.com", "Ollama"),
        ("bigmodel.cn", "Zhipu AI"), ("z.ai", "Zhipu AI"), ("chatglm.cn", "Zhipu AI"),
        ("moonshot.cn", "Moonshot (Kimi)"), ("moonshot.ai", "Moonshot (Kimi)"), ("kimi.com", "Moonshot (Kimi)"),
        // Only the DashScope API host: the rest of aliyuncs.com is general Alibaba Cloud (storage included).
        ("dashscope.aliyuncs.com", "Alibaba Qwen"), ("dashscope-intl.aliyuncs.com", "Alibaba Qwen"),
        ("minimax.io", "MiniMax"), ("minimaxi.com", "MiniMax"), ("minimax.chat", "MiniMax"),
        // Meta's AI, named host by host. muse.ai, ai.meta.com and api.llama.com all answer from Meta's own
        // network, so this is one ecosystem rather than three vendors — but meta.com, facebook.com and
        // fbcdn.net stay out of it deliberately: they carry Facebook, Instagram and WhatsApp, and labelling a
        // scroll through Instagram as AI traffic would make the whole column untrustworthy.
        ("muse.ai", "Meta Muse"), ("meta.ai", "Meta AI"), ("ai.meta.com", "Meta AI"),
        ("llama.com", "Meta Llama"), ("llama.developer.meta.com", "Meta Llama"),
    ]

    /// Network owners (AS names) that only serve AI APIs, for traffic seen without a hostname.
    ///
    /// Meta is deliberately absent. Its network carries Facebook, Instagram and WhatsApp as well as its AI, so
    /// matching on the owner would call every one of those an AI provider — which is the opposite of useful on a
    /// screen whose job is telling an agent's traffic from everything else.
    static let providerOwners: [(fragment: String, name: String)] = [("Anthropic", "Anthropic"), ("OpenAI", "OpenAI")]

    static let browsers: Set<String> = [
        "com.google.Chrome", "com.apple.Safari", "org.mozilla.firefox", "company.thebrowser.Browser", "com.microsoft.edgemac",
        "com.brave.Browser", "com.operasoftware.Opera", "com.vivaldi.Vivaldi", "app.zen-browser.zen", "com.kagi.kagimacOS",
    ]

    static func knownAgent(bundleID: String, appName: String) -> KnownAgent? {
        knownAgent(identity: bundleID) ?? knownAgent(identity: appName)
    }

    /// Resolves every stable spelling Flowlight uses for a catalogued agent: display name, bundle identifier, or
    /// process name. Keeping this in the shared catalog lets policy, rule, guardrail, and UI scopes agree that, for
    /// example, `claude` and `claude-code` are the same agent without flattening unrelated discovered clients.
    static func knownAgent(identity value: String) -> KnownAgent? {
        comparisonAgent(identity: value)
    }

    static func sameAgentIdentity(_ lhs: String, _ rhs: String) -> Bool {
        lhs == rhs || identityComparisonKey(lhs) == identityComparisonKey(rhs)
    }

    /// One matching key for policy, inventory, routing, and alert joins. Exact catalog identifiers and display labels
    /// retain their case-sensitive meaning (`Claude` desktop versus the `claude` CLI). A case-insensitive spelling is
    /// accepted only when it identifies one catalog product; uncatalogued identities retain their historic
    /// case-insensitive behavior.
    static func identityComparisonKey(_ value: String) -> String {
        if let agent = comparisonAgent(identity: value) { return "known:\(agent.name)" }
        let matches = caseInsensitiveAgents(identity: value)
        if !matches.isEmpty { return "ambiguous:\(value)" }
        return "custom:\(value.lowercased())"
    }

    private static func comparisonAgent(identity value: String) -> KnownAgent? {
        if let identified = agents.first(where: { agent in
            agent.bundleIDs.contains(value) || agent.processNames.contains(value) || agent.packageIDs.contains(value)
        }) {
            return identified
        }
        if let named = agents.first(where: { $0.name == value }) { return named }
        let matches = caseInsensitiveAgents(identity: value)
        return matches.count == 1 ? matches[0] : nil
    }

    private static func caseInsensitiveAgents(identity value: String) -> [KnownAgent] {
        let identity = value.lowercased()
        return agents.filter { agent in
            agent.name.lowercased() == identity
                || agent.bundleIDs.contains(where: { $0.lowercased() == identity })
                || agent.processNames.contains(where: { $0.lowercased() == identity })
                || agent.packageIDs.contains(identity)
        }
    }

    /// The LLM provider behind a destination, if any.
    static func provider(domain: String, owner: String = "") -> String? {
        let host = domain.lowercased()
        if !host.isEmpty {
            if host.hasPrefix("bedrock-runtime.") || host.hasPrefix("bedrock.") { return "AWS Bedrock" }
            for entry in providers where host == entry.suffix || host.hasSuffix("." + entry.suffix) { return entry.name }
            return nil
        }
        return providerOwners.first { owner.localizedCaseInsensitiveContains($0.fragment) }?.name
    }

    static func isBrowser(_ bundleID: String) -> Bool {
        browsers.contains { bundleID == $0 || bundleID.hasPrefix($0 + ".") }
    }
}
