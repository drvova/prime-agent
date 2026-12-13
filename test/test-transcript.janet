# The transcript format, its tree, the navigation and fork rules, the
# display transcript, the usage scan and the saved-session catalog.
(use ./harness)
(import ../src/std/json :as json)
(import ../src/log :as log)
(import ../src/session :as session)
(import ../src/transcript :as transcript)
(import ../src/navigation :as navigation)
(import ../src/display_transcript :as display)
(import ../src/attach :as attach)
(import ../src/engine/digest :as digest)
(import ../src/usage_scan :as usage-scan)
(import ../src/catalog :as catalog)
(import ../src/compaction :as compaction)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-transcript-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn- rows-of [text] (transcript/rows (transcript/split-lines text)))

(def- assistant-a1
  `{"type":"message","id":"a1","parentId":"u1","timestamp":"2024-01-01T00:00:02.000Z","message":{"role":"assistant","content":[{"type":"text","text":"one"},{"type":"toolCall","id":"c1","name":"eval","arguments":{"code":"(+ 1 2)"}}],"api":"anthropic-messages","provider":"anthropic","model":"claude-x","usage":{"input":10,"output":1,"cacheRead":0,"cacheWrite":0,"totalTokens":11,"cost":{"input":10,"output":1,"cacheRead":0,"cacheWrite":0,"total":11}},"stopReason":"toolUse","timestamp":1704067202000}}`)

(def- chain
  (string `{"type":"session","id":"s","timestamp":"2024-01-01T00:00:00.000Z","cwd":"/w","version":3}` "\n"
          `{"type":"message","id":"u1","parentId":null,"timestamp":"2024-01-01T00:00:01.000Z","message":{"role":"user","content":[{"type":"text","text":"hi"}],"timestamp":1704067201000}}` "\n"
          assistant-a1 "\n"
          `{"type":"message","id":"r1","parentId":"a1","timestamp":"2024-01-01T00:00:03.000Z","message":{"role":"toolResult","toolCallId":"c1","toolName":"eval","content":[{"type":"text","text":"3"}],"isError":false,"timestamp":0}}` "\n"
          `{"type":"thinking_level_change","id":"t1","parentId":"r1","timestamp":"2024-01-01T00:00:04.000Z","thinkingLevel":"high"}` "\n"
          `{"type":"model_change","id":"m1","parentId":"t1","timestamp":"2024-01-01T00:00:05.000Z","provider":"openai","modelId":"gpt-x"}`))

(deftest lines-keep-their-bytes
  (is= @["a\n" "\n" "b\r\n" "c"] (transcript/split-lines "a\n\nb\r\nc"))
  (is= @["a\n"] (transcript/split-lines "a\n"))
  (is= @[nil nil {:type "x"}] (map transcript/parse-row ["\n" "{bad\n" " {\"type\":\"x\"} \n"])))

(deftest the-context-walks-the-parent-chain
  (def rows (rows-of chain))
  (is= "s" ((transcript/header rows) :id))
  (is= "m1" (transcript/leaf rows))
  (is= [{:role :user :text "hi" :entry-id "u1"}
        {:role :assistant :entry-id "a1" :text "one" :calls [{:id "c1" :code "(+ 1 2)"}] :model "claude-x"
         :usage {:input 10 :output 1}}
        {:role :tool :id "c1" :text "3" :entry-id "r1"}]
       (tuple/slice (transcript/context rows))))

(deftest a-compaction-folds-summary-first
  (def rows (rows-of `
{"type":"session","id":"s","timestamp":"2024-01-01T00:00:00.000Z","cwd":"/w","version":3}
{"type":"message","id":"u1","parentId":null,"timestamp":"2024-01-01T00:00:01.000Z","message":{"role":"user","content":"old","timestamp":0}}
{"type":"message","id":"u2","parentId":"u1","timestamp":"2024-01-01T00:00:02.000Z","message":{"role":"user","content":"kept","timestamp":0}}
{"type":"compaction","id":"c1","parentId":"u2","timestamp":"2024-01-01T00:00:03.000Z","summary":"the story so far","firstKeptEntryId":"u2","tokensBefore":1234}
{"type":"message","id":"u3","parentId":"c1","timestamp":"2024-01-01T00:00:04.000Z","message":{"role":"user","content":"after","timestamp":0}}
`))
  (is= @[(string compaction/summary-prefix "the story so far") "kept" "after"]
       (map |($ :text) (transcript/context rows))))

