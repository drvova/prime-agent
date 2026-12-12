# Ported from pa-core refinement/ranking.rs and the kernel's harness search
# (native/harness.rs): query terms, field coverage, idf, the digest's ranked
# window, and `harness-query` with a query.
(use ./harness)
(import ../src/harness_ranking :as ranking)
(import ../src/engine/digest :as digest)
(import ../src/continual :as continual)
(import ../src/log :as log)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-ranking-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn- near? [a b] (< (math/abs (- a b)) 1e-9))
(defn- memory [name title text &opt path] {:kind "memory" :name name :title title :text text :path path})

(deftest query-terms-are-words-and-cjk-bigrams
  (is= @["worktree" "then" "修复" "复登" "登录" "录问" "问题"]
       (ranking/query-terms "fix the worktree? then 修复登录问题"))
  (is= @["alpha"] (ranking/query-terms "alpha Alpha ALPHA"))
  # A search keeps three-letter ASCII words, two-letter words of another
  # script and a lone CJK character.
  (is= @{"web" 1 "修" 1 "éé" 1} (ranking/search-terms "web 修 éé ab")))

(deftest scoring-counts-field-coverage-not-repetition
  (def entry {:kind "skill" :name "web" :title "Web Search" :text "searches the web for results web web"
              :path "/skills/web"})
  # "web" is in the title, the text and the identifier: 1 * (1 + 2 * 0.5).
  (is (near? 2 (ranking/score entry {"web" 1})))
  (is (near? 2 (ranking/score entry {"web" 1 "absent" 1}))))

(deftest idf-discounts-terms-common-in-the-ranked-corpus
  (def common0 (memory "common0" "Session notes" "session text" "general"))
  (def common1 (memory "common1" "Session notes" "session text" "general"))
  (def rare (memory "rare" "Quantum note" "quantum text" "general"))
  (def terms {"session" 1 "quantum" 1 "missing" 1})
  (def idf (ranking/term-idf [common0 common1 rare] terms))
  (is= @["quantum" "session"] (sort (keys idf)))
  (is (near? (math/log 2.5) (idf "session")))
  (is (near? (math/log 4) (idf "quantum")))
  (is (near? (* (math/log 4) 1.5) (ranking/score rare terms idf)))
  (is (near? (math/log 2) ((ranking/term-idf [rare] terms) "quantum")))
  (is= @{} (ranking/term-idf [] terms))
  # The rare entry leads the digest's window; the rest are counted.
  (def body (digest/render [common0 common1 rare (memory "common2" "Session notes" "session text" "general")]
                           {"session" 1 "quantum" 1}))
  (is= ["memory: 4"
        "(entries ranked by relevance to the current task; see (harness-query query))"
        "- [global:rare] quantum text" "- [global:common0] session text" "- [global:common1] session text"
        "- +1 more memory entries"]
       (tuple ;(slice (string/split "\n" body) 5))))

(deftest digest-terms-weigh-the-goal-then-the-newest-texts
  (is= @{"objective" 3 "newest" 2 "older" 1.5 "oldest" 1}
       (ranking/digest-terms "objective" ["newest objective" "older" "oldest"]))
  (def goal @{:status "active" :objective "ship the release"})
  (is= @{"ship" 3 "release" 3 "prompt" 2 "reply" 1.5 "question" 1}
       (digest/query-terms goal @[{:role :user :text "question"} {:role :user :custom "harness_digest" :text "ignored"}
                                  {:role :assistant :text "reply"}]
                           "prompt"))
  (is= @{"prompt" 2} (digest/query-terms @{:status "complete" :objective "done goal"} @[] "prompt")))

(deftest harness-query-with-a-query-ranks-and-counts-the-uses
  (def store (log/open (string tmp "/store.wal")))
  (def noted @[])
  (defn note [event ks] (array/push noted [event ks]))
  (each [name text at] [["deploy" "how to deploy the service" 1] ["tabs" "user likes tabs" 2]
                        ["deploy2" "deploy notes: deploy with care" 3]]
    (log/put-key store (string "harness/memory/" name) {:kind "memory" :name name :text text :at at}))
  # Equal scores: the entry written last goes first.
  (is= @["deploy2" "deploy"]
       (map |($ :name) (continual/handle store "harness.query" {:query "Deploy?" :global true} note)))
  (is= @[[:used @["harness/memory/deploy2" "harness/memory/deploy"]]] noted)
  (is= @["deploy2"] (map |($ :name) (continual/handle store "harness.query" {:query "deploy" :limit 1 :global true} note)))
  (is= @[] (continual/handle store "harness.query" {:query "nothing matches" :kind "skill" :global true} note))
  (throws (continual/handle store "harness.query" {:query "deploy" :limit 0 :global true}) "limit must be a positive integer")
  (throws (continual/handle store "harness.query" {:limit 2 :global true}) ":limit goes with a query")
  (log/close store))

(report)
