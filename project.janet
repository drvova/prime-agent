# Prime Agent, Janet port. No third-party Janet dependencies: only the
# thin native shims below (TLS and SHA-256 over OpenSSL; kernel time slices; raw TTY; atomic path exchange; a stream connect), linked against the system's OpenSSL.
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

(declare-native
  :name "tty"
  :source ["csrc/tty.c"])

(declare-native
  :name "fs"
  :source ["csrc/fs.c"])

(declare-native
  :name "socket"
  :source ["csrc/socket.c"])

(declare-source
  :prefix "prime-agent"
  :source ["src"])