(defn- digest-row [id parent body]
  (string `{"type":"custom_message","id":"` id `","parentId":` parent `,"timestamp":"2024-01-01T00:00:00.000Z","customType":"harness_digest","content":"[harness-digest]\n\n` body `\n</harness_state>","display":false,"details":{"digest":"` body `","stateFingerprint":"fp-` body `"}}`))

(defn- digests-of [messages] (keep |(get-in $ [:details :digest]) messages))

(deftest only-the-newest-harness-digest-rides-the-context
  # Two digests: the older is a regenerable copy. The same holds behind a
  # compaction that kept both and has no snapshot of its own.
  (def rows (rows-of (string `{"type":"session","id":"s","timestamp":"2024-01-01T00:00:00.000Z","cwd":"/w","version":3}` "\n"
                             `{"type":"message","id":"u1","parentId":null,"timestamp":"2024-01-01T00:00:01.000Z","message":{"role":"user","content":"hello","timestamp":0}}` "\n"
                             (digest-row "d1" `"u1"` "digest-a") "\n"
                             `{"type":"message","id":"m2","parentId":"d1","timestamp":"2024-01-01T00:00:03.000Z","message":{"role":"user","content":"reply","timestamp":0}}` "\n"
                             (digest-row "d2" `"m2"` "digest-b") "\n"
                             `{"type":"compaction","id":"c1","parentId":"d2","timestamp":"2024-01-01T00:00:04.000Z","summary":"so far","firstKeptEntryId":"d1","tokensBefore":1}` "\n")))
  (is= [@["digest-b"] 3] [(digests-of (transcript/context rows "d2")) (length (transcript/context rows "d2"))])
  (is= [@["digest-b"] 3] [(digests-of (transcript/context rows)) (length (transcript/context rows))]))

(deftest a-compactions-digest-snapshot-yields-only-to-a-later-digest
  (def head (string `{"type":"session","id":"s","timestamp":"2024-01-01T00:00:00.000Z","cwd":"/w","version":3}` "\n"
                    (digest-row "d1" "null" "retained") "\n"
                    `{"type":"compaction","id":"c1","parentId":"d1","timestamp":"2024-01-01T00:00:03.000Z","summary":"so far","firstKeptEntryId":"d1","tokensBefore":1,"harnessDigest":"snapshot","harnessStateFingerprint":"fp-snapshot"}` "\n"))
  # The snapshot is newest: no digest row rides, the summary opens with it
  # and carries its fingerprint, which a delivery compares against.
  (def context (transcript/context (rows-of head)))
  (is= [{:role :user :compaction true :entry-id "c1" :details {:stateFingerprint "fp-snapshot"}
         :text (string digest/prefix "snapshot" digest/suffix "\n\n" compaction/summary-prefix "so far")}]
       (tuple/slice context))
  (is= "fp-snapshot" (digest/latest-fingerprint context))
  # A digest after the compaction outranks the snapshot.
  (def later (transcript/context (rows-of (string head (digest-row "d2" `"c1"` "newest") "\n"))))
  (is= [(string compaction/summary-prefix "so far") @["newest"]]
       [((first later) :text) (digests-of later)]))

(deftest navigation-lands-by-the-targets-kind
  (def user {:type "message" :id "u" :parentId "p"
             :message {:role "user" :content [{:type "text" :text "a"} {:type "image"} {:type "text" :text "b"}]}})
  (def custom {:type "custom_message" :id "c" :parentId "u" :content [{:type "image"}]})
  (def reply {:type "message" :id "r" :parentId "c" :message {:role "assistant" :content "x"}})
  (is= @[{:leaf "p" :text "ab"} {:leaf "u"} {:leaf "r"}] (map navigation/navigation-point [user custom reply])))

