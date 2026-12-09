(use ./harness)
(import ../src/std/toml :as toml)
(import ../src/std/glob :as glob)

(deftest toml-reads-the-shipped-model-prompts-map
  (is= {"rule" [{"match" ["glm-5.3*"] "files" ["bash-over-subprocess.md"]}
                {"match" ["*glm*" "*deepseek*" "*qwen*" "muse-*"] "files" ["tool-use-enforcement.md"]}
                {"match" ["*glm*" "*deepseek*" "*qwen*" "muse-*" "*kimi*" "*minimax*" "*mimo*" "*mistral*"]
                 "files" ["execution-discipline.md"]}]}
       (toml/decode (slurp "src/prompts/layers/model_prompts.toml"))))

(deftest toml-values
  (is= {"a" 1000 "b" "x\ty\xC3\xA9" "c" `lit\` "d" "line1 cont" "e" [1 2 3] "f" {"g" {"h" true}}
        "t" {"x" {"y" 1 "z" ["a"]} "sub" {"q" 31 "r" math/-inf "s" "1979-05-27T07:32:00Z" "u" 350}}
        "arr" [{"n" 1} {"n" 2}] "m" "a'b\n"}
       (toml/decode `
a = 1_000
b = "x\ty\u00e9"
c = 'lit\'
d = """
line1 \
   cont"""
e = [1, 2,
 # a comment
 3,]
f.g.h = true
m = '''
a'b
'''
[t]
x = {y = 1, z = [ "a" ]}
[[arr]]
n = 1
[[arr]]
n = 2
[t.sub]
q = 0x1f
r = -inf
s = 1979-05-27T07:32:00Z
u = 3.5e2
`)))

(deftest toml-errors-name-the-line
  (throws (toml/decode "a = 1\na = 2") "line 2: duplicate key \"a\"")
  (throws (toml/decode "[a]\n[a]") "line 2: table \"a\" is already defined")
  (throws (toml/decode "x = 1\n[rule]\nmatch = [\"x\"\n") "line 4: expected ',' or ']'")
  (throws (toml/decode "a = 1 b = 2") "expected the end of the line")
  (throws (toml/decode "a = \"\\q\"") "invalid escape"))

(deftest glob-separators-and-recursion
  (def cases [["*glm*" "z-ai/glm-5" false] ["*glm*" "glm-5" true]
              ["src/**/*.janet" "src/a/b.janet" true] ["src/**/*.janet" "src/b.janet" true]
              ["**/x.md" "x.md" true] ["**/x.md" "a/b/x.md" true] ["a/**" "a/b/c" true] ["a/**" "a" false]
              ["*.md" "a/b.md" false] ["?" "/" false] ["[!a]b" "cb" true] ["[!a]b" "ab" false]
              ["{foo,ba[rz]}.md" "baz.md" true] ["a\\*" "a*" true] ["a\\*" "ab" false]])
  (is= (map |($ 2) cases) (map |(glob/match? ($ 0) ($ 1)) cases))
  (is (glob/match? "glm-5.3*" "GLM-5.3-x" :case-insensitive true))
  (is (not (glob/match? "glm-5.3*" "GLM-5.3-x")))
  (throws (glob/match? "[ab" "a") "unclosed '['"))

(report)
