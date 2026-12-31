# Secret pre-check on the final CBOM file: the rules TYPE_VALUE, PEM_PRIVATE_KEY and JWK_PRIVATE of the
# upload gate, wider where the two implementations could differ. One hit per RFC 6901 pointer, in
# document order. Member names are never judged.
# Usage: jq -r -f secret-check.jq <file>                          -> one line "<RULE>\t<pointer>" per hit
#        jq -r -f secret-check.jq --arg format annotation <file> -> one line "<n>\t<list>": n hits, and for
#          the first 20 "<RULE> <pointer>" joined by "; ", each pointer cut to 200 characters and every
#          character outside A-Z a-z 0-9 / _ ~ . - replaced by "?"
# Uses jq 1.6 features only.
def ws: "[\t\n\u000b\f\r \u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]";
def secrettype:
  type == "string"
  and test("^" + ws + "*(private-key|secret-key|key|shared-secret|seed|password|credential|token)" + ws + "*$"; "i");
def pem:
  test("-----BEGIN ([A-Z]+ )*PRIVATE KEY-----[\\s\\S]*[A-Za-z0-9+/]{40}");
def privatejwk:
  type == "object" and (.kty | type) == "string" and (.d | type) == "string" and (.d | length) > 0;
def jwk:
  (sub("^" + ws + "+"; "") | sub(ws + "+$"; "")) as $t
  | if ($t | startswith("{")) and ($t | endswith("}")) then
      ((try ($t | fromjson | [.]) catch null)) as $parsed
      | if $parsed != null then
          ($parsed[0] | privatejwk or (type == "object" and (.keys | type) == "array" and any(.keys[]; privatejwk)))
        else
          (($t | contains("\"kty\"")) and ($t | contains("\"d\""))) or ($t | contains("\\u"))
        end
    else false end;
def pointer: map(if type == "number" then tostring else gsub("~"; "~0") | gsub("/"; "~1") end) | "/" + join("/");
def secretvalueat($p):
  . as $doc
  | if ($p | length) >= 2 and $p[-1] == "value" and $p[-2] == "relatedCryptoMaterialProperties" then
      ($doc | getpath($p[:-1])) as $rcmp
      | ($rcmp | type) == "object" and ($rcmp.type | secrettype) and $rcmp.value != null and $rcmp.value != ""
    else false end;
def hits:
  . as $doc
  | paths as $p
  | ($doc | getpath($p)) as $v
  | if ($doc | secretvalueat($p)) then {rule: "TYPE_VALUE", pointer: ($p | pointer)}
    elif ($v | type) == "string" and ($v | pem) then {rule: "PEM_PRIVATE_KEY", pointer: ($p | pointer)}
    elif ($v | type) == "string" and ($v | jwk) then {rule: "JWK_PRIVATE", pointer: ($p | pointer)}
    else empty end;

if ($ARGS.named.format // "") == "annotation" then
  [hits] as $all
  | "\($all | length)\t\($all[:20] | map(.rule + " " + (.pointer | .[:200] | gsub("[^A-Za-z0-9/_~.-]"; "?"))) | join("; "))"
else
  hits | "\(.rule)\t\(.pointer)"
end
