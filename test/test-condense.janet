(use ./harness)
(import ../src/kernel/condense :as condense)

(defn output
  "`lines` as one output, padded with `padding` lines made from `filler` (its {} numbered)."
  [lines filler padding]
  (string/join [;lines ;(map |(string/replace "{}" (string $) filler) (range padding))] "\n"))

(deftest only-a-plain-long-human-form-is-condensed
  (def progress (output [] "   Compiling crate{} v0.1.0" 20))
  (is= @[true true false false false false]
       (map |(truthy? (condense/condense $ progress))
            ["cargo build" "cd crates/x && cargo +nightly clippy --all-targets" "cargo test"
             "cargo build | tee log" "cargo build; echo done" "make build"]))
  (def status (output ["On branch main" "Untracked files:"] "\tfile{}.txt" 20))
  (is= @[true true false false]
       (map |(truthy? (condense/condense $ status))
            ["git status" "git -C repo status" "git status --porcelain" "git status -sb"]))
  (def log (output [] "commit 0123456789abcdef{}" 20))
  (is= @[true false false false]
       (map |(truthy? (condense/condense $ log)) ["git log -5" "git log --format=%H" "git log --oneline" "git log -p"]))
  (is= nil (condense/condense "cargo build" (output [] "   Compiling crate{} v0.1.0" 3))))

(deftest git-status-lists-each-section-by-its-short-codes
  (def text (string/join ["On branch main" "Your branch is ahead of 'origin/main' by 2 commits."
                          "  (use \"git push\" to publish your local commits)" ""
                          "Changes to be committed:" "  (use \"git restore --staged <file>...\" to unstage)"
                          "\tnew file:   src/new.rs" "\trenamed:    a.rs -> b.rs" ""
                          "Changes not staged for commit:" "  (use \"git add <file>...\" to update what will be committed)"
                          "\tmodified:   src/lib.rs" "\tdeleted:    old.rs" ""
                          "Untracked files:" "  (use \"git add <file>...\" to include in what will be committed)"
                          "\tnotes.txt" "\tscratch/" ""] "\n"))
  (is= {:kind "git status"
        :text (string "On branch main\nYour branch is ahead of 'origin/main' by 2 commits.\n"
                      "staged (2): A src/new.rs, R a.rs -> b.rs\nunstaged (2): M src/lib.rs, D old.rs\n"
                      "untracked (2): notes.txt, scratch/")}
       (condense/condense "git status" text)))

(deftest git-log-reads-one-line-per-commit
  (def lines @[])
  (each [sha author subject] [["1111111aaaa" "Ada Lovelace <ada@example.com>" "Add the engine"]
                              ["2222222bbbb" "Alan Turing <alan@example.com>" "Fix the tape"]
                              ["3333333cccc" "Grace Hopper <grace@example.com>" "Find the bug"]]
    (array/concat lines [(string "commit " sha) (string "Author: " author) "Date:   Mon Dec 7 10:00:00 2026 +0000"
                         "" (string "    " subject) "" "    The body explains why." ""]))
  (is= {:kind "git log"
        :text (string "1111111aa Dec 7 2026 Ada Lovelace: Add the engine\n"
                      "2222222bb Dec 7 2026 Alan Turing: Fix the tape\n"
                      "3333333cc Dec 7 2026 Grace Hopper: Find the bug")}
       (condense/condense "git log -3" (string/join lines "\n"))))

(deftest a-diffstat-keeps-each-path-and-count-and-the-total
  (def lines (map |(string " src/file" $ ".rs | " (inc $) " ++++++----") (range 16)))
  (array/push lines " 16 files changed, 80 insertions(+), 56 deletions(-)")
  (is= {:kind "git diff --stat"
        :text (string "files (16): " (string/join (map |(string "src/file" $ ".rs " (inc $)) (range 16)) ", ")
                      "\n16 files changed, 80 insertions(+), 56 deletions(-)")}
       (condense/condense "git diff --stat HEAD~3" (string/join lines "\n"))))

(deftest a-push-drops-its-transfer-progress
  (def text (string/join ["Enumerating objects: 15, done." "Counting objects: 100% (15/15), done."
                          "Delta compression using up to 8 threads" "Compressing objects: 100% (8/8), done."
                          "Writing objects: 100% (8/8), 1.20 KiB | 1.20 MiB/s, done."
                          "Total 8 (delta 6), reused 0 (delta 0), pack-reused 0"
                          "remote: Resolving deltas: 100% (6/6), completed with 6 local objects." "remote: "
                          "remote: Create a pull request for 'topic' on GitHub by visiting:"
                          "remote:      https://github.com/example/repo/pull/new/topic" "remote: "
                          "To github.com:example/repo.git" " * [new branch]      topic -> topic"
                          "branch 'topic' set up to track 'origin/topic'." ""] "\n"))
  (is= {:kind "git push"
        :text (string "remote: \nremote: Create a pull request for 'topic' on GitHub by visiting:\n"
                      "remote:      https://github.com/example/repo/pull/new/topic\nremote: \n"
                      "To github.com:example/repo.git\n * [new branch]      topic -> topic\n"
                      "branch 'topic' set up to track 'origin/topic'.")}
       (condense/condense "git push -u origin topic" text)))

(deftest an-install-keeps-its-summary-and-errors-and-counts-its-warnings
  (def text (output ["npm warn deprecated inflight@1.0.6: This module is not supported"
                     "npm warn deprecated glob@7.2.3: Glob versions prior to v9 are no longer supported"
                     "npm warn deprecated inflight@1.0.6: This module is not supported" ""
                     "added 312 packages, and audited 313 packages in 9s" ""
                     "48 packages are looking for funding" "  run `npm fund` for details" ""
                     "found 0 vulnerabilities"]
                    "reify:pkg{}: timing reifyNode Completed" 10))
  (is= {:kind "install"
        :text (string "added 312 packages, and audited 313 packages in 9s\n"
                      "48 packages are looking for funding\n  run `npm fund` for details\n"
                      "found 0 vulnerabilities\n[3 warning lines]\n"
                      "  npm warn deprecated inflight@1.0.6: This module is not supported\n"
                      "  npm warn deprecated glob@7.2.3: Glob versions prior to v9 are no longer supported")}
       (condense/condense "npm install" text)))

(deftest a-build-keeps-its-errors-whole-and-counts-its-progress
  (def lines (map |(string "   Compiling crate" $ " v0.1.0") (range 14)))
  (array/concat lines ["error[E0308]: mismatched types" "  --> src/lib.rs:3:5" "   |" "3  |     1u8"
                       "   |     ^^^ expected `u32`, found `u8`" ""
                       "error: could not compile `app` (lib) due to 1 previous error"])
  (is= {:kind "cargo build"
        :text (string "[14 progress lines]\nerror[E0308]: mismatched types\n  --> src/lib.rs:3:5\n   |\n"
                      "3  |     1u8\n   |     ^^^ expected `u32`, found `u8`\n"
                      "error: could not compile `app` (lib) due to 1 previous error")}
       (condense/condense "cargo build" (string/join lines "\n"))))

(report)
