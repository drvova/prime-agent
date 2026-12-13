# The `token-exchange` provider-auth descriptor and its exchange (pa-core
# `auth/descriptor.rs`'s token-exchange arm and `auth/token_exchange.rs`'s
# token request): a models.json provider whose `auth` block declares the
# `token-exchange` strategy trades its stored long-lived credential (the
# auth.json `token_exchange` entry: refresh, accountId, orgId) for a
# short-lived token at the endpoint the descriptor names. The request's
# headers and body are templates over the stored fields (`{{refresh}}`,
# `{{accountId}}`, `{{orgId}}`); the answer is read through the descriptor's
# JSON pointers. The resolver that caches the token in auth.json and counts
# the exchanges is src/auth.janet's.

(import ../std/http :as http)
(import ../std/json :as json)
(import ./descriptor_oauth :as descriptor)

(def- default-timeout-ms 10000)
(def- max-timeout-ms 60000)
(def- placeholders ["refresh" "accountId" "orgId"])
(def- methods ["GET" "POST" "PUT"])

# The fields only the `oauth` strategy declares (descriptor.rs
# `reject_foreign_fields`), in the order that check reads them.
(def- oauth-fields ["authorizationUrl" "deviceAuthorizationUrl" "clientId" "clientSecret" "scopes"
                    "redirect" "audience" "extraAuthParams"])

