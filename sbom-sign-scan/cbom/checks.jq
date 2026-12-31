# Failed-scan checks on a raw cdxgen output. Prints OK or the first check that fails.
# Usage: jq -n -r -f checks.jq --arg type <java|js|go> --arg role <ENGINE|SCAN> --arg cdxgen <version>
#          --arg golem <version> --arg name <asset name> --arg location <file> <raw file>
# NO_OUTPUT (missing or empty file) and a file jq cannot read (NOT_JSON) are handled by the caller.
def get(p): try getpath(p) catch null;
def arr: if type == "array" then .[] else empty end;
def props(p): get(p) | arr | objects;
def nestedcrypto:
  (.components? // []) | arr | objects
  | (select(.type == "cryptographic-asset"), nestedcrypto);

[inputs] as $docs
| if ($docs | length) != 1 or ($docs[0] | type) != "object" then "NOT_JSON"
  else
    $docs[0]
    | if .bomFormat != "CycloneDX" or .specVersion != "1.6" or (has("components") and (.components | type) != "array")
      then "NOT_CYCLONEDX"
      elif ([ get(["metadata", "tools", "components"]) | arr | objects
              | select(.group == "@cdxgen" and .name == "cdxgen" and .version == $cdxgen) ] | length) == 0
      then "TOOL_VERSION"
      elif ([ props(["metadata", "component", "properties"]), props(["metadata", "properties"])
              | select(.name == "cdx:evinx:evidenceStatus") ] | length) > 0
      then "EVIDENCE_STATUS"
      elif $type == "go"
           and ([ props(["metadata", "component", "properties"])
                  | select(.name == "cdx:golem:toolVersion" and .value == $golem) ] | length) == 0
      then "GOLEM_MISSING"
      elif $type == "java" and $role == "SCAN" and ((.components // []) | length) == 0
      then "NO_COMPONENTS"
      elif ([ (.components // []) | arr | objects
              | ( (select(.type == "cryptographic-asset") | select(((.components // []) | length) > 0)),
                  nestedcrypto ) ] | length) > 0
      then "NESTING"
      elif $role == "ENGINE"
           and ([ (.components // []) | arr | objects
                  | select(.type == "cryptographic-asset" and .name == $name
                           and get(["cryptoProperties", "assetType"]) == "algorithm")
                  | select([ get(["evidence", "occurrences"]) | arr | objects | select(.location == $location) ]
                           | length > 0) ] | length) == 0
      then "NO_FINDING"
      else "OK"
      end
  end
