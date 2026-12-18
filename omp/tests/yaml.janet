# The YAML reader (agent/yaml.janet) on the shapes OMP's config.yml and models.yml use.

(def models-yml ``
# OMP models.yml
providers:
  local-llm:
    baseUrl: "http://127.0.0.1:8080/v1"   # a comment after a value
    apiKey: LOCAL_LLM_KEY
    api: openai-completions
    headers:
      X-Team: 'core''s'
    models:
      - id: qwen3-coder
        name: Qwen3 Coder
        reasoning: true
        input: [text, image]
        cost: {input: 0.5, output: 1.5, cacheRead: 0, cacheWrite: 0}
        contextWindow: 131072
        maxTokens: 8192
      - id: small
  anthropic:
    baseUrl: https://proxy.example.com/anthropic
``)

(def doc (yaml-parse models-yml))
(def local (get-in doc ["providers" "local-llm"]))
(assert (= "http://127.0.0.1:8080/v1" (local "baseUrl")))
(assert (= "LOCAL_LLM_KEY" (local "apiKey")))
(assert (= "core's" (get-in local ["headers" "X-Team"])))
(def m0 (get-in local ["models" 0]))
(assert (= "qwen3-coder" (m0 "id")))
(assert (= "Qwen3 Coder" (m0 "name")))
(assert (= true (m0 "reasoning")))
(assert (deep= @["text" "image"] (m0 "input")))
(assert (= 0.5 (get-in m0 ["cost" "input"])))
(assert (= 131072 (m0 "contextWindow")))
(assert (= "small" (get-in local ["models" 1 "id"])))
(assert (= "https://proxy.example.com/anthropic" (get-in doc ["providers" "anthropic" "baseUrl"])))

# Scalars, nesting, sequences at the key's indentation, block scalars, anchors, merges.
(def config (yaml-parse ``
---
theme: dark
compaction:
  enabled: false
  thresholdPercent: 85.5
  keep: ~
retries: 0x10
negative: -3
version: 1.2.3
quoted: "tab\there \u00e9 \"q\" # not a comment"
empty:
list:
- one
- "two"
-   - nested
    - pair
- key: value
  other: 2
- [a, {b: c, d: [1, 2]}, 'e, f']
flow: {x: 1,
       y: [2,
           3]}
literal: |
  line one
    indented
  line three
folded: >-
  folded
  text

  new paragraph
base: &base
  a: 1
  b: 2
derived:
  <<: *base
  b: 3
alias: *base
"quoted key": yes
...
ignored: true
``))
(assert (= "dark" (config "theme")))
(assert (= false (get-in config ["compaction" "enabled"])))
(assert (= 85.5 (get-in config ["compaction" "thresholdPercent"])))
(assert (not (has-key? (config "compaction") "keep")) "null values are absent")
(assert (= 16 (config "retries")))
(assert (= -3 (config "negative")))
(assert (= "1.2.3" (config "version")))
(assert (= "tab\there \xC3\xA9 \"q\" # not a comment" (config "quoted")))
(assert (nil? (config "empty")))
(def l (config "list"))
(assert (= "one" (l 0)))
(assert (= "two" (l 1)))
(assert (deep= @["nested" "pair"] (l 2)))
(assert (deep= @{"key" "value" "other" 2} (l 3)))
(assert (deep= @["a" @{"b" "c" "d" @[1 2]} "e, f"] (l 4)))
(assert (deep= @{"x" 1 "y" @[2 3]} (config "flow")))
(assert (= "line one\n  indented\nline three\n" (config "literal")))
(assert (= "folded text\nnew paragraph" (config "folded")))
(assert (deep= @{"a" 1 "b" 3} (config "derived")))
(assert (deep= @{"a" 1 "b" 2} (config "alias")))
(assert (= "yes" (config "quoted key")) "YAML 1.2: yes is a string")
(assert (nil? (config "ignored")) "text after ... is not read")

# Errors name the line; nothing is guessed.
(defn yaml-error [text] (try (do (yaml-parse text) nil) ([err] err)))
(assert (string/find "line 2" (yaml-error "a: 1\na: 2")) "duplicate keys")
(assert (yaml-error "a: \"open") "unterminated quoted string")
(assert (yaml-error "a: [1, 2") "unterminated flow collection")
(assert (yaml-error "a: !!str 1") "tags")
(assert (yaml-error "a:\n  b: 1\n c: 2") "bad indentation")
(assert (nil? (yaml-parse "")))
(assert (nil? (yaml-parse "# only a comment\n")))
(assert (deep= @["x"] (yaml-parse "- x\n")))