(deftest the-fork-list-and-fork-points
  (def row (fn [id role text] {:type "message" :id id :parentId "p" :message {:role role :content text}}))
  (def rows [(row "u1" "user" "first prompt") (row "a1" "assistant" "answer")
             (row "u2" "user" "") (row "u3" "user" "second prompt")])
  (is= [{:entryId "u1" :text "first prompt"} {:entryId "u3" :text "second prompt"}]
       (tuple/slice (navigation/fork-messages rows)))
  (is= [{:leaf "p" :selected-text "first prompt"} {:leaf "a1"}]
       [(navigation/fork-point (rows 0) nil) (navigation/fork-point (rows 1) "at")])
  (throws (navigation/fork-point (rows 1) nil) "Invalid entry ID for forking")
  (throws (navigation/fork-point nil "at") "Invalid entry ID for forking"))

(deftest the-copy-text-is-the-newest-assistant-text
  (def rows (rows-of (string `{"type":"message","id":"a0","parentId":null,"message":{"role":"assistant","content":[{"type":"text","text":"one"},{"type":"text","text":"two"}]}}` "\n"
                             `{"type":"message","id":"u1","parentId":"a0","message":{"role":"user","content":"later"}}` "\n"
                             `{"type":"message","id":"a1","parentId":"u1","message":{"role":"assistant","content":[{"type":"toolCall","id":"x"}]}}`)))
  (is= ["one two" nil] [(navigation/last-assistant-text rows) (navigation/last-assistant-text [])]))

(deftest a-page-never-splits-a-run
  (def rows (rows-of chain))
  (def drows (display/rows rows))
  (is= @["u1" "a1" "r1"] (map |($ :entryId) drows))
  # A page of one row would start at the tool result: it moves back past its call.
  (is= {:rows @[(drows 1) (drows 2)] :has-more true} (display/page drows :limit 1))
  (is= {:rows @[(drows 0)] :has-more false} (display/page drows :before "a1"))
  # A call separated from its result by another row still keeps them together.
  (def interleaved [{:entryId "a" :message {:role "assistant" :content [{:type "toolCall" :id "c"}]}}
                    {:entryId "u" :message {:role "user" :content "bash"}}
                    {:entryId "r" :message {:role "toolResult" :toolCallId "c"}}])
  (is= 0 (display/settle-cut interleaved 1))
  (def custom (display/row-message {:type "custom_message" :id "x" :parentId "y" :timestamp "T"
                                    :customType "note" :content "hello" :display true}))
  (is= {:role "custom" :customType "note" :content "hello" :display true :timestamp "T"} custom)
  (is= {:role "compactionSummary" :summary "s" :tokensBefore 5 :harnessDigest "d" :harnessStateFingerprint "f"
        :timestamp 1704067203000}
       (display/row-message {:type "compaction" :id "c" :timestamp "2024-01-01T00:00:03.000Z" :summary "s"
                             :tokensBefore 5 :harnessDigest "d" :harnessStateFingerprint "f"})))

(deftest image-payloads-are-elided-with-their-size
  # A 1x1 PNG.
  (def png "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")
  (is= [{:role "toolResult" :content [{:type "image" :mimeType "image/png" :data "" :elidedBytes (length png)
                                       :widthPx 1 :heightPx 1}
                                      {:type "text" :text "t"}]}
        {:role "user" :content [{:type "image" :mimeType "image/png" :data png}]}]
       (tuple/slice (display/elide-image-payloads
                      [{:role "toolResult" :content [{:type "image" :mimeType "image/png" :data png} {:type "text" :text "t"}]}
                       {:role "user" :content [{:type "image" :mimeType "image/png" :data png}]}]))))

(deftest a-jpeg-or-gif-payload-is-elided-with-its-size
  # A JPEG whose frame header (SOF0, 3x2) follows an APP0 segment, and a 5x4 GIF.
  (def jpeg (attach/base64 (string "\xff\xd8" "\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00"
                                   "\xff\xc0\x00\x11\x08\x00\x02\x00\x03\x03\x01\x22\x00\x02\x11\x01\x03\x11\x01"
                                   "\xff\xd9")))
  (def gif (attach/base64 "GIF89a\x05\x00\x04\x00\x80\x00\x00"))
  (is= [{:role "toolResult" :content [{:type "image" :mimeType "image/jpeg" :data "" :elidedBytes (length jpeg)
                                       :widthPx 3 :heightPx 2}
                                      {:type "image" :mimeType "image/gif" :data "" :elidedBytes (length gif)
                                       :widthPx 5 :heightPx 4}]}]
       (tuple/slice (display/elide-image-payloads
                      [{:role "toolResult" :content [{:type "image" :mimeType "image/jpeg" :data jpeg}
                                                     {:type "image" :mimeType "image/gif" :data gif}]}]))))

