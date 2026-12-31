# (file, line, name) rows of every cryptographic asset of a CycloneDX document, at any depth, as the
# tsv of the CBOM fixtures: header, then one line per distinct row; fields outside U+0020..U+007E and
# the backslash written as \uXXXX per UTF-16 code unit (lower-case hex); sorted by file, then line
# (numeric, empty first), then name. Usage: jq -r -f rows.jq <document>
def hex4:
  [ ((. / 4096) | floor) % 16, ((. / 256) | floor) % 16, ((. / 16) | floor) % 16, . % 16 ]
  | map("0123456789abcdef"[.:(. + 1)]) | add | "\\u" + .;
def units:
  if . > 65535 then (. - 65536) as $c | (55296 + (($c / 1024) | floor)), (56320 + ($c % 1024)) else . end;
def encode:
  tostring | explode
  | map(if . < 32 or . > 126 or . == 92 then (units | hex4) else ([.] | implode) end)
  | join("");
def walkcomponents:
  (.components? // []) | if type == "array" then .[] else empty end
  | objects | (., walkcomponents);

[ walkcomponents
  | select(.type == "cryptographic-asset")
  | . as $c
  | ((.evidence? // {}) | (.occurrences? // [])) | if type == "array" then .[] else empty end
  | objects
  | { file: (.location // "" | encode),
      line: (if .line == null then "" else (.line | tostring) end),
      name: ($c.name // "" | encode) } ]
| unique_by([.file, .line, .name])
| sort_by([.file, (if .line == "" then -1 else (.line | tonumber) end), .name])
| ("file\tline\tname", (.[] | "\(.file)\t\(.line)\t\(.name)"))
