# A stand-in for the sqlite3 program (none is installed in the build
# environment): it answers each query it knows with the output sqlite3's
# `-json` mode writes for its rows, fails like sqlite3 on any other, and
# records how it was called.

(import ../src/std/json :as json)

(defn json-output
  ```What `sqlite3 -json` writes for one statement selecting `columns` and
  `rows` (each a tuple of values in column order; nil for NULL): nothing for
  no rows, else "[{" the first row, ",\n{" each later one, and "]\n".```
  [columns rows]
  (if (empty? rows)
    ""
    (string "["
            (string/join (map (fn [row]
                                (string "{" (string/join (map |(string (json/encode-string ($0 0)) ":"
                                                                       (if (nil? ($0 1)) "null" (json/encode-string ($0 1))))
                                                              (map tuple columns row))
                                                         ",")
                                        "}"))
                              rows)
                         ",\n")
            "]\n")))

(defn install
  ```Write the stand-in as <bin>/sqlite3, answering each [sql output] of
  `answers` (a query matched exactly); its arguments, one per line, are
  appended to <bin>/args.```
  [bin answers]
  (unless (os/stat bin) (os/mkdir bin))
  (def script @"#!/bin/sh\nprintf '%s\\n' \"$@\" >> ")
  (buffer/push script bin "/args\n")
  (eachp [i [sql output]] answers
    (spit (string bin "/q" i) sql)
    (spit (string bin "/a" i) output)
    (buffer/push script "if [ \"$7\" = \"$(/bin/cat " bin "/q" (string i) ")\" ]; then /bin/cat " bin "/a" (string i) "; exit 0; fi\n"))
  (buffer/push script "echo \"Parse error: no such table\" >&2\nexit 1\n")
  (spit (string bin "/sqlite3") script)
  (os/chmod (string bin "/sqlite3") 8r755))
