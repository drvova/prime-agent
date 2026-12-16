# Provider contract: receive visible history, return {:kind :eval|:final :text "..."}.
# Evaluation is injected so an eventual native supervisor can enforce isolation.
# The trusted test evaluator is NOT suitable for untrusted model code.
(defn agent-turn [ctx provider evaluate prompt budget]
  (assert (and (int? budget) (> budget 0)) "positive step budget required")
  (record-entry ctx :user prompt)
  (var result {:status :budget :text "step budget exhausted"})
  (var finished false)
  (for step 0 budget
    (unless finished
      (def reply (provider (visible-history ctx)))
      (def kind (get reply :kind))
      (def text (get reply :text))
      (assert (string? text) "provider response must contain text")
      (case kind
        :final
        (do
          (record-entry ctx :assistant text)
          (set result {:status :complete :text text})
          (set finished true))
        :eval
        (do
          (record-entry ctx :eval text)
          (def outcome
            (try
              [:ok (string (evaluate text))]
              ([err] [:error (string err)])))
          (record-entry ctx :tool (string (if (= :ok (outcome 0)) ":ok " ":error ") (outcome 1))))
        (error "unsupported provider response kind"))))
  result)
