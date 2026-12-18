#!/usr/bin/env python3
"""Generates omp/agent/cells/omp-catalog.janet and omp/catalog_bindings.odin from OMP's catalog.

    python3 omp/tools/gen-catalog.py /path/to/oh-my-pi

Run offline; both outputs are checked in. Sources (oh-my-pi, packages/catalog):
  src/models.json                      the compact bundled catalog (decoded as
                                       src/model-catalog-format.ts decodes it)
  src/compat/rules/providers/*.kdl     per provider: default-model, env, base-url

Covered: every provider row whose api is one of the four wire protocols spoken here
(openai-completions and OpenRouter's chat variant, openai-responses incl. azure where
the endpoint is concrete and the Codex dialect, anthropic-messages, google-generative-ai).
A dialect of a protocol becomes the provider's protocol :options (API_OPTIONS). Skipped:
other apis (bedrock, cursor, vertex, ...), endpoints with placeholders (<account>,
{location}, .invalid) and providers without an API-key variable or that need a token
exchange (OAUTH_ONLY). Compat flags are projected onto the closed vocabulary the
protocols implement (COMPAT_KEYS) and interned, like thinking configs.
"""
import json
import math
import os
import re
import subprocess
import sys

PROTOCOLS = {
    "openai-completions": "openai-chat",
    "openrouter": "openai-chat",
    "openai-responses": "openai-responses",
    "azure-openai-responses": "openai-responses",
    "openai-codex-responses": "openai-responses",
    "anthropic-messages": "anthropic-messages",
    "google-generative-ai": "gemini",
}

# Protocol options of an api spoken as a dialect of a protocol (agent/protocols/*.janet).
API_OPTIONS = {"openai-codex-responses": {"codex": True}}

# Hosted web search groundings (catalog `web-search`) a protocol here runs, by the protocol
# of the model's lane: Anthropic's server tool on Messages, OpenAI's on Responses (not the
# Codex dialect, whose `codex` grounding is a separate engine).
WEB_SEARCH = {"anthropic": "anthropic-messages", "openai": "openai-responses"}

# Providers whose env credential is not an API key the endpoint accepts as is. (openai-codex's
# OAuth access token is: it goes as a bearer with headers derived natively from its claims.)
OAUTH_ONLY = {"github-copilot", "gitlab-duo", "xai-oauth", "qwen-portal"}

# The compat flags each protocol module implements (OMP name -> kebab keyword).
CHAT_KEYS = [
    "maxTokensField", "supportsDeveloperRole", "supportsStore", "supportsUsageInStreaming",
    "supportsStrictMode", "thinkingFormat", "reasoningDisableMode", "reasoningEffortMap",
    "supportsReasoningEffort", "omitReasoningEffort", "supportsReasoningParams",
    "reasoningContentField", "requiresReasoningContentForToolCalls",
    "requiresReasoningContentForAllAssistantTurns", "requiresToolResultName",
    "requiresMistralToolIds", "usesOpenAIToolCallIdLimit", "supportsSamplingParams",
    "zaiPreservedThinking", "thinkingKeep", "qwenTemplateReasoningEffort",
    "qwenPreserveThinking", "requiresAssistantAfterToolResult", "cacheControlFormat",
]
RESPONSES_KEYS = [
    "supportsDeveloperRole", "reasoningEffortMap", "reasoningDisableMode",
    "supportsReasoningEffort", "omitReasoningEffort", "includeEncryptedReasoning",
    "supportsReasoningSummary", "storeResponses", "supportsSamplingParams",
    "reasoningSummaryDefault",
]
ANTHROPIC_KEYS = [
    "disableAdaptiveThinking", "requiresThinkingEnabled", "supportsEagerToolInputStreaming",
    "supportsSamplingParams", "supportsBetweenToolsThinking", "disabledThinking",
    # Claude Code's OAuth beta profile (OMP buildClaudeCodeBetas) and cache TTL.
    "supportsContextManagement", "supportsPerMessageEffort", "supportsMidConversationToolChanges",
    "supportsTurnScopedSystem", "supportsThinkingBindingControls", "supportsLongCacheRetention",
]
GEMINI_KEYS = [
    "supportsFunctionPartId", "multimodalFunctionResponse", "requiresSkipThoughtSignature",
    "requiresSkipThoughtSignatureOnFirstFunctionCall",
]
COMPAT_KEYS = {"openai-chat": CHAT_KEYS, "openai-responses": RESPONSES_KEYS,
               "anthropic-messages": ANTHROPIC_KEYS, "gemini": GEMINI_KEYS}
# String-valued flags whose values are a closed vocabulary: keywords in Janet.
ENUM_KEYS = {"thinkingFormat", "reasoningDisableMode", "disabledThinking", "cacheControlFormat",
             "reasoningSummaryDefault"}
