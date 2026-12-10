# The stream loop guard, ported from crates/pa-ai/src/loop_guard/tests.rs.
(use ./harness)
(import ../src/ai/loop-guard :as loop-guard)
(import ../src/ai/providers :as providers)
(import ../src/ai/models :as models)
(import ../src/types :as types)
(import ../src/std/http :as http)
(import ../src/std/json :as json)

(defn verdict
  ```What a guard at `level` says once `text` streams through it as answer
  text, in 7-byte deltas, and the stream ends.```
  [level text]
  (def g (loop-guard/guard level))
  (var hit nil)
  (var i 0)
  (while (and (nil? hit) (< i (length text)))
    (set hit (loop-guard/observe g {:type :text :delta (string/slice text i (min (length text) (+ i 7)))}))
    (+= i 7))
  (or hit (loop-guard/observe g {:type :done})))

(defn chunks [text size]
  (seq [i :range [0 (length text) size]] (string/slice text i (min (length text) (+ i size)))))

(deftest an-exact-cycle-of-whole-lines-is-a-loop-past-a-kilobyte
  # 30 copies of one 41-byte line cover more than 1 KB; 20 stay under the
  # long floor, as a summarizer restating its status line does.
  (def line "Still checking the parser configuration.\n")
  (is= ["the answer repeated a 41-byte passage 25 times in a row" nil]
       [(verdict :exact (string/repeat line 30)) (verdict :exact (string/repeat line 20))]))

(deftest a-short-stutter-needs-four-repeats-and-180-bytes
  (defn stutter [times] (string "I think " (string/repeat "so " times)))
  (is= ["the answer repeated a 3-byte passage 60 times in a row" nil]
       [(verdict :exact (stutter 60)) (verdict :exact (stutter 58))]))

(deftest thinking-is-watched-until-the-answer-starts
  (def line "Let me verify the configuration loader once more.\n")
  (def g (loop-guard/guard :exact))
  (def hit (some |(loop-guard/observe g {:type :thinking :delta $}) (chunks (string/repeat line 30) 16)))
  # Once the answer starts, later thinking is not judged.
  (def answered (loop-guard/guard :exact))
  (def first-text (loop-guard/observe answered {:type :text :delta "Done."}))
  (def after (some |(loop-guard/observe answered {:type :thinking :delta $}) (chunks (string/repeat line 30) 16)))
  (is= ["the thinking repeated a 50-byte passage 23 times in a row" nil nil] [hit first-text after]))

(defn drifting-paragraph [i]
  (def verb (["verify" "confirm" "double-check" "validate" "recheck"] (% i 5)))
  (string "Pass " i ". I need to " verb " that the configuration loader handles the empty case correctly before I continue with the remaining checks, because a dropped default section would make every later step read stale values.\n\n"))

(deftest near-duplicate-paragraphs-loop-at-the-semantic-level-only
  (def text (string/join (map drifting-paragraph (range 1 13))))
  (is= ["the answer wrote 8 near-identical paragraphs within its last 16" nil]
       [(verdict :semantic text) (verdict :exact text)]))

(deftest benign-repetitive-output-never-trips
  # Long, repetitive-looking output that is real work.
  (def table (buffer "| id | name | status | owner |\n|----|------|--------|-------|\n"))
  (for i 0 400 (buffer/format table "| %d | worker-%d | ok | team-%d |\n" i i (% i 7)))
  (def code (buffer "```rust\n"))
  (for i 0 400
    (buffer/format code "    registry.insert(\"key_%d\", Entry { index: %d, weight: %d });\n" i i (* i 3)))
  (buffer/push code "```\n")
  (def lst @"")
  (for i 1 401 (buffer/format lst "%d. Update the handler for route number %d and rerun its test.\n" i i))
  # A long hex dump of different content: an LCG keeps the bytes varied.
  (def hex @"")
  (var seed (int/u64 "0x2545F4914F6CDD1D"))
  (for row 0 600
    (buffer/format hex "%08x:" (* row 16))
    (repeat 16
      (set seed (+ (* seed (int/u64 "6364136223846793005")) 1))
      (buffer/format hex " %02x" (int/to-number (brushift seed 56))))
    (buffer/push hex "\n"))
  # A zero-filled byte array reads as data, not a stutter.
  (def zeros (string "static TABLE: [u8; 512] = [" (string/repeat "0x00, " 512) "];\n"))
  (def padding (string (string/repeat "0000 0000 0000\n" 300) "\n"))
  (is= [] (tuple/slice (seq [[name text] :in [["table" table] ["code" code] ["list" lst] ["hex" hex]
                                 ["zeros" zeros] ["padding" padding]]
                level :in [:exact :semantic]
                :let [hit (verdict level (string text))]
                :when hit]
            [name level hit]))))