(defn- usage [input output total]
  {:input input :output output :cacheRead 0 :cacheWrite 0 :totalTokens (+ input output)
   :cost {:input 0 :output total :cacheRead 0 :cacheWrite 0 :total total}})
(defn- assistant-row [id u] {:type "message" :id id :message {:role "assistant" :usage u}})
(defn- attribution [target child aggregate & id]
  {:type "child_usage_attributed" :targetId target :childUsage child :aggregateUsage aggregate :id (first id)})

(deftest the-latest-aggregate-replaces-raw-usage-and-child-spend-is-subtracted
  (is= {:inputTokens 150 :outputTokens 15 :cost 1.5}
       (usage-scan/scan-rows [(assistant-row "a" (usage 100 10 1))
                              (attribution "a" (usage 20 2 0.25) (usage 120 12 1.25))
                              (attribution "a" (usage 30 3 0.25) (usage 150 15 1.5))
                              (assistant-row "b" (usage 50 5 0.5))]))
  # An attribution before its target folds nothing; a repeated id subtracts once.
  (is= {:inputTokens 40 :outputTokens 4 :cost 0.5}
       (usage-scan/scan-rows [(attribution "a" (usage 30 3 0.25) (usage 70 7 0.75))
                              (assistant-row "a" (usage 40 4 0.5))]))
  (def scan (usage-scan/scanner))
  (each r [(assistant-row "a" (usage 100 10 8)) (attribution "a" (usage 20 2 2) (usage 120 12 10) "r1")
           (attribution "a" (usage 20 2 2) (usage 160 16 16) "r1")]
    (usage-scan/fold-row scan r))
  (is= [140 160] [((get-in (usage-scan/totals scan) [:own]) :input) ((get-in (usage-scan/totals scan) [:total]) :input)]))

(deftest billed-rows-and-billing-modes-split-the-cost
  (is= {:inputTokens 13 :outputTokens 2 :cost 4
        :billing {:payAsYouGo {:calls 1 :cost 1} :plan {:calls 1 :cost 2} :flatRate {:calls 0 :cost 0}
                  :free {:calls 0 :cost 0} :unknown {:calls 0 :cost 0} :unclassified {:calls 1 :cost 1}}}
       (usage-scan/scan-rows
         [(assistant-row "a" (merge (usage 5 1 1) {:billing {:mode "pay_as_you_go" :source "catalog"}}))
          (assistant-row "b" (merge (usage 5 1 2) {:billing {:mode "plan" :providerQuota true}}))
          {:type "custom" :customType "model_usage" :data {:usage {:input 3 :cost {:total 1}} :provider "p" :modelId "m"}}
          {:type "custom" :customType "goal_state" :data {:usage {:input 99 :cost {:total 9}} :provider "p" :modelId "m"}}]))
  (is= nil (usage-scan/scan-rows [{:type "message" :id "u" :message {:role "user" :content "x"}}])))