THINKING_KEYS = ["mode", "efforts", "effortMap", "effortBudgets", "requiresEffort",
                 "defaultLevel", "supportsDisplay", "suppressWhenOff", "effortRouting"]
PLACEHOLDER = re.compile(r"[<>{}]|\.invalid\b")


def kebab(name):
    return re.sub(r"(?<=[a-z0-9])([A-Z])", r"-\1", name.replace("OpenAI", "Openai")).lower()


def decode_catalog(path):
    data = json.load(open(path))
    keys, shapes, nodes = data["keys"], data["booleanShapes"], data["nodes"]
    missing = object()

    def fill(node, out):
        props = node[1]
        for i in range(0, len(props), 2):
            value = decode(props[i + 1])
            if value is not missing:
                out[keys[props[i]]] = value
        for i, key in enumerate(shapes[node[2]]):
            out[keys[key]] = bool((node[3][i >> 5] >> (i % 32)) & 1)
        return out

    def decode(value):
        if not isinstance(value, list):
            return value
        if value[0] == -1:
            return missing
        node = nodes[value[0]]
        return [decode(x) for x in node[1]] if node[0] == 1 else fill(node, {})

    bases = {api: decode(v) for api, v in data["compat"]}
    providers = {}
    for provider, constants, rows in data["providers"]:
        common = decode(constants)
        models = {}
        for row in rows:
            model = {"id": row[0], **common}
            fill(nodes[row[1][0]], model)
            if len(row) > 2:
                removed, changed = row[2]
                compat = dict(bases[model["api"]])
                for key in removed:
                    compat.pop(keys[key], None)
                compat.update(decode(changed))
                model["compat"] = compat
            models[row[0]] = model
        providers[provider] = models
    return providers


def strip_comment(line):
    out, quoted = [], False
    for i, ch in enumerate(line):
        if ch == '"' and (i == 0 or line[i - 1] != "\\"):
            quoted = not quoted
        if not quoted and line[i:i + 2] == "//":
            break
        out.append(ch)
    return "".join(out)


def provider_rules(rules_dir):
    """default-model, env and base-url: the provider node's direct children."""
    out = {}
    for name in sorted(os.listdir(rules_dir)):
        if not name.endswith(".kdl"):
            continue
        provider, depth = None, 0
        for raw in open(os.path.join(rules_dir, name)):
            line = strip_comment(raw).strip()
            if not line:
                continue
            if depth == 0:
                m = re.match(r'provider\s+"([^"]+)"', line)
                provider = m.group(1) if m else None
                entry = out.setdefault(provider, {}) if provider else None
            elif depth == 1 and provider:
                words = re.findall(r'"((?:[^"\\]|\\.)*)"', line)
                head = line.split()[0]
                if head == "default-model" and words:
                    entry["default"] = words[0]
                elif head == "env":
                    entry["env"] = words
                elif head == "base-url" and words:
                    entry["base-url"] = words[0]
            unquoted = re.sub(r'"(?:[^"\\]|\\.)*"', '""', line)
            depth += unquoted.count("{") - unquoted.count("}")
    return out


def number(x):
    if isinstance(x, bool) or not isinstance(x, (int, float)):
        raise ValueError(x)
    if isinstance(x, float):
        if x == int(x):
            return str(int(x))
        return ("%.6g" % x)
    return str(x)


def jdn(value):
    """Janet data notation for JSON-like values (strings, numbers, bools, lists, dicts)."""
    if value is None:
        return "nil"
    if value is True:
        return "true"
    if value is False:
        return "false"
    if isinstance(value, Kw):
        return ":" + value.name
    if isinstance(value, str):
        return json.dumps(value, ensure_ascii=False)
    if isinstance(value, (int, float)):
        return number(value)
    if isinstance(value, (list, tuple)):
        return "[" + " ".join(jdn(v) for v in value) + "]"
    if isinstance(value, dict):
        return "{" + " ".join(jdn(k) + " " + jdn(v) for k, v in value.items()) + "}"
    raise TypeError(value)


class Kw:
    def __init__(self, name):
        self.name = name

    def __eq__(self, other):
        return isinstance(other, Kw) and other.name == self.name

    def __hash__(self):
        return hash(("kw", self.name))


def kw_map(m, value=lambda v: v):
    return {Kw(k): value(v) for k, v in sorted(m.items())}


def project_compat(protocol, compat):
    out = {}
    for key in COMPAT_KEYS[protocol]:
        if key not in (compat or {}):
            continue
        v = compat[key]
        if key == "reasoningEffortMap":
            if v:
                out[Kw(kebab(key))] = kw_map(v)
        elif key in ENUM_KEYS:
            out[Kw(kebab(key))] = Kw(v)
        elif isinstance(v, (bool, str, int)):
            out[Kw(kebab(key))] = v
    return out


