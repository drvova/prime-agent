# The civil calendar and the time zone a shell's TZ names, for the built-in
# shell's utilities (jq's `localtime` and `strflocaltime`). A shell's time
# zone is data, its TZ variable, never the process's: a zone is read from
# the TZif file under /usr/share/zoneinfo that TZ names (`Area/City`,
# `:Area/City`, or a path), or from a POSIX rule (`EST5EDT`,
# `<+03>-3`, `CET-1CEST,M3.5.0,M10.5.0/3`); an unset or empty TZ is the
# machine's /etc/localtime, and a TZ that names nothing readable is UTC, as
# glibc takes it.

(def- zoneinfo "Where TZ's zone names are found." "/usr/share/zoneinfo")

(defn days-from-civil
  "The days from 1970-01-01 to year `y`, month `m` (1..12), day `d` (Howard Hinnant's algorithm)."
  [y m d]
  (def y (if (<= m 2) (dec y) y))
  (def era (math/floor (/ y 400)))
  (def yoe (- y (* era 400)))
  (def doy (+ (math/floor (/ (+ (* 153 (+ m (if (> m 2) -3 9))) 2) 5)) (dec d)))
  (def doe (+ (* yoe 365) (math/floor (/ yoe 4)) (- (math/floor (/ yoe 100))) doy))
  (+ (* era 146097) doe -719468))

(defn- leap? [y] (and (= 0 (% y 4)) (or (not= 0 (% y 100)) (= 0 (% y 400)))))

(defn- parse-rule
  ```A POSIX TZ rule: {:std name :std-offset seconds east of UTC :dst name
  :dst-offset :start :end}, a change being [:month m week day secs],
  [:julian n secs] (1..365, no leap day) or [:day n secs] (0..365); nil
  when `s` is not one.```
  [s]
  (def g
    ~{:name (+ (* "<" (<- (some (if-not ">" 1))) ">") (<- (between 3 64 (range "az" "AZ"))))
      :hms (* (number (between 1 3 (range "09"))) (? (* ":" (number (2 (range "09"))))) (? (* ":" (number (2 (range "09"))))))
      :offset (/ (* (<- (? (set "+-"))) (group :hms))
                 ,(fn [sign [h m sec]] (* (if (= sign "-") -1 1) (+ (* 3600 h) (* 60 (or m 0)) (or sec 0)))))
      :time (? (* "/" :offset))
      :date (+ (/ (* "M" (number (between 1 2 (range "09"))) "." (number (range "15")) "." (number (range "06")) (group :time))
                  ,(fn [m w d t] [:month m w d (get t 0 7200)]))
               (/ (* "J" (number (between 1 3 (range "09"))) (group :time)) ,(fn [n t] [:julian n (get t 0 7200)]))
               (/ (* (number (between 1 3 (range "09"))) (group :time)) ,(fn [n t] [:day n (get t 0 7200)])))
      :main (* :name :offset (? (* :name (? :offset) (? (* "," :date "," :date)))) -1)})
  (when-let [m (peg/match g s)]
    (def [std std-off dst a b c] m)
    # A rule's offsets are west of UTC; a zone's are east.
    (def dst-off (if (number? a) a (- std-off 3600)))
    (def [start end] (cond (number? a) [b c] a [a b] [nil nil]))
    {:std std :std-offset (- std-off) :dst dst :dst-offset (- dst-off)
     :start (or start (when dst [:month 3 2 0 7200])) :end (or end (when dst [:month 11 1 0 7200]))}))

(defn- change-at
  "The UTC second a rule's change `c` falls on in year `y`, given the offset in force before it."
  [c y offset]
  (def jan1 (days-from-civil y 1 1))
  (def [kind a b d secs] c)
  (def day
    (case kind
      :julian (+ jan1 (dec a) (if (and (leap? y) (> a 59)) 1 0))
      :day (+ jan1 a)
      :month (let [first (days-from-civil y a 1)
                   weekday (% (+ 4 first) 7)
                   in-month (- (days-from-civil (if (= a 12) (inc y) y) (if (= a 12) 1 (inc a)) 1) first)
                   k (+ (% (+ (- d weekday) 7) 7) (* 7 (dec b)))]
               (+ first (if (>= k in-month) (- k 7) k)))))
  (- (+ (* 86400 day) (if (= kind :month) secs b)) offset))

