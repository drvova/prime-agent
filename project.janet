# Prime Agent, Janet port. No third-party Janet dependencies: only the two
# thin native shims below, linked against the system's OpenSSL.
(declare-project
  :name "prime-agent"
  :description "Prime Agent: a recursive language-model agent with a sandboxed Janet kernel."
  :dependencies [])

(declare-native
  :name "tls"
  :source ["csrc/tls.c"]
  :lflags ["-lssl" "-lcrypto"])

(declare-source
  :prefix "prime-agent"
  :source ["src"])
