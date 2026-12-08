# The recursive language-model loop: the session engine's entry.
#
# A session pairs a kernel with a conversation. A turn binds the user's
# message to `prompt` in the kernel, then alternates model turns and `eval`
# cells until the model answers without code, calls `end-turn`, or the step
# limit is reached. `rlm-spawn` runs the same loop for a child session on its
# own kernel thread, with a narrower reach, and returns its final answer.
#
# The engine lives in src/engine/, a module per concern; this module is its
# public face, so callers keep one import.

(import ./engine/session :prefix "" :export true)
(import ./engine/turn :prefix "" :export true)
(import ./engine/family :prefix "" :export true)
