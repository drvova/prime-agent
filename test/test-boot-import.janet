# The boot import's database stamp (src/boot_import.janet).
(use ./harness)
(import ../src/boot_import :as boot-import)

(deftest a-wal-removed-while-it-is-stamped-is-absent
  # A Rust daemon's close removes agent.db-wal: one removed between its size
  # and its time leaves the stamp without it, never a failed import.
  (def dir (temp-dir "boot-import"))
  (spit (string dir "/agent.db") "db")
  (def wal (string dir "/agent.db-wal"))
  (def stop (string dir "/stop"))
  (def done (ev/thread-chan 1))
  (ev/thread (fn [[wal stop done]]
               (while (not (os/stat stop))
                 (spit wal "wal")
                 (os/rm wal))
               (ev/give done true))
             [wal stop done] :n)
  (def stamps (seq [_ :range [0 20000]] (protect (boot-import/db-stamp dir))))
  (spit stop "")
  (ev/take done)
  (is= @[] (distinct (seq [[ok r] :in stamps :unless ok] r)))
  (is (some (fn [[_ r]] (string/has-suffix? " -" r)) stamps)))

(report)