def wire_id(model_id, mode):
    dotted = re.compile(r"(?<=\d)\.(?=\d)")
    if mode == "fireworks":
        base = model_id[len("accounts/fireworks/models/"):] if model_id.startswith("accounts/fireworks/models/") else model_id
        return "accounts/fireworks/models/" + dotted.sub("p", base)
    if mode == "firepass":
        base = model_id[len("accounts/fireworks/routers/"):] if model_id.startswith("accounts/fireworks/routers/") else model_id
        return "accounts/fireworks/routers/" + dotted.sub("p", base)
    if mode == "cline-pass":
        return model_id if model_id.startswith("cline-pass/") else "cline-pass/" + model_id
    return model_id


def project_thinking(thinking, mode):
    if not thinking:
        return None
    out = {}
    for key in THINKING_KEYS:
        if key not in thinking:
            continue
        v = thinking[key]
        if key == "mode" or key == "defaultLevel":
            out[Kw(kebab(key))] = Kw(v)
        elif key == "efforts":
            out[Kw("efforts")] = [Kw(e) for e in v]
        elif key == "effortMap":
            out[Kw("effort-map")] = kw_map(v, Kw)
        elif key == "effortBudgets":
            out[Kw("budgets")] = kw_map(v)
        elif key == "effortRouting":
            out[Kw("routing")] = kw_map(v, lambda i: wire_id(i, mode))
        elif isinstance(v, bool):
            out[Kw(kebab(key))] = v
    return out


class Interner:
    def __init__(self):
        self.items, self.index = [], {}

    def add(self, value):
        if value is None:
            return None
        key = jdn(value)
        if key not in self.index:
            self.index[key] = len(self.items)
            self.items.append(value)
        return self.index[key]


def origin(url):
    m = re.match(r"(https?)://([^/:]+)(?::(\d+))?", url)
    scheme, host, port = m.group(1), m.group(2).lower(), m.group(3)
    default = "443" if scheme == "https" else "80"
    return "%s://%s" % (scheme, host) if (port or default) == default else "%s://%s:%s" % (scheme, host, port)


