# Go noise filter: drops top-level related-crypto-material components that have no algorithmRef, no
# value and a bare identifier as name (candidates), unless a component that stays refers to them, and
# strips the dropped bom-refs from dependencies.
# Usage: jq -f go-filter.jq <document>                 -> the filtered document
#        jq -r -f go-filter.jq --arg count 1 <document> -> one line "<dropped> <related-crypto-material>"
def blank: . == null or . == "";
def candidate:
  type == "object"
  and .type == "cryptographic-asset"
  and (try .cryptoProperties.assetType catch null) == "related-crypto-material"
  and ((try .cryptoProperties.relatedCryptoMaterialProperties.algorithmRef catch null) | blank)
  and ((try .cryptoProperties.relatedCryptoMaterialProperties.value catch null) | blank)
  and ((.name | type) == "string")
  and (.name | test("^[A-Za-z_][A-Za-z0-9_]*$"));
def allcomponents:
  (.components? // []) | if type == "array" then .[] else empty end
  | objects | (., allcomponents);
def arr: if type == "array" then .[] else empty end;
def referred:
  (.cryptoProperties? // {}) | objects
  | ( (try .relatedCryptoMaterialProperties.algorithmRef catch null),
      (try .relatedCryptoMaterialProperties.securedBy.algorithmRef catch null),
      (try .certificateProperties.signatureAlgorithmRef catch null),
      (try .certificateProperties.subjectPublicKeyRef catch null),
      (try (.protocolProperties.cipherSuites | arr | objects | .algorithms | arr) catch null),
      (try (.protocolProperties.cryptoRefArray | arr) catch null),
      (try (.protocolProperties.ikev2TransformTypes | objects | .[] | arr) catch null) )
  | strings;
def refset: map(select(type == "string") | {(.): true}) | add // {};
def droprefs($set): map(select((type == "string" and ($set[.] // false)) | not));

if (.components | type) != "array" then
  (if ($ARGS.named.count // "") == "1" then "0 0" else . end)
else
  ([ allcomponents | select(candidate | not) | referred ] | refset) as $isReferred
  | ( [ .components[] | select(candidate) | select((.["bom-ref"] | type) != "string" or (($isReferred[.["bom-ref"]] // false) | not)) ] ) as $dropped
  | ([ $dropped[] | .["bom-ref"] ] | refset) as $isDropped
  | ([ .components[] | select(type == "object" and .type == "cryptographic-asset"
                              and (try .cryptoProperties.assetType catch null) == "related-crypto-material") ] | length) as $rcm
  | if ($ARGS.named.count // "") == "1" then
      "\($dropped | length) \($rcm)"
    else
      .components |= map(select((candidate and ((.["bom-ref"] | type) != "string" or (($isReferred[.["bom-ref"]] // false) | not))) | not))
      | if (.dependencies | type) == "array" then
          .dependencies |= map(
            if type != "object" then .
            elif (.ref | type) == "string" and ($isDropped[.ref] // false) then empty
            else
              (if (.dependsOn | type) == "array" then .dependsOn |= droprefs($isDropped) else . end)
              | (if .dependsOn == [] then del(.dependsOn) else . end)
              | (if (.provides | type) == "array" then .provides |= droprefs($isDropped) else . end)
              | (if .provides == [] then del(.provides) else . end)
            end)
        else . end
    end
end
