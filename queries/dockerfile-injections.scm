; zile's own: the shell after RUN, CMD and ENTRYPOINT is bash, each one
; parsed on its own; so is a RUN heredoc (`RUN <<EOF`).

((shell_command) @injection.content
  (#set! injection.language "bash")
  (#set! injection.separate))

((run_instruction
  (heredoc_block) @injection.content)
  (#set! injection.language "bash")
  (#set! injection.separate))
