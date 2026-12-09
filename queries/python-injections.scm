; zile's own: a string that holds SQL (`sql/embedded.zig` decides) is
; highlighted as SQL, each on its own; the parts between an f-string's {}s
; and the strings that go on from it ("select ..." " from ...") too.

((string
  (string_content) @injection.content) @_sql
  (#sql-string? @_sql)
  (#set! injection.language "sql")
  (#set! injection.separate))

((concatenated_string
  (string (string_content) @injection.content)) @_sql
  (#sql-string? @_sql)
  (#set! injection.language "sql")
  (#set! injection.separate))
