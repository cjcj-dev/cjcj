;; never returns: used to prove the Worker timeout terminates runaway programs
(module
  (memory (export "memory") 1)
  (func (export "_start") (loop $l (br $l))))
