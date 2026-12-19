# A language server for tests: (omp agent/json.janet tests/fixtures/lsp-server.janet).
# Its language, "toy": `def NAME` defines NAME, any other whole-word NAME refers to it; the
# word `bad` is an error (with a URL line to strip), `meh` a warning. Columns are UTF-16
# (it ignores the client's offer). It asks the client for configuration and a progress
# token after `initialized`, reports progress until the first document opens, applies a
# command's edit through workspace/applyEdit, never answers toy/hold, and reports what it
# heard through toy/state.

(defn send-raw [body]
  (prin "Content-Length: " (length body) "\r\n\r\n" body)
  (flush))
(defn send [message] (send-raw (json-encode (merge {:jsonrpc "2.0"} message))))
(defn respond [id result]
  (send-raw (string "{\"id\":" (json-encode id) ",\"jsonrpc\":\"2.0\",\"result\":" (json-encode result) "}")))

(defn read-message []
  (var size nil)
  (var done false)
  (while (not done)
    (def line (file/read stdin :line))
    (when (nil? line) (os/exit 0))
    (def text (string/trimr (string line) "\r\n"))
    (if (empty? text)
      (set done true)
      (when-let [m (peg/match '(* "Content-Length:" (any " ") (<- :d+)) text)] (set size (scan-number (m 0))))))
  (json-decode (file/read stdin size)))

(def state @{:configuration nil :cancelled @[] :opened @[] :root nil :progress-token nil :client-name nil})
(def overlay @{}) # uri -> {:text :version}

(defn uri-path [uri] (string/slice uri 7))
(defn path-uri [path] (string "file://" path))

(defn toy-files [dir]
  (def out @[])
  (each name (sort (os/dir dir))
    (def path (string dir "/" name))
    (unless (string/has-prefix? "." name)
      (case (os/stat path :mode)
        :directory (array/concat out (toy-files path))
        :file (when (string/has-suffix? ".toy" name) (array/push out path)))))
  out)

# Every document: the files under the root, with open documents' text over them.
(defn documents []
  (def docs @{})
  (each path (toy-files (uri-path (state :root))) (put docs (path-uri path) (slurp path)))
  (eachp [uri document] overlay (put docs uri (document :text)))
  docs)

(defn units [line byte]
  (var n 0)
  (for i 0 (min byte (length line))
    (def b (line i))
    (unless (= 0x80 (band b 0xC0)) (+= n (if (>= b 0xF0) 2 1))))
  n)
(defn byte-at [line column]
  (var n 0)
  (var i 0)
  (while (and (< i (length line)) (< n column))
    (+= n (if (>= (line i) 0xF0) 2 1))
    (++ i)
    (while (and (< i (length line)) (= 0x80 (band (line i) 0xC0))) (++ i)))
  i)

(def word-peg (peg/compile '(any (+ (* ($) (<- (* (+ (range "az" "AZ") "_") (any (+ (range "az" "AZ" "09") "_")))) ($)) 1))))

# [line byte-start byte-end word] of every word in text.
(defn words [text]
  (def out @[])
  (eachp [n line] (string/split "\n" text)
    (each [s w e] (partition 3 (peg/match word-peg line)) (array/push out [n s e w line])))
  out)

(defn range-of [n s e line] {:start {:line n :character (units line s)} :end {:line n :character (units line e)}})

(defn word-at [text position]
  (def line (get (string/split "\n" text) (position :line) ""))
  (def at (byte-at line (position :character)))
  (find (fn [[n s e]] (and (= n (position :line)) (<= s at) (< at (max e (+ s 1))))) (words text)))

(defn definitions []
  (def out @[])
  (eachp [uri text] (documents)
    (def ws (words text))
    (for i 0 (- (length ws) 1)
      (def [n s e w line] (ws i))
      (def next (ws (+ i 1)))
      (when (and (= w "def") (= n (next 0)))
        (array/push out {:uri uri :name (next 3) :line n :range (range-of n (next 1) (next 2) line)
                         :nested (string/has-prefix? " " line)}))))
  (sort-by |[($ :uri) ($ :line)] out))

(defn occurrences [name]
  (def out @[])
  (eachp [uri text] (documents)
    (each [n s e w line] (words text) (when (= w name) (array/push out {:uri uri :range (range-of n s e line)}))))
  (sort-by |[($ :uri) (get-in $ [:range :start :line]) (get-in $ [:range :start :character])] out))

(defn publish [uri]
  (def document (overlay uri))
  (def diagnostics @[])
  (each [n s e w line] (words (document :text))
    (case w
      "bad" (array/push diagnostics {:range (range-of n s e line) :severity 1 :source "toy" :code "E1"
                                     :message "bad word\nfor further information visit https://example.com/E1"})
      "meh" (array/push diagnostics {:range (range-of n s e line) :severity 2 :message "meh word"})))
  (send {:method "textDocument/publishDiagnostics" :params {:uri uri :version (document :version) :diagnostics diagnostics}}))

(defn symbol-target [params]
  (def uri (get-in params [:textDocument :uri]))
  (word-at ((documents) uri) (params :position)))

(var next-id 0)
(defn ask-client [method params] (send {:id (string "srv-" (++ next-id)) :method method :params params}))

(while true
  (def message (read-message))
  (def id (message :id))
  (def params (or (message :params) {}))
  (case (message :method)
    "initialize"
    (do (put state :root (params :rootUri))
      (put state :client-name (get-in params [:capabilities :general :positionEncodings]))
      (respond id {:capabilities {:positionEncoding "utf-16" :textDocumentSync 1 :definitionProvider true
                                  :referencesProvider true :hoverProvider true :documentSymbolProvider true
                                  :renameProvider true :workspaceSymbolProvider true :codeActionProvider true
                                  :executeCommandProvider {:commands ["toy.stamp"]}}
                   :serverInfo {:name "toy" :version "1"}}))
    "initialized"
    (do (ask-client "workspace/configuration" {:items [{:section "toy"} {:section "toy.greeting"} {:section "missing"}]})
      (ask-client "window/workDoneProgress/create" {:token "load"})
      (send {:method "$/progress" :params {:token "load" :value {:kind "begin" :title "Loading" :message "toy files"}}}))
    "workspace/didChangeConfiguration" nil
    "textDocument/didOpen"
    (let [document (params :textDocument)]
      (when (empty? (state :opened))
        (send {:method "$/progress" :params {:token "load" :value {:kind "end"}}}))
      (array/push (state :opened) (document :uri))
      (put overlay (document :uri) @{:text (document :text) :version (document :version)})
      (publish (document :uri)))
    "textDocument/didChange"
    (let [uri (get-in params [:textDocument :uri])]
      (put overlay uri @{:text (get-in params [:contentChanges 0 :text]) :version (get-in params [:textDocument :version])})
      (publish uri))
    "textDocument/didClose" (put overlay (get-in params [:textDocument :uri]) nil)
    "textDocument/definition"
    (let [[n s e w] (or (symbol-target params) [])
          found (filter |(= w ($ :name)) (definitions))]
      (respond id (if (empty? found) nil (map |{:uri ($ :uri) :range ($ :range)} found))))
    "textDocument/references"
    (let [[n s e w] (or (symbol-target params) [])]
      (respond id (if w (occurrences w) [])))
    "textDocument/hover"
    (let [[n s e w] (or (symbol-target params) [])]
      (respond id (when w {:contents {:kind "markdown" :value (string "**" w "**: a toy symbol")}})))
    "textDocument/documentSymbol"
    (let [uri (get-in params [:textDocument :uri])
          out @[]]
      (each d (filter |(= uri ($ :uri)) (definitions))
        (def s @{:name (d :name) :kind (if (d :nested) 13 12) :range (d :range) :selectionRange (d :range) :children @[]})
        (if (and (d :nested) (last out)) (array/push ((last out) :children) s) (array/push out s)))
      (respond id out))
    "workspace/symbol"
    (respond id (seq [d :in (definitions) :when (string/find (params :query) (d :name))]
                  {:name (d :name) :kind 12 :location {:uri (d :uri) :range (d :range)}}))
    "textDocument/rename"
    (let [[n s e w] (or (symbol-target params) [])
          changes @{}]
      (each o (if w (occurrences w) [])
        (unless (changes (o :uri)) (put changes (o :uri) @[]))
        (array/push (changes (o :uri)) {:range (o :range) :newText (params :newName)}))
      (respond id (if w {:changes changes} nil)))
    "textDocument/codeAction"
    (let [uri (get-in params [:textDocument :uri])
          only (get-in params [:context :only])
          bad (filter |(= "bad" ($ :word)) (map (fn [[n s e w line]] {:word w :range (range-of n s e line)}) (words ((documents) uri))))
          fix {:title "Replace bad with good" :kind "quickfix" :isPreferred true
               :edit {:changes {uri (map |{:range ($ :range) :newText "good"} bad)}}}
          stamp {:title "Stamp the file" :kind "source.stamp" :command {:title "Stamp" :command "toy.stamp" :arguments [uri]}}]
      (respond id (cond
                    (nil? only) (if (empty? bad) [] [fix])
                    (= only ["source"]) [stamp]
                    (filter |(string/has-prefix? (only 0) ($ :kind)) [fix stamp]))))
    "workspace/executeCommand"
    (do (ask-client "workspace/applyEdit"
                    {:edit {:changes {((params :arguments) 0) [{:range {:start {:line 0 :character 0} :end {:line 0 :character 0}}
                                                                :newText "stamped\n"}]}}})
      (respond id nil))
    "toy/state" (respond id state)
    "toy/hold" nil
    "$/cancelRequest" (array/push (state :cancelled) (params :id))
    "shutdown" (respond id nil)
    "exit" (os/exit 0)
    nil (cond # answers to this server's requests
          (= id "srv-1") (put state :configuration (message :result))
          (= id "srv-2") (put state :progress-token (if (message :error) "refused" "created")))
    (when id (send {:id id :error {:code -32601 :message (string "Unhandled method " (message :method))}}))))
