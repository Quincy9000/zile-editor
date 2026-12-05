; zile's own, after the grammar's: the names an instruction sets, images,
; stage names, ports and flags.

(arg_instruction
  name: (_) @property)

(env_pair
  name: (_) @property)

(label_pair
  key: (_) @property)

(image_name) @type

(image_alias) @label

(expose_port) @number

[
  (param)
  (mount_param)
] @attribute

"=" @operator

(line_continuation) @punctuation