def main():
    ref = sys.argv[1] if len(sys.argv) > 1 else "/workspace/omp-ref"
    here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    catalog = decode_catalog(os.path.join(ref, "packages/catalog/src/models.json"))
    rules = provider_rules(os.path.join(ref, "packages/catalog/src/compat/rules/providers"))
    try:
        rev = subprocess.run(["git", "-C", ref, "rev-parse", "--short=12", "HEAD"],
                             capture_output=True, text=True).stdout.strip() or "unknown"
    except OSError:
        rev = "unknown"

    compats, thinkings = Interner(), Interner()
    providers, skipped, bindings = [], [], {}
    for pid in sorted(catalog):
        rule = rules.get(pid, {})
        env = rule.get("env") or []
        if pid in OAUTH_ONLY or not env:
            skipped.append((pid, "no API-key variable" if not env else "token exchange / OAuth"))
            continue
        models = [m for m in catalog[pid].values()
                  if m.get("api") in PROTOCOLS and isinstance(m.get("baseUrl"), str)
                  and re.match(r"https://[^/]", m["baseUrl"])
                  and not PLACEHOLDER.search(m["baseUrl"])]
        if not models:
            skipped.append((pid, "no model on a supported wire protocol"))
            continue
        lanes = {}
        for m in models:
            lane = (PROTOCOLS[m["api"]], m["baseUrl"].rstrip("/"))
            lanes[lane] = lanes.get(lane, 0) + 1
        ordered = sorted(lanes, key=lambda l: (-lanes[l], l))
        primary = ordered[0]
        extra = ordered[1:]
        # Provider default compat: the most common projected set of the primary lane.
        counts = {}
        for m in models:
            if (PROTOCOLS[m["api"]], m["baseUrl"].rstrip("/")) == primary and m.get("compat"):
                c = compats.add(project_compat(primary[0], m["compat"]))
                counts[c] = counts.get(c, 0) + 1
        default_compat = max(sorted(counts), key=lambda c: counts[c]) if counts else None
        rows = []
        for m in sorted(models, key=lambda m: m["id"]):
            lane = (PROTOCOLS[m["api"]], m["baseUrl"].rstrip("/"))
            mode = (m.get("compat") or {}).get("wireModelIdMode")
            flags = (1 if m.get("reasoning") else 0) | (2 if "image" in (m.get("input") or []) else 0)
            cost = m.get("cost") or {}
            prices = [cost.get(k, 0) for k in ("input", "output", "cacheRead", "cacheWrite")]
            prices = prices if cost and all(isinstance(p, (int, float)) and p >= 0 and math.isfinite(p) for p in prices) else None
            compat = compats.add(project_compat(lane[0], m.get("compat"))) if m.get("compat") else None
            row = [m["id"], m.get("name") if m.get("name") != m["id"] else None,
                   m.get("contextWindow") if isinstance(m.get("contextWindow"), int) and m["contextWindow"] > 0 else None,
                   m.get("maxTokens") if isinstance(m.get("maxTokens"), int) and m["maxTokens"] > 0 else None,
                   flags, prices, thinkings.add(project_thinking(m.get("thinking"), mode)),
                   None if compat == default_compat else compat,
                   ordered.index(lane) if lane != primary else None]
            wire = wire_id(m.get("requestModelId") or m["id"], mode)
            if wire != m["id"]:
                row.append(wire)
            while row and row[-1] is None:
                row.pop()
            rows.append(row)
        entry = {Kw("id"): pid, Kw("protocol"): Kw(primary[0]), Kw("endpoint"): primary[1],
                 Kw("env"): env}
        if rule.get("default"):
            entry[Kw("default")] = rule["default"]
        if default_compat is not None:
            entry[Kw("compat")] = default_compat
        apis = {m["api"] for m in models if (PROTOCOLS[m["api"]], m["baseUrl"].rstrip("/")) == primary}
        options = [API_OPTIONS[a] for a in sorted(apis) if a in API_OPTIONS]
        if options:
            entry[Kw("options")] = kw_map(options[0])
        if extra:
            entry[Kw("lanes")] = [[Kw(p), e] for p, e in extra]
        # Hosted search: [[grounding swap-model? [model ids]] ...] for groundings spoken here.
        groups = {}
        for m in sorted(models, key=lambda m: m["id"]):
            g = m.get("webSearch")
            if WEB_SEARCH.get(g) != PROTOCOLS[m["api"]] or m["api"] in API_OPTIONS:
                continue
            groups.setdefault((g, m.get("webSearchModel")), []).append(m["id"])
        if groups:
            entry[Kw("web-search")] = [[g, swap, ids] for (g, swap), ids in sorted(groups.items(), key=lambda kv: (kv[0][0], kv[0][1] or ""))]
        entry[Kw("models")] = rows
        providers.append(entry)
        for _, endpoint in ordered:
            for name in env:
                bindings.setdefault(name, set()).add(origin(endpoint))

    out_path = os.path.join(here, "agent/cells/omp-catalog.janet")
    with open(out_path, "w") as f:
        f.write("# Generated by omp/tools/gen-catalog.py from oh-my-pi %s (packages/catalog); do not edit.\n" % rev)
        f.write("# Rows: [id name? context max-output flags(1 reasoning, 2 image) cost? thinking? compat? lane? wire-id?]\n")
        f.write("# cost [input output cache-read cache-write] $/M; thinking and compat index the interned lists;\n")
        f.write("# a row without compat uses its provider's :compat; lane indexes :lanes + 1 (0 = the provider's own).\n")
        f.write("# :web-search [[grounding swap-model ids] ...]: models with hosted web search (OMP web-search, web-search-model).\n")
        f.write("# Quoted data, loaded as a module (agent/MODULES), so workers and images carry it too.\n")
        f.write("(def omp-catalog-data\n '{:source %s\n" % jdn("oh-my-pi " + rev))
        f.write(" :compat [\n")
        for c in compats.items:
            f.write("  %s\n" % jdn(c))
        f.write(" ]\n :thinking [\n")
        for t in thinkings.items:
            f.write("  %s\n" % jdn(t))
        f.write(" ]\n :providers [\n")
        for p in providers:
            models = p.pop(Kw("models"))
            head = jdn(p)[:-1]
            f.write("  %s :models [\n" % head)
            for row in models:
                f.write("   %s\n" % jdn(row))
            f.write("  ]}\n")
        f.write(" ]\n :skipped %s})\n" % jdn([[p, r] for p, r in skipped]))

    odin_path = os.path.join(here, "catalog_bindings.odin")
    with open(odin_path, "w") as f:
        f.write("package main\n\n")
        f.write("// Generated by omp/tools/gen-catalog.py from oh-my-pi %s; do not edit.\n" % rev)
        f.write("// Each provider key variable OMP's catalog declares (rules/providers/*.kdl `env`), bound to\n")
        f.write("// the origins of the endpoints of the providers declaring it (credentials.odin).\n")
        f.write("CATALOG_BINDINGS := [?][2]string {\n")
        for name in sorted(bindings):
            for o in sorted(bindings[name]):
                f.write('\t{"%s", "%s"},\n' % (name, o))
        f.write("}\n")
    print("providers %d, compat sets %d, thinking configs %d, skipped %d" %
          (len(providers), len(compats.items), len(thinkings.items), len(skipped)), file=sys.stderr)


if __name__ == "__main__":
    main()
