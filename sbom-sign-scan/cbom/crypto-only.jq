# Cuts a cdxgen output to its cryptographic assets: the top-level components of type
# cryptographic-asset (unchanged), a root cut to six keys, and the dependencies between them.
# Usage: jq -f crypto-only.jq <document>
def refset: map(select(type == "string") | {(.): true}) | add // {};
def keeprefs($set): map(select(type == "string" and ($set[.] // false)));

. as $doc
| (if (.components | type) == "array" then .components else [] end) as $all
| [ $all[] | select(type == "object" and .type == "cryptographic-asset") ] as $kept
| ([ $kept[] | .["bom-ref"] ] | refset) as $isKept
| (try .metadata.component["bom-ref"] catch null) as $rootRef
| (if (.dependencies | type) == "array" then .dependencies else [] end) as $deps
| ( [ $deps[]
      | select(type == "object")
      | select((.ref != null and .ref == $rootRef) or ((.ref | type) == "string" and ($isKept[.ref] // false)))
      | (if (.dependsOn | type) == "array" then .dependsOn |= keeprefs($isKept) else . end)
      | (if .dependsOn == [] then del(.dependsOn) else . end)
      | (if (.provides | type) == "array" then .provides |= keeprefs($isKept) else . end)
      | (if .provides == [] then del(.provides) else . end)
      | select((.ref != null and .ref == $rootRef) or has("dependsOn") or has("provides")) ] ) as $keptDeps
| (if ($doc.metadata | type) == "object" then
     ($doc.metadata
      | ( (if has("timestamp") then {timestamp} else {} end)
        + (if has("tools") then {tools} else {} end)
        + (if has("lifecycles") then {lifecycles} else {} end)
        + (if (.component | type) == "object" then
             {component: (.component | with_entries(select(.key == "type" or .key == "group" or .key == "name"
                                                             or .key == "version" or .key == "purl" or .key == "bom-ref")))}
           else {} end) ))
   else null end) as $meta
| ( (if has("bomFormat") then {bomFormat} else {} end)
  + (if has("specVersion") then {specVersion} else {} end)
  + (if has("serialNumber") then {serialNumber} else {} end)
  + (if has("version") then {version} else {} end)
  + (if $meta != null then {metadata: $meta} else {} end)
  + {components: $kept, dependencies: $keptDeps} )