(defn- rule-at
  "What `rule` says at UTC second `t`: [offset dst? abbreviation]."
  [rule t]
  (if (nil? (rule :dst))
    [(rule :std-offset) false (rule :std)]
    (let [y ((os/date (+ t (rule :std-offset))) :year)
          start (change-at (rule :start) y (rule :std-offset))
          end (change-at (rule :end) y (rule :dst-offset))
          dst (if (< start end) (and (>= t start) (< t end)) (not (and (>= t end) (< t start))))]
      (if dst [(rule :dst-offset) true (rule :dst)] [(rule :std-offset) false (rule :std)]))))

(defn- parse-tzif
  "A zone from the bytes of a TZif file: {:times :kinds :types [[offset dst? abbr]] :rule}, nil when not one."
  [b]
  (when (and (>= (length b) 44) (= "TZif" (string/slice b 0 4)))
    (defn int-at [at size]
      (var v 0)
      (for k 0 size (set v (+ (* v 256) (b (+ at k)))))
      (if (>= v (math/pow 2 (dec (* 8 size)))) (- v (math/pow 2 (* 8 size))) v))
    (defn counts [at] (map |(int-at (+ at 20 (* 4 $)) 4) (range 6)))
    # Version 2 and later repeat the data with 64-bit times after the first block.
    (def v1 (counts 0))
    (def [_ _ leap1 time1 type1 char1] v1)
    (def v1-size (+ (* 5 time1) (* 6 type1) char1 (* 8 leap1) (v1 0) (v1 1)))
    (def v2 (and (not= (b 4) 0) (>= (length b) (+ 88 v1-size))))
    (def head (if v2 (+ 44 v1-size) 0))
    (def tsize (if v2 8 4))
    (def [isut isstd leaps times types chars] (counts head))
    (var at (+ head 44))
    (def tlist (seq [k :range [0 times]] (int-at (+ at (* k tsize)) tsize)))
    (+= at (* times tsize))
    (def kinds (seq [k :range [0 times]] (b (+ at k))))
    (+= at times)
    (def raw-types (seq [k :range [0 types]] [(int-at (+ at (* 6 k)) 4) (not= 0 (b (+ at (* 6 k) 4))) (b (+ at (* 6 k) 5))]))
    (+= at (* 6 types))
    (def abbrs (string/slice b at (+ at chars)))
    (+= at (+ chars (* leaps (+ tsize 4)) isstd isut))
    (def footer (when (and v2 (= (get b at) 10))
                  (let [end (string/find "\n" b (inc at))] (when end (string/slice b (inc at) end)))))
    {:times tlist :kinds kinds
     :types (map (fn [[off dst k]] [off dst (string/slice abbrs k (or (string/find "\0" abbrs k) (length abbrs)))]) raw-types)
     :rule (when (and footer (not= footer "")) (parse-rule footer))}))

(def- utc {:types [[0 false "UTC"]] :times [] :kinds []})

(def- zones "The zones read, by TZ value." @{})

(defn zone
  "The zone TZ value `tz` names (nil: unset)."
  [tz]
  (def key (or tz ""))
  (or (zones key)
      (let [name (string/triml key ":")
            path (cond (= name "") "/etc/localtime" (string/has-prefix? "/" name) name (string zoneinfo "/" name))
            bytes (unless (or (string/find ".." name) (and (not= name "") (parse-rule name) (not (os/stat path))))
                    (try (slurp path) ([_] nil)))
            z (or (and bytes (parse-tzif bytes))
                  (when-let [r (parse-rule name)] {:types [] :times [] :kinds [] :rule r})
                  utc)]
        # A few zones are all any script names; the table stays small.
        (when (< (length zones) 64) (put zones key z))
        z)))

(defn at
  "What zone `z` says at UTC second `t`: [offset-east-of-UTC dst? abbreviation]."
  [z t]
  (def times (z :times))
  (cond
    (and (z :rule) (or (empty? times) (>= t (last times)))) (rule-at (z :rule) t)
    (or (empty? times) (< t (first times)))
    (or (find |(not ($ 1)) (z :types)) (first (z :types)))
    (do (var lo 0) (var hi (dec (length times)))
      # The last change at or before t.
      (while (< lo hi)
        (def mid (math/ceil (/ (+ lo hi) 2)))
        (if (<= (times mid) t) (set lo mid) (set hi (dec mid))))
      ((z :types) ((z :kinds) lo)))))

(defn standard-name
  "The zone's standard-time abbreviation (C's tzname[0])."
  [z]
  (or (get-in z [:rule :std])
      (get (last (filter |(not ($ 1)) (z :types))) 2)
      "UTC"))
