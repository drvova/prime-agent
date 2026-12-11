# Surprise-weighted previews (pa-core `kernel/spill/preview.rs` tests).
(use ./harness)
(import ../src/spill_preview :as preview)

(def here (string/slice (dyn :current-file) 0 (- (length (dyn :current-file)) (length "/test-spill-preview.janet"))))
(def noisy-cargo (string (slurp (string here "/fixtures/spill_preview/noisy_cargo.txt"))))
(def python-job-traceback (string (slurp (string here "/fixtures/spill_preview/python_job_traceback.txt"))))

(defn- chars [text] (count |(not= 0x80 (band $ 0xC0)) text))

(deftest a-job-that-dies-with-a-traceback-ends-its-preview-with-all-of-it
  (is= "loading dataset from /data/shards (48 files)\nmodel: resnet50, params 25.6M, device cuda:0\nepoch 1 step   0/500 loss=1.4706 lr=0.0010 8 img/s\n[… 9 lines …]\nepoch 1 step 250/500 loss=1.0753 lr=0.0010 91 img/s\n[… 1 line …]\nepoch 1 step 300/500 loss=1.0204 lr=0.0010 108 img/s\n[… 3 lines …]\nepoch 1 step 400/500 loss=0.9259 lr=0.0010 141 img/s\n[… 1 line …]\nepoch 1 step 450/500 loss=0.8850 lr=0.0010 158 img/s\n[… 1 line …]\nepoch 1 done: val_acc=0.680 checkpoint saved to /work/ckpt/epoch1.pt\n[… 13 lines …]\nepoch 2 step 325/500 loss=0.7782 lr=0.0010 233 img/s\n[… 1 line …]\nepoch 2 step 375/500 loss=0.7491 lr=0.0010 266 img/s\nepoch 2 step 400/500 loss=0.7353 lr=0.0010 283 img/s\n[… 1 line …]\nepoch 2 step 450/500 loss=0.7092 lr=0.0010 316 img/s\nepoch 2 step 475/500 loss=0.6969 lr=0.0010 333 img/s\nepoch 2 done: val_acc=0.750 checkpoint saved to /work/ckpt/epoch2.pt\n[… 15 lines …]\nepoch 3 step 375/500 loss=0.6192 lr=0.0010 400 img/s\nepoch 3 step 400/500 loss=0.6098 lr=0.0010 425 img/s\nepoch 3 step 425/500 loss=0.6006 lr=0.0010 450 img/s\nepoch 3 step 450/500 loss=0.5917 lr=0.0010 475 img/s\nepoch 3 step 475/500 loss=0.5831 lr=0.0010 500 img/s\nepoch 3 done: val_acc=0.820 checkpoint saved to /work/ckpt/epoch3.pt\nepoch 4 step   0/500 loss=0.8812 lr=0.0010 0 img/s\nTraceback (most recent call last):\n  File \"/work/train.py\", line 142, in <module>\n    main()\n  File \"/work/train.py\", line 131, in main\n    loss = step(model, batch, optimizer)\n  File \"/work/train.py\", line 77, in step\n    logits = model(batch.images)\n  File \"/usr/lib/python3/site-packages/torch/nn/modules/module.py\", line 1532, in _call_impl\n    return forward_call(*args, **kwargs)\n  File \"/work/model.py\", line 58, in forward\n    x = self.layer4(x)\ntorch.OutOfMemoryError: CUDA out of memory. Tried to allocate 2.00 GiB (GPU 0; 15.78 GiB total capacity; 13.10 GiB already allocated)"
       (preview/build python-job-traceback 2000)))

(deftest a-builds-failures-win-over-its-banners-and-short-text-stays-whole
  (is= ["   Compiling proc-macro2 v1.0.86\n   Compiling unicode-ident v1.0.12\n[… 10 lines …]\nwarning: unused variable: `total`\n --> src/report.rs:14:9\nerror[E0308]: mismatched types\n --> src/lib.rs:6:22\n  |\n6 |     let count: u32 = \"three\";\n  |                ---   ^^^^^^^ expected `u32`, found `&str`\n  |\nFor more information about this error, try `rustc --explain E0308`.\nwarning: `app` (lib) generated 1 warning\nerror: could not compile `app` (lib) due to 1 previous error; 1 warning emitted"
        nil]
       [(preview/build noisy-cargo 600) (preview/build "ok\n" 600)]))