(defn render-template
  ```The template with each `{{name}}` replaced by `(lookup name)` (which
  raises for a name it does not serve); an unterminated `{{` is an error.```
  [template lookup]
  (def out @"")
  (var rest template)
  (while (def start (string/find "{{" rest))
    (buffer/push out (string/slice rest 0 start))
    (def after (string/slice rest (+ start 2)))
    (def end (or (string/find "}}" after) (error "a template has an unterminated \"{{\"")))
    (buffer/push out (lookup (string/trim (string/slice after 0 end))))
    (set rest (string/slice after (+ end 2))))
  (string out rest))

(defn- render-json
  # Every string inside a JSON body template, rendered.
  [template lookup]
  (cond
    (string? template) (render-template template lookup)
    (indexed? template) (map |(render-json $ lookup) template)
    (dictionary? template) (tabseq [[k v] :pairs template] k (render-json v lookup))
    template))

(defn- known-placeholder
  # The load-time check: only the stored credential's fields render.
  [name]
  (unless (index-of name placeholders)
    (errorf "unknown template placeholder \"{{%s}}\" (use {{refresh}}, {{accountId}}, or {{orgId}})" name))
  "")

(defn- header-name [field name]
  (unless (and (string? name) (peg/match '(* (some (+ (range "az" "AZ" "09") (set "!#$%&'*+-.^_`|~"))) -1) name))
    (errorf "\"%s\" is not a valid header name" field))
  name)

(defn- validate [block]
  (def at (fn [k] (let [v (get block k)] (unless (= v :null) v))))
  (when-let [field (find at oauth-fields)]
    (errorf "\"%s\" applies only to the \"oauth\" strategy" field))
  (def token-url (descriptor/endpoint-url "tokenUrl" (or (at "tokenUrl") (error "\"tokenUrl\" is required for \"token-exchange\""))))
  (def token-path (descriptor/json-pointer "tokenPath" (or (at "tokenPath") (error "\"tokenPath\" is required for \"token-exchange\""))))
  (def expiry
    (match [(at "expiresAtPath") (at "expiresInPath")]
      [(a (string? a)) (b (string? b))] (error "set one of \"expiresAtPath\" and \"expiresInPath\", not both")
      [(a (string? a)) _] [:at (descriptor/json-pointer "expiresAtPath" a)]
      [_ (b (string? b))] [:in (descriptor/json-pointer "expiresInPath" b)]
      _ [:unknown]))
  (def header (at "header"))
  (def timeout-ms (or (at "timeoutMs") default-timeout-ms))
  (unless (and (int? timeout-ms) (<= 1 timeout-ms max-timeout-ms))
    (errorf "\"timeoutMs\" must be between 1 and %d" max-timeout-ms))
  (def method (or (at "method") "POST"))
  (unless (index-of method methods) (error "\"method\" must be GET, POST or PUT"))
  (def headers (or (at "requestHeaders") {}))
  (eachp [name template] headers
    (header-name name name)
    (render-template template known-placeholder))
  (def body (at "requestBody"))
  (def encoding (at "requestEncoding"))
  (def request-body
    (cond
      (and (nil? body) (nil? encoding)) nil
      (nil? body) (error "\"requestEncoding\" needs a \"requestBody\"")
      (= method "GET") (error "a GET token request carries no \"requestBody\"")
      (index-of encoding [nil "json"]) (do (render-json body known-placeholder) [:json body])
      (= encoding "form")
      (do (unless (dictionary? body) (error "a form \"requestBody\" must be an object"))
        (eachp [_ template] body
          (unless (string? template) (error "a form \"requestBody\" holds only string values"))
          (render-template template known-placeholder))
        [:form (sort (pairs body))])
      (error "\"requestEncoding\" must be json or form")))
  {:token-url token-url :method method :request-headers (sort (pairs headers)) :request-body request-body
   :token-path token-path
   :refresh-path (when-let [p (at "refreshPath")] (descriptor/json-pointer "refreshPath" p))
   :expiry expiry
   :header-name (if header (header-name "header.name" (header "name")) "Authorization")
   :header-prefix (if header (get header "prefix" "") "Bearer ")
   :timeout (/ timeout-ms 1000)})

(defn spec
  ```The provider's validated `token-exchange` descriptor from `agent-dir`'s
  models.json, or nil when its `auth` block declares another strategy (or
  none); an invalid block is an error with the Rust release's wording.```
  [agent-dir provider]
  (def block (get-in (descriptor/models-config agent-dir) [provider "auth"]))
  (when (and (dictionary? block) (= "token-exchange" (block "strategy")))
    (try (validate block)
      ([err] (errorf "Provider %s: invalid \"auth\": %s" provider err)))))

(defn exchange
  ```Run spec `s`'s token request for the stored `token_exchange` credential
  `stored` (an auth.json entry) under launch environment `env`:
  [:ok {:access :expires :refresh}] or [:error reason], the reason naming no
  URL, body, header or credential: only fixed sentences, field names and
  the status code.```
  [s stored env]
  (defn lookup [name]
    (def missing (fn [field] (errorf "the stored credential has no %s" field)))
    (case name
      "refresh" (get stored "refresh" "")
      "accountId" (or (stored "accountId") (missing "accountId"))
      "orgId" (or (stored "orgId") (missing "orgId"))
      (errorf "unknown template placeholder %s" name)))
  (def [rendered request]
    (protect
      (let [headers @{"Accept" "application/json"}]
        (each [name template] (s :request-headers) (put headers name (render-template template lookup)))
        (def body
          (match (s :request-body)
            [:json template] (do (put headers "Content-Type" "application/json")
                               (json/encode-string (render-json template lookup)))
            [:form fields] (do (put headers "Content-Type" "application/x-www-form-urlencoded")
                             (descriptor/form-encode (map (fn [[k v]] [k (render-template v lookup)]) fields)))
            nil nil))
        {:headers headers :body body})))
  (if (not rendered)
    [:error (string request)]
    (let [url (s :token-url)
          [sent r] (protect (http/request (s :method) url
                                          (merge request {:timeout (s :timeout)
                                                          :proxy (http/proxy-for env (http/parse-url url))})))
          body (when sent (let [[ok d] (protect (json/decode (r :body) :string))] (when ok d)))]
      (cond
        (not sent) [:error (if (string/find "deadline" (string r))
                             (string/format "the token endpoint did not answer within %dms" (math/round (* 1000 (s :timeout))))
                             "the token endpoint could not be reached")]
        (not (<= 200 (r :status) 299)) [:error (string/format "the token endpoint answered HTTP %d" (r :status))]
        (nil? body) [:error "the token endpoint answered without a JSON body"]
        (let [[ok token] (protect (descriptor/token-answer s body))]
          (if ok [:ok token] [:error (string token)]))))))
