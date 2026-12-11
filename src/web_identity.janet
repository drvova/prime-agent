# What the web tools present to a site, and the model `web-automate` may
# spend, from the user's global `web.crawl` settings (pa-core's
# web_crawl/identity.rs and automate.rs `Model::resolve`). Read at each
# call, never from the model: a repository's settings cannot change them.
#
# The identity is the user agent (Prime Agent's own unless the user names
# one, or asks for a different real browser's each time), extra headers,
# cookies for the crawled site, proxies and HTTP Basic credentials. A
# browser gets the user agent, headers, cookies (for the page's URL) and
# the first proxy, never the Basic credentials, which it would send to
# every host. Unset, nothing changes: the tools say they are Prime Agent.
#
# The session's host serves it as the host call "web.crawl" (`serve`):
# the kernel asks with {:ai true} when it needs the model, whose key is the
# credential the user configured for the provider `keyFrom` names, read
# from the session's auth storage at that call and held only for it.

(import ./settings :as settings)
(import ./auth :as auth)
(import ./std/http :as http)

(def user-agent
  "What the web tools announce themselves as unless the user's settings say otherwise."
  "Mozilla/5.0 (compatible; prime-agent web.crawl; +https://github.com/PrimeIntellect-ai/prime-agent)")

(def- browser-agents
  "Real browsers' user agents, one taken at random when the user asks for rotation."
  ["Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
   "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Safari/605.1.15"
   "Mozilla/5.0 (X11; Linux x86_64; rv:133.0) Gecko/20100101 Firefox/133.0"
   "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:133.0) Gecko/20100101 Firefox/133.0"])

(def off
  "Why `web-automate` does not run until the user turns it on (pa-core's words)."
  "web-automate and web-crawl automate: are off: they spend model tokens on the user's account, so only the user can turn them on, with the global web.crawl.ai setting ({\"endpoint\": an OpenAI-compatible chat-completions URL, \"model\": ..., \"keyFrom\": a configured provider id}); do the steps yourself with web-crawl actions: instead")

(defn- header-value [key v]
  (when (or (not (string? v)) (string/find "\n" v) (string/find "\r" v))
    (errorf "the web.crawl.%s setting is not a valid header value" key))
  v)

(defn identity
  ```The identity the `web.crawl` settings `crawl` (a dictionary, or nil)
  give: {:user-agent :headers :cookies :proxies :site-headers :robots :changed},
  `site-headers` being what a plain request adds (the cookies as Cookie,
  the Basic credentials as Authorization), `robots` whether a crawl obeys
  robots.txt (`respectRobotsTxt`, default true) and `changed` whether any
  setting changes what a site sees. Raises naming a setting that is wrong.```
  [crawl]
  (def crawl (or crawl {}))
  (def headers @{})
  (eachp [name v] (or (crawl :headers) {})
    (def name (string name))
    (unless (peg/match '(* (some (+ (range "az" "AZ" "09") (set "!#$%&'*+-.^_`|~"))) -1) name)
      (errorf "the web.crawl.headers setting names %j" name))
    (when (index-of (string/ascii-lower name) ["host" "cookie"])
      (errorf "the web.crawl.headers setting may not set %s; cookies go in web.crawl.cookies" (string/ascii-lower name)))
    (put headers name (header-value "headers" v)))
  (def cookies (when-let [c (crawl :cookies)] (let [c (string/trim c)] (when (not (empty? c)) (header-value "cookies" c)))))
  (def proxies
    (seq [p :in (or (crawl :proxies) [])]
      (def scheme (get (peg/match '(* (<- (some (range "az" "AZ" "09" "++" "--" ".."))) "://" 1) p) 0))
      (unless scheme (errorf "the web.crawl.proxies entry %j: relative URL without a base" p))
      (unless (index-of scheme ["http" "https" "socks5" "socks5h"])
        (errorf "the web.crawl.proxies entry %j must be one of http://, https://, socks5://, socks5h://" p))
      p))
  (def ua (cond (crawl :userAgent) (header-value "userAgent" (crawl :userAgent))
                (crawl :rotateUserAgent) (browser-agents (math/floor (* (math/random) (length browser-agents))))
                user-agent))
  (def site-headers (merge headers (if cookies {"Cookie" cookies} {})
                           (if-let [a (crawl :auth)]
                             {"Authorization" (string "Basic " (http/base64 (string (a :username) ":" (a :password))))}
                             {})))
  {:user-agent ua :headers (table/to-struct headers) :cookies cookies :proxies (tuple/slice proxies)
   :site-headers site-headers :robots (not= false (crawl :respectRobotsTxt))
   :changed (truthy? (or (= false (crawl :respectRobotsTxt)) (crawl :userAgent) (crawl :rotateUserAgent)
                         (not (empty? headers)) cookies (not (empty? proxies)) (crawl :stealth)
                         (crawl :fingerprint) (crawl :auth)))})

(defn- local-host? [host]
  (or (= host "localhost") (= host "::1") (string/has-prefix? "127." host)))

(defn model
  ```The model `web.crawl.ai` (`ai`, a dictionary or nil) names, with its
  key read through `read-key` (fn [provider] -> key or nil) when `keyFrom`
  names a provider: {:endpoint :model :key}. Raises with `off` when the
  setting is unset or incomplete, and for an endpoint that is not https (or
  http to this machine) or a provider with no credential.```
  [ai read-key]
  (unless ai (error off))
  (def text |(let [v (get ai $)] (when (and (string? v) (not (empty? (string/trim v)))) (string/trim v))))
  (def endpoint (text :endpoint))
  (def name (text :model))
  (unless (and endpoint name) (error (string off " (web.crawl.ai needs both endpoint and model)")))
  (def u (try (http/parse-url endpoint) ([_] (errorf "the web.crawl.ai endpoint %j: relative URL without a base" endpoint))))
  (unless (or (= (u :scheme) "https") (local-host? (u :host)))
    (errorf "the web.crawl.ai endpoint must be https (or http to this machine); got %s://" (u :scheme)))
  (def provider (text :keyFrom))
  {:endpoint endpoint :model name
   :key (when provider
          (or (read-key provider)
              (errorf "web.crawl.ai keyFrom %j: no credential is configured for that provider (/login or its API key setting)" provider)))})

(defn serve
  ```Serve the host call "web.crawl" for a session of agent dir `dir` (nil:
  none, so no settings and no stored keys) and `scope`: {:identity ...}
  from the global settings, and with payload :ai the model too ({:model
  ...}, raising as `model` does).```
  [dir scope payload]
  (def crawl (when dir (get-in (settings/open dir) [:global :web :crawl])))
  {:identity (identity crawl)
   :model (when (payload :ai)
            (model (get crawl :ai)
                   |(when dir (get (auth/api-key scope (string dir "/auth.json") $) :key))))})