(def cargo-noise
  "The shapes a project learned as noise for its `cargo` runs: the dependency banners and the progress bar."
  (tabseq [shape :in ["Building [=======> ] #/#: serde_derive" "Compiling libc v#" "Compiling memchr v#"
                      "Compiling proc-macro# v#" "Compiling quote v#" "Compiling serde v#"
                      "Compiling serde_derive v#" "Compiling syn v#" "Compiling unicode-ident v#"]]
    shape true))

(deftest a-noisy-build-folds-its-learned-banners-into-one-marker
  (is= "[… 11 noise lines …]\n   Compiling app v0.1.0 (/work/app)\nwarning: unused variable: `total`\n --> src/report.rs:14:9\nerror[E0308]: mismatched types\n --> src/lib.rs:6:22\n  |\n6 |     let count: u32 = \"three\";\n  |                ---   ^^^^^^^ expected `u32`, found `&str`\n  |\nFor more information about this error, try `rustc --explain E0308`.\nwarning: `app` (lib) generated 1 warning\nerror: could not compile `app` (lib) due to 1 previous error; 1 warning emitted"
       (preview/build noisy-cargo 600 cargo-noise)))

(deftest a-preview-keeps-its-budget-and-ends-with-the-last-line
  # Seeded random outputs (the Rust property test's shapes): within the
  # budget, ending with the last line (or its clipped start, or once with a
  # repeat count), never cut between a character and what joins it.
  (def rng (math/rng 0x7a11b10c))
  (def shapes [|(string/join (map (fn [_] (string/from-bytes ((string/bytes "abcxyz0189 ./:_=-") (math/rng-int rng 17))))
                                  (range (math/rng-int rng 41))))
               |(string (["error" "warning" "Traceback" "  File \"/w/a.py\", line 7"] (math/rng-int rng 4)) " tail text")
               |(string/repeat (["e\xCC\x81" "\xF0\x9F\x91\xA9\xE2\x80\x8D\xF0\x9F\x92\xBB" "\xF0\x9F\x91\x8D\xF0\x9F\x8F\xBD" "x"] (math/rng-int rng 4))
                               (+ 80 (math/rng-int rng 61)))
               (fn [] "progress 50%")])
  (for case 0 48
    (def lines (map (fn [_] ((shapes (math/rng-int rng 4)))) (range (inc (math/rng-int rng 59)))))
    (def text (string/join lines "\n"))
    (def budget (+ 64 (math/rng-int rng 2936)))
    (def p (preview/build text budget (if (zero? (math/rng-int rng 2)) {} {"progress #%" true})))
    (is= (<= (chars text) budget) (nil? p))
    (when p
      (is (<= (chars p) budget) (string/format "case %d: %d > %d" case (chars p) budget))
      (def shown (last (string/split "\n" p)))
      (def shown (if-let [at (string/find "  ×" shown)] (string/slice shown 0 at) shown))
      (def kept (if (string/has-suffix? "…" shown) (string/slice shown 0 (- (length shown) (length "…"))) shown))
      (def whole (last lines))
      (is (string/has-prefix? kept whole) (string/format "case %d: the preview's last line is not the start of the output's" case))
      (def cut (string/slice whole (length kept)))
      (is (not (or (string/has-suffix? "\xE2\x80\x8D" kept)
                   (= 0x80 (band (get cut 0 0) 0xC0))
                   (some |(string/has-prefix? $ cut) ["\xCC\x81" "\xE2\x80\x8D" "\xF0\x9F\x8F\xBD"])))
          (string/format "case %d: the preview cuts a joined sequence" case)))))

(report)
