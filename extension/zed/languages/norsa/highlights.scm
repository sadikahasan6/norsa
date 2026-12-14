; Based on tree-sitter-html's grammar node names, with Norsa additions.

(tag_name) @tag
(erroneous_end_tag_name) @tag.error
(doctype) @tag.doctype
(attribute_name) @attribute
(attribute_value) @string
(comment) @comment

["<" ">" "</" "/>" "{"] @punctuation.bracket

; HTML raw-text node for JavaScript in ordinary script tags.

; Control-flow directives in template text: {#if}, {#each}, {:else}, {/if}.
((text) @keyword.control
  (#match? @keyword.control "^\\{[#:/][^}]*\\}$"))

; Norsa's script blocks use the HTML grammar's script_element node. Restrict
; this injection to the custom tag; ordinary script tags are left to HTML's
; own query configuration.
((script_element
  (start_tag (tag_name) @_tag)
  (raw_text) @injection.content)
 (#eq? @_tag "norsa:script")
 (#set! injection.language "javascript"))

; Server data blocks hold `name: SQL` declarations; inject SQL into their text.
((element
  (start_tag (tag_name) @_tag)
  (text) @injection.content)
 (#eq? @_tag "norsa:data")
 (#set! injection.language "sql"))

; Control-flow directives in template text: {#if}, {#each}, {:else}, {/if}.
((text) @keyword.control
  (#match? @keyword.control "\\{[#:/][^}]*\\}"))
