# A page's references joined to its URL as the url crate (2.5, WHATWG's URL
# parser) joins them, as spider's converters do (`Url::join`): readability's
# link and image targets and the CommonMark links and images.
#
# The reference is cleared of its leading and trailing controls and spaces
# and of every tab and newline; a scheme makes it absolute, else it is read
# against the base (a path, a query, a fragment, or `//` and a host). Hosts
# are lowercased, percent-decoded, an IPv4 address in any of its forms
# written dotted, an IPv6 address compressed, a non-ASCII label in
# punycode as idna writes it (./web_idna: UTS #46's mapping and checks); a
# file URL's host takes no user or port (`localhost` is none) and its path
# no leading empty segments; paths lose their dot segments; each part is
# percent-encoded with its own set. Not as the crate: a Windows drive
# letter in a file path is not treated apart.

(import ./web_idna :as idna)

(def- special-ports {"http" 80 "https" 443 "ws" 80 "wss" 443 "ftp" 21 "file" :none})

(defn- encoder [extra]
  (def in-set (tabseq [c :in extra] c true))
  (fn [buf s]
    (each c s
      (if (or (< c 0x20) (> c 0x7E) (in-set c))
        (buffer/push buf (string/format "%%%02X" c))
        (buffer/push-byte buf c)))
    buf))

(def- c0-set (encoder ""))
(def- fragment-set (encoder " \"<>`"))
(def- query-set (encoder " \"#<>"))
(def- special-query-set (encoder " \"#<>'"))
(def- path-set (encoder " \"#<>?^`{}"))
(def- userinfo-set (encoder " \"#<>?^`{}/:;=@[\\]|"))

