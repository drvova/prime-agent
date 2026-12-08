(use ./harness)
(import ../src/symbol_index :as si)
(import ../src/tools :as tools)
(import ../src/types :as types)
(import ../src/dsl :as dsl)

(defn defs [lang text]
  (map |[($ :name) ($ :kind) ($ :line)] ((si/parse lang text) :definitions)))

(deftest each-language-names-its-definitions
  (is= [@[["Index" "struct" 1] ["query" "fn" 6] ["CAP" "const" 8] ["say" "macro_rules" 9]]
        @[["LIMIT" "variable" 1] ["Store" "class" 3] ["load" "def" 4]]
        @[["fetchAll" "function" 1] ["Client" "class" 2] ["Options" "interface" 3] ["limit" "const" 4]]
        @[["Server" "type" 3] ["Start" "func" 5] ["main" "func" 9]]
        @[["MAX" "define" 1] ["point" "struct" 2] ["add" "function" 5]]
        @[["run" "defn" 1] ["helper" "defn-" 3] ["limit" "def" 4] ["fs-symbol" "def-tool" 5]]]
       [(defs :rust "pub(crate) struct Index {\n    files: u32,\n}\n\nimpl Index {\n    pub async fn query(&self) {}\n}\nconst CAP: usize = 3;\nmacro_rules! say { () => {} }\nlet x = query();\n")
        (defs :python "LIMIT = 3\n\nclass Store:\n    async def load(self):\n        value = LIMIT\n\nif LIMIT == 3:\n    pass\n")
        (defs :script "export async function fetchAll() {}\nexport default class Client {}\ninterface Options {}\nconst limit = 3;\nfetchAll();\n")
        (defs :go "package main\n\ntype Server struct{}\n\nfunc (s *Server) Start() error {\n\treturn nil\n}\n\nfunc main() {}\n")
        (defs :c "#define MAX 4\nstruct point {\n    int x;\n};\nint add(int a, int b) {\n    return add(a, b);\n}\nint use(void);\n")
        (defs :janet "(defn run [x]\n  (helper x))\n(defn- helper [x] x)\n(def limit 3)\n(def-tool fs-symbol \"doc\" [] 1)\n")]))

(deftest an-outline-spans-each-definition-to-its-end
  (def spans |(map (fn [d] [(d :kind) (d :name) (d :start) (d :end)]) $))
  (is= [@[["struct" "Store" 1 3] ["fn" "load" 6 8] ["const" "CAP" 10 10]]
        @[["class" "Store" 1 6] ["def" "load" 2 3] ["def" "save" 5 6] ["def" "main" 9 10]]
        nil]
       [(spans (si/outline "lib.rs" "pub struct Store {\n    files: u32,\n}\n\nimpl Store {\n    pub fn load() -> Self {\n        Store { files: 0 }\n    }\n}\nconst CAP: usize = 3;\n"))
        (spans (si/outline "store.py" "class Store:\n    def load(self):\n        return 1\n\n    def save(self):\n        pass\n\n\ndef main():\n    Store()\n"))
        (si/outline "notes.txt" "fn not_code() {}\n")]))

(def root (string (os/getenv "TMPDIR" "/tmp") "/pa-symbols-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(os/execute ["mkdir" "-p" (string root "/src") (string root "/ignored")] :p)
(spit (string root "/src/store.rs") "pub struct Store;\n\nimpl Store {\n    pub fn load() -> Store {\n        Store\n    }\n}\n")
(spit (string root "/src/main.rs") "use store::Store;\n\nfn main() {\n    let _ = Store::load();\n}\n")
(spit (string root "/.gitignore") "ignored/\n")
(spit (string root "/ignored/copy.rs") "pub fn load() {}\n")

(def kept @[])
(def ctx {:scope (types/make-scope :cwd root) :kernel @{} :output-store true
          :host-call (fn [call payload] (array/push kept [call (payload :text)]) (string "out:" (length kept)))})
(defn T [tool & args] ((dsl/bind-tool tool ctx) ;args))

(deftest a-query-names-the-definition-its-source-and-references-skipping-ignored-files
  (def r (T si/fs-symbol "load"))
  (is= {:name "load"
        :definitions @[{:path "src/store.rs" :line 4 :kind "fn" :text "pub fn load() -> Store {" :handle "out:1"}]
        :references @[{:path "src/main.rs" :line 4 :text "let _ = Store::load();"}]
        :truncated false
        :text "load: 1 definition, 1 reference\nsrc/store.rs:4 [fn] pub fn load() -> Store { out:1\nsrc/main.rs:4 let _ = Store::load();"}
       r)
  (is= [["output.keep" "    pub fn load() -> Store {\n        Store\n    }\n}"]] (tuple/slice kept)))

(deftest edits-are-seen-at-once-and-references-are-capped
  (spit (string root "/src/main.rs") "use store::Store;\n\nfn main() {\n    let first = Store::load();\n    let again = Store::load();\n}\n")
  (def r (T si/fs-symbol "load" :max-references 1))
  (is= [@[{:path "src/main.rs" :line 4 :text "let first = Store::load();"}] true]
       [(r :references) (r :truncated)])
  (is= 2 (length ((T si/fs-symbol "load") :references))))

(deftest fs-read-outline-lists-definitions
  (is= {:path "src/store.rs" :total-lines 7
        :outline @[{:name "Store" :kind "struct" :start 1 :end 1} {:name "load" :kind "fn" :start 4 :end 6}]
        :text "1-1 struct Store\n4-6 fn load"}
       (T tools/fs-read "src/store.rs" :outline true))
  (throws (T tools/fs-read "notes.txt" :outline true) "fs-read: no outline for notes.txt")
  (throws (T tools/fs-read "src/store.rs" :outline true :start 2) "fs-read: :outline takes no :start or :limit"))

(os/execute ["rm" "-rf" root] :p)
(report)
