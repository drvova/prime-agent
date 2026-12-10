# Azure OpenAI Responses (`azure-openai-responses`, pa-ai
# azure_openai_responses.rs): a Responses request posted to the resource's
# v1 route, `<resource>/openai/v1/responses?api-version=<version>`, with the
# deployment named in the body and the key in an `api-key` header. The
# conversion and the stream are the Responses provider's.
#
# Where the endpoint comes from, first found wins: the request's
# :azure-base-url, AZURE_OPENAI_BASE_URL, the request's
# :azure-resource-name or AZURE_OPENAI_RESOURCE_NAME (as
# https://<name>.openai.azure.com/openai/v1), the model's base URL. The
# version: :azure-api-version, AZURE_OPENAI_API_VERSION, else "v1". The
# deployment: :azure-deployment-name, else the model's entry in
# AZURE_OPENAI_DEPLOYMENT_NAME_MAP ("model=deployment,..."), else the
# model id. Variables are read from the session scope's environment.

(import ../turn :as turn)
(import ./openai-responses :as responses)
(import ../../std/http :as http)

(defn- setting [request key env var-name]
  (or (let [v (request key)] (unless (empty? (string/trim (or v ""))) (string/trim v)))
      (let [v (get env var-name)] (unless (empty? (string/trim (or v ""))) (string/trim v)))))

(defn deployment-name
  "The deployment a request names for `model`."
  [model request env]
  (or (request :azure-deployment-name)
      (some (fn [entry]
              (def i (string/find "=" entry))
              (when i
                (def id (string/trim (string/slice entry 0 i)))
                (def name (string/trim (string/slice entry (inc i))))
                (when (and (= id (model :id)) (not (empty? name))) name)))
            (string/split "," (get env "AZURE_OPENAI_DEPLOYMENT_NAME_MAP" "")))
      (model :id)))

(defn- normalize-base [base]
  # An Azure resource's bare or /openai URL takes the v1 route.
  (def trimmed (string/trimr (string/trim base) "/"))
  (def u (try (http/parse-url trimmed) ([_] (errorf "provider: Invalid Azure OpenAI base URL: %s" base))))
  (def path (string/trimr (first (string/split "?" (u :target))) "/"))
  (if (and (or (string/has-suffix? ".openai.azure.com" (u :host))
               (string/has-suffix? ".cognitiveservices.azure.com" (u :host)))
           (or (empty? path) (= path "/openai")))
    (string (u :scheme) "://" (u :host)
            (if (= (u :port) (if (= (u :scheme) "https") 443 80)) "" (string ":" (u :port)))
            "/openai/v1")
    trimmed))

(defn responses-url
  "The URL a request posts to (see the module comment for where it comes from)."
  [model request env]
  (def version (or (setting request :azure-api-version env "AZURE_OPENAI_API_VERSION") "v1"))
  (def base (or (setting request :azure-base-url env "AZURE_OPENAI_BASE_URL")
                (when-let [r (setting request :azure-resource-name env "AZURE_OPENAI_RESOURCE_NAME")]
                  (string "https://" r ".openai.azure.com/openai/v1"))
                (let [b (get model :base-url "")] (unless (empty? b) b))
                (error "provider: Azure OpenAI base URL is required. Set AZURE_OPENAI_BASE_URL or AZURE_OPENAI_RESOURCE_NAME, or give the model a base URL.")))
  (string (string/trimr (normalize-base base) "/") "/responses?api-version=" version))

(defn stream-turn
  "Run one turn against an Azure OpenAI resource."
  [target request on-event]
  (def model (target :model))
  (def env (or (target :env) {}))
  (turn/stream (merge target {:base (responses-url model request env)}) ""
               (turn/merge-headers (get model :headers {}) (get request :headers {}) {"api-key" (or (target :key) "")})
               (responses/build-params model request (deployment-name model request env)) request on-event
               |(responses/parse-stream $0 model $1)))
