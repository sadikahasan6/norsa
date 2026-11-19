((script_element
  (start_tag (tag_name) @_tag)
  (raw_text) @injection.content)
 (#eq? @_tag "norsa:script")
 (#set! injection.language "javascript"))

; Template expressions are JavaScript expressions. Tree-sitter HTML exposes
; their contents as text nodes, so inject only where a brace-delimited
; expression occupies a complete text node.
((text) @injection.content
  (#match? @injection.content "^\\{[^{}]+\\}$")
  (#set! injection.language "javascript"))