(deftest the-level-follows-the-model-family
  (is= [:off :semantic :semantic :semantic :exact :exact]
       (tuple/slice (map loop-guard/default-level ["claude-sonnet-4-5" "gemini-2.5-pro" "deepseek-v3" "grok-4" "gpt-5" "glm-4.6"]))))

(deftest a-runaway-stream-is-cut-as-a-repetition-loop
  # One line over and over, one line per delta, through a provider's stream:
  # the guard cuts it and the looping text never reaches the caller whole.
  (def line "Still checking the parser configuration.\n")
  (def frames (string/join (seq [_ :range [0 200]]
                             (string "data: " (json/encode-string {:choices [{:delta {:content line}}]}) "\n\n"))))
  (def server (http/serve "127.0.0.1" 0 (fn [_] {:status 200 :headers {"Content-Type" "text/event-stream"} :body frames})))
  (defer (:close server)
    (def base (string "http://127.0.0.1:" (in (net/localname server) 1)))
    (def scope (types/make-scope :cwd "/" :env {"OPENAI_API_KEY" "k" "OPENAI_BASE_URL" base}))
    (def seen @"")
    (def [ok err] (protect (providers/stream-turn (models/target scope "gpt-4.1")
                                                  {:system "s" :messages [{:role :user :text "x"}]}
                                                  |(buffer/push seen (get $ :delta "")))))
    (is= [false "provider: Model output started repeating itself (repetition_loop): the answer repeated a 41-byte passage 28 times in a row; cut after 1148 streamed bytes"
          (* 27 41)]
         [ok (string err) (length seen)])))

(deftest the-detector-stays-linear-over-a-megabyte-stream
  # 4x the bytes costs about 4x the CPU time (a quadratic scan would cost
  # 16x), at both levels. The measure is the process's CPU time, what the
  # guard ran, not how long it waited for a core.
  (defn benign-stream
    "Varied prose: words drawn from a large pool by an LCG, so no paragraph repeats another."
    [bytes]
    (def text @"")
    (var seed 0x9E3779B9)
    (var words 0)
    (while (< (length text) bytes)
      (set seed (% (+ (* seed 1103515245) 12345) 2147483648))
      (var index (% (div seed 1024) 20000))
      (for _ 0 4
        (buffer/push-byte text (+ 97 (% index 26)))
        (set index (div index 26)))
      (++ words)
      (buffer/push text (cond (zero? (% words 60)) ".\n\n" (zero? (% words 12)) ". " " ")))
    (string text))
  (defn cpu [level text]
    (def g (loop-guard/guard level))
    (def started (os/clock :cputime))
    (var hit nil)
    (each delta (chunks text 16) (set hit (or hit (loop-guard/observe g {:type :text :delta delta}))))
    [hit (- (os/clock :cputime) started)])
  (def quarter (benign-stream (* 256 1024)))
  (def full (benign-stream (* 1024 1024)))
  (each level [:exact :semantic]
    (def [small-hit small] (cpu level quarter))
    (def [large-hit large] (cpu level full))
    (is= [nil nil] [small-hit large-hit])
    (is (< large (* 8 small))
        (string/format "4x the stream must cost well under 16x the CPU time at %v: %.3f s -> %.3f s" level small large))))

(report)