(defn- percent-decode [s]
  (def out @"")
  (var i 0)
  (def n (length s))
  (while (< i n)
    (def c (s i))
    (def hex (and (= c 37) (< (+ i 2) n) (scan-number (string/slice s (inc i) (+ i 3)) 16)))
    (if (and hex (peg/match '(* (range "09" "af" "AF") (range "09" "af" "AF") -1) (string/slice s (inc i) (+ i 3))))
      (do (buffer/push-byte out hex) (+= i 3))
      (do (buffer/push-byte out c) (++ i))))
  (string out))

# --- Hosts

(defn- ipv4-number [part]
  (def lower (string/ascii-lower part))
  (cond
    (empty? part) nil
    (or (string/has-prefix? "0x" lower))
    (let [digits (string/slice lower 2)]
      (cond (empty? digits) 0
            (peg/match '(* (some (range "09" "af" "AF")) -1) digits) (scan-number digits 16)))
    (and (> (length part) 1) (= (part 0) 48))
    (when (peg/match '(* (some (range "07")) -1) part) (scan-number (string/slice part 1) 8))
    (peg/match '(* (some (range "09")) -1) part) (scan-number part)))

(defn- ipv4
  "The dotted address of `host` when its last label is a number; :fail when
  it ends in a number but is no address; nil when it is a name."
  [host]
  (def parts (string/split "." host))
  (when (and (> (length parts) 1) (empty? (last parts))) (array/pop parts))
  (def lastp (last parts))
  (when (or (peg/match '(* (some (range "09")) -1) lastp) (ipv4-number lastp))
    (def nums (map ipv4-number parts))
    (if (or (> (length parts) 4) (some nil? nums)
            (some |(> $ 255) (slice nums 0 -2))
            (>= (last nums) (math/pow 256 (- 5 (length nums)))))
      :fail
      (do
        (var v (last nums))
        (eachp [i x] (slice nums 0 -2) (+= v (* x (math/pow 256 (- 3 i)))))
        (string/join (seq [i :range [0 4]] (string (% (math/floor (/ v (math/pow 256 (- 3 i)))) 256))) ".")))))

(defn- ipv6
  ```The IPv6 address `s` (between its brackets) as the crate writes it,
  `[...]` with the longest run of zero pieces compressed; nil when it is
  no address.```
  [s]
  (def pieces (array/new-filled 8 0))
  (def len (length s))
  (var at 0) (var i 0) (var compress nil) (var ok (>= len 2)) (var v4 false)
  (defn hex [c] (cond (<= 48 c 57) (- c 48) (<= 97 c 102) (- c 87) (<= 65 c 70) (- c 55)))
  (when (and ok (= (s 0) 58))
    (if (= (s 1) 58) (do (set i 2) (set at 1) (set compress 1)) (set ok false)))
  (while (and ok (not v4) (< i len))
    (cond
      (= at 8) (set ok false)
      (= (s i) 58) (if compress (set ok false) (do (++ i) (++ at) (set compress at)))
      (let [start i]
        (var value 0)
        (while (and (< i (min len (+ start 4))) (hex (s i))) (set value (+ (* value 16) (hex (s i)))) (++ i))
        (when (< i len)
          (case (s i)
            46 (if (or (= i start) (> at 6)) (set ok false) (do (set i start) (set v4 true)))
            58 (do (++ i) (when (= i len) (set ok false)))
            (set ok false)))
        (when (and ok (not v4)) (put pieces at value) (++ at)))))
  (when (and ok v4)
    (var seen 0)
    (while (and ok (< i len))
      (when (pos? seen)
        (if (and (< seen 4) (= (s i) 46)) (++ i) (set ok false)))
      (var piece nil)
      (while (and ok (< i len) (<= 48 (s i) 57))
        (def d (- (s i) 48))
        (cond (nil? piece) (set piece d)
              (zero? piece) (set ok false)
              (do (set piece (+ (* piece 10) d)) (when (> piece 255) (set ok false))))
        (++ i))
      (when ok
        (if (nil? piece) (set ok false) (put pieces at (+ (* (pieces at) 0x100) piece)))
        (++ seen)
        (when (or (= seen 2) (= seen 4)) (++ at))))
    (when (not= seen 4) (set ok false)))
  (when (< i len) (set ok false))
  (cond
    (not ok) nil
    compress (do (var swaps (- at compress)) (var p 7)
               (while (> swaps 0)
                 (def tmp (pieces p))
                 (put pieces p (pieces (+ compress swaps -1)))
                 (put pieces (+ compress swaps -1) tmp)
                 (-- swaps) (-- p)))
    (not= at 8) (set ok false))
  (when ok
    # The longest run of zero pieces (the first of equal runs), when it is two or more.
    (var best-start -1) (var best-len 1) (var run-start nil)
    (for k 0 9
      (if (and (< k 8) (zero? (pieces k)))
        (unless run-start (set run-start k))
        (when run-start
          (when (> (- k run-start) best-len) (set best-start run-start) (set best-len (- k run-start)))
          (set run-start nil))))
    (def out @"[")
    (var k 0)
    (while (< k 8)
      (if (= k best-start)
        (do (buffer/push out (if (zero? k) "::" ":")) (+= k best-len))
        (do (buffer/push out (string/format "%x" (pieces k)) (if (< k 7) ":" "")) (++ k))))
    (string (buffer/push out "]"))))

(defn- parse-host [s special]
  (cond
    (string/has-prefix? "[" s)
    (when (string/has-suffix? "]" s) (ipv6 (string/slice s 1 -2)))
    (not special)
    (unless (peg/match '(to (set "\0\t\n\r #/:<>?@[\\]^|")) s)
      (c0-set @"" s))
    (let [host (idna/to-ascii (percent-decode s))]
      (unless (or (nil? host) (empty? host))
        (def v4 (ipv4 host))
        (cond (= v4 :fail) nil v4 v4 host)))))

# --- Paths

(defn- dot? [seg] (index-of (string/ascii-lower seg) ["." "%2e"]))
(defn- dotdot? [seg] (index-of (string/ascii-lower seg) [".." ".%2e" "%2e." "%2e%2e"]))

(defn- push-path
  "Add the path text `text` to the segments `segs`."
  [segs text special]
  (def parts (if special (string/split "/" (string/replace-all "\\" "/" text)) (string/split "/" text)))
  (eachp [i seg] parts
    (def at-end (= i (dec (length parts))))
    (cond
      (dotdot? seg) (do (when (not (empty? segs)) (array/pop segs))
                      (when at-end (array/push segs "")))
      (dot? seg) (when at-end (array/push segs ""))
      (array/push segs (string (path-set @"" seg)))))
  segs)

(defn- split-at [s chars]
  (var best nil)
  (each c chars (when-let [i (string/find c s)] (when (or (nil? best) (< i best)) (set best i))))
  (if best [(string/slice s 0 best) (string/slice s best)] [s ""]))

(defn- parse-url
  "The URL `input` (already cleared) read against `base` (a parsed URL or
  nil): a table {:scheme :userinfo :host :port :segs :opaque :query
  :fragment}, or nil when it is no URL; `relative` reads it as a reference
  without a scheme."
  [input base &opt relative]
  (var rest input)
  (def url @{})
  (defn tail [s special]
    # The query and fragment after a path.
    (def [before-frag frag] (let [i (string/find "#" s)] (if i [(string/slice s 0 i) (string/slice s (inc i))] [s nil])))
    (def [path query] (let [i (string/find "?" before-frag)] (if i [(string/slice before-frag 0 i) (string/slice before-frag (inc i))] [before-frag nil])))
    (put url :query (when query (string ((if special special-query-set query-set) @"" query))))
    (put url :fragment (when frag (string (fragment-set @"" frag))))
    path)
  (defn authority [s special]
    (def [auth after] (split-at s (if special ["/" "\\" "?" "#"] ["/" "?" "#"])))
    # A file URL's host is all of its authority: no user, no port.
    (def file (= (url :scheme) "file"))
    (def at (unless file (last (string/find-all "@" auth))))
    (def userinfo (when at (string/slice auth 0 at)))
    (def hostport (if at (string/slice auth (inc at)) auth))
    (def colon (cond
                 file nil
                 (string/has-prefix? "[" hostport)
                 (when-let [close (string/find "]" hostport)] (string/find ":" hostport close))
                 (string/find ":" hostport)))
    (def host-text (if colon (string/slice hostport 0 colon) hostport))
    (def port-text (when colon (string/slice hostport (inc colon))))
    (def host (cond
                 (not file) (parse-host host-text special)
                 (empty? host-text) ""
                 (let [h (parse-host host-text special)] (if (= h "localhost") "" h))))
    (when (and host (or (not special) file (not (empty? host)))
               (or (nil? port-text) (peg/match '(* (any (range "09")) -1) port-text)))
      (def port (when (and port-text (not (empty? port-text))) (scan-number port-text)))
      (when (or (nil? port) (<= port 65535))
        (put url :userinfo (when (and userinfo (not (empty? userinfo)) (not= userinfo ":"))
                             (def [user pass] (let [i (string/find ":" userinfo)] (if i [(string/slice userinfo 0 i) (string/slice userinfo (inc i))] [userinfo nil])))
                             (string (userinfo-set @"" user) (if (and pass (not (empty? pass))) (string ":" (userinfo-set @"" pass)) ""))))
        (put url :host host)
        (put url :port (unless (= port (special-ports (url :scheme))) port))
        (def path (tail after special))
        (put url :segs (push-path @[] (if (string/has-prefix? "/" path) (string/slice path 1) (if (and special (string/has-prefix? "\\" path)) (string/slice path 1) path)) special))
        (when (and (empty? path) (not special)) (put url :segs @[]))
        url)))
  (def scheme-m (unless relative (peg/match '(* (capture (* (range "az" "AZ") (any (+ (range "az" "AZ" "09") (set "+-.")))) ) ":" (capture (any 1))) rest)))
  (cond
    scheme-m
    (let [[scheme after] scheme-m
          scheme (string/ascii-lower scheme)
          special (not (nil? (special-ports scheme)))]
      (put url :scheme scheme)
      (cond
        (and special base (= scheme (base :scheme)))
        (parse-url after base :relative)
        (and (= scheme "file") (peg/match '(* (set "/\\") (set "/\\")) after))
        (authority (string/slice after 2) special)
        # A file URL without `//` has an empty host and the rest as its path.
        (= scheme "file")
        (let [p (tail after true)]
          (put url :host "")
          (put url :segs (push-path @[] (if (peg/match '(set "/\\") p) (string/slice p 1) p) true))
          url)
        special
        (authority (string/slice after (length (first (peg/match '(capture (any (set "/\\"))) after)))) special)
        (string/has-prefix? "//" after) (authority (string/slice after 2) false)
        (string/has-prefix? "/" after) (do (def p (tail after false))
                                         (put url :host nil)
                                         (put url :segs (push-path @[] (string/slice p 1) false))
                                         url)
        (do (def p (tail after false))
          (put url :opaque (string (c0-set @"" p)))
          url)))
    (nil? base) nil
    (base :opaque) (when (string/has-prefix? "#" rest)
                     (merge-into url base)
                     (put url :fragment (string (fragment-set @"" (string/slice rest 1))))
                     url)
    (let [special (not (nil? (special-ports (base :scheme))))
          slash? |(or (= $ 47) (and special (= $ 92)))]
      (put url :scheme (base :scheme))
      (cond
        (and (> (length rest) 1) (slash? (rest 0)) (slash? (rest 1)))
        # As the crate reads it: past `//`, else past every slash.
        (authority (string/slice rest (if (or (not special) (string/has-prefix? "//" rest)) 2
                                        (length (first (peg/match '(capture (any (set "/\\"))) rest)))))
                   special)
        (and (pos? (length rest)) (slash? (rest 0)))
        (do (merge-into url {:userinfo (base :userinfo) :host (base :host) :port (base :port)})
          (put url :segs (push-path @[] (string/slice (tail rest special) 1) special))
          url)
        (do
          (merge-into url {:userinfo (base :userinfo) :host (base :host) :port (base :port)})
          (cond
            (empty? rest) (do (put url :segs (array/slice (base :segs))) (put url :query (base :query)) url)
            (= (rest 0) 63) (do (tail rest special) (put url :segs (array/slice (base :segs))) url)
            (= (rest 0) 35) (do (tail rest special) (put url :segs (array/slice (base :segs))) (put url :query (base :query)) url)
            (let [segs (array/slice (base :segs) 0 (max 0 (dec (length (base :segs)))))]
              (put url :segs (push-path segs (tail rest special) special))
              url)))))))

(defn- serialize [u]
  # A file path loses its leading empty segments while more than one is left.
  (when (= (u :scheme) "file")
    (while (and (> (length (u :segs)) 1) (empty? (first (u :segs)))) (array/remove (u :segs) 0)))
  (def path (cond
              (u :opaque) (u :opaque)
              (and (empty? (u :segs)) (nil? (special-ports (u :scheme)))) ""
              (string (if (and (nil? (u :host)) (> (length (u :segs)) 1) (empty? (first (u :segs)))) "/." "")
                      "/" (string/join (u :segs) "/"))))
  (string (u :scheme) ":"
          (if (u :host) (string "//" (if (u :userinfo) (string (u :userinfo) "@") "") (u :host)
                                (if (u :port) (string ":" (u :port)) ""))
            "")
          path
          (if (u :query) (string "?" (u :query)) "")
          (if (u :fragment) (string "#" (u :fragment)) "")))

(defn- clear [s]
  (var from 0)
  (var to (length s))
  (while (and (< from to) (<= (s from) 0x20)) (++ from))
  (while (and (> to from) (<= (s (dec to)) 0x20)) (-- to))
  (string/join (peg/match '(any (+ (set "\t\n\r") (capture (some (if-not (set "\t\n\r") 1))))) (string/slice s from to))))

(defn join
  ```The reference `ref` joined to the absolute URL `base` as the url crate's
  `Url::join` writes it; nil where it fails (no host, a bad port or
  address).```
  [base ref]
  (when-let [b (parse-url (clear base) nil)
             u (parse-url (clear ref) b)]
    (serialize u)))
