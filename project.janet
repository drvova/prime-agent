# Prime Agent, Janet port. No third-party Janet dependencies: only the
# thin native shims below (TLS over OpenSSL; kernel time slices), linked against the system's OpenSSL.
(declare-project
  :name "prime-agent"
  :description "Prime Agent: a recursive language-model agent with a sandboxed Janet kernel."
  :dependencies [])

(declare-native
  :name "tls"
  :source ["csrc/tls.c"]
  :lflags ["-lssl" "-lcrypto"])

(declare-native
  :name "slice"
  :source ["csrc/slice.c"]
  :lflags ["-lpthread"])

(declare-source
  :prefix "prime-agent"
  :source ["src"])