(deftest a-session-saves-rows-and-reloads-its-conversation
  (def st (log/open (string tmp "/s.wal")))
  (session/create st :cwd "/w" :model "faux" :id "s1")
  (def s @{:id "s1" :model-id "faux" :leaf :null :entry-ids @{} :saved 0
           :messages @[{:role :user :text "hi"}
                       {:role :assistant :text "" :calls [{:id "c1" :code "(+ 1 2)"}] :usage {:input 7 :output 3}}
                       {:role :tool :id "c1" :text "3"}
                       {:role :assistant :text "three" :calls []}]})
  (is= 4 (session/save-new-messages st s))
  (def rows (session/transcript-rows st "s1"))
  (is= @["session" "message" "message" "message" "message"] (map |($ :type) rows))
  # Each row's parent is the one before; the session's leaf is the last.
  (is= @[:null ;(map |($ :id) (slice rows 1 4))] (map |($ :parentId) (slice rows 1)))
  (is= (s :leaf) ((last rows) :id))
  (def [u a t b] (map |($ :entry-id) (s :messages)))
  (is= @[{:role :user :text "hi" :entry-id u}
         {:role :assistant :text "" :calls [{:id "c1" :code "(+ 1 2)"}] :usage {:input 7 :output 3}
          :model "unknown" :entry-id a}
         {:role :tool :id "c1" :text "3" :entry-id t}
         {:role :assistant :text "three" :calls [] :usage {:input 0 :output 0} :model "unknown" :entry-id b}]
       (session/load-messages st "s1"))
  (is= {:input 7 :output 3 :cacheRead 0 :cacheWrite 0 :totalTokens 10
        :cost {:input 0 :output 0 :cacheRead 0 :cacheWrite 0 :total 0}}
       (get-in rows [2 :message :usage]))
  (log/close st))

(deftest the-catalog-folds-rows-and-pages-a-stable-walk
  (def st (log/open (string tmp "/c.wal")))
  (each [id ts] [["old" 1000] ["new" 3000] ["mid" 2000]]
    (session/create st :cwd "/w" :model "faux" :id id)
    (session/append-line st id (transcript/line {:type "message" :id "u" :parentId :null :timestamp "x"
                                                 :message {:role "user" :content [{:type "text" :text "first"} {:type "text" :text "words"}] :timestamp ts}})))
  (session/append-line st "mid" (transcript/line {:type "session_info" :id "n" :parentId "u" :name "  named  "}))
  (session/append-line st "mid" (transcript/line {:type "model_change" :id "m" :parentId "n" :provider "openai" :modelId "gpt-x"}))
  (def info (catalog/info st "mid"))
  (is= {:path (string tmp "/sessions/mid.jsonl") :id "mid" :cwd "/w" :rlmDepth 0
        :created (get-in (session/transcript-rows st "mid") [0 :timestamp])
        :modified (transcript/iso-time 2000) :messageCount 1 :firstMessage "first words" :state :null
        :name "named" :model {:provider "openai" :modelId "gpt-x"}}
       info)
  # The most recently written transcript first (catalog/scan.rs's walk).
  (def p1 (catalog/page st :limit 2))
  (is= [["mid" "new"] 1] [(tuple/slice (map |($ :id) (p1 :rows))) (p1 :remaining)])
  # A session that changes between pages keeps its place in the walk.
  (session/append-line st "old" (transcript/line {:type "message" :id "u2" :parentId "u" :message {:role "user" :content "again" :timestamp 9000}}))
  (def p2 (catalog/page st :cursor (p1 :next-cursor)))
  (is= [["old"] 0 nil 2] [(tuple/slice (map |($ :id) (p2 :rows))) (p2 :remaining) (p2 :next-cursor) ((first (p2 :rows)) :messageCount)])
  # A fresh walk sees the new order; an unknown cursor starts one.
  (is= @["old" "mid" "new"] (map |($ :id) ((catalog/page st :cursor "snapshot:99:1") :rows)))
  (log/close st))

(deftest sessions-written-at-the-same-time-are-ordered-by-their-file-names
  # Two sessions made in the same second (records kept without a write
  # time, as an earlier build's store holds them) tie: their transcript
  # files' names order them, as the Rust catalog's walk does, never their
  # random ids. A store reopened keeps each transcript's write time.
  (def path (string tmp "/tie.wal"))
  (def st (log/open path))
  (each [id file] [["s-b" "a.jsonl"] ["s-a" "b.jsonl"]]
    (log/put-key st (string "session/" id) {:id id :cwd "/w" :created 1700000000 :locator (string "/x/" file)}))
  (session/create st :cwd "/w" :model "faux" :id "s-new")
  (log/compact st)
  (log/close st)
  (def st (log/open path))
  (is= @["s-new" "s-b" "s-a"] (map |($ :id) ((catalog/page st) :rows)))
  (log/close st))

(os/execute ["rm" "-rf" tmp] :p)
(report)
